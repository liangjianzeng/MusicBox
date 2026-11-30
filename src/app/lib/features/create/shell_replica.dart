import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models.dart';
import '../agent/agent_web_search.dart';
import '../agent/tools/knowledge_web_search_tool.dart';
import '../../core/state.dart';
import '../../shared/widgets/primary_button.dart';
import 'creation_ui.dart';
import 'intent_flow_page.dart';
import 'progress_page.dart';

/// 「我的 → 复刻偏好 → 用这个风格再写一首」的预置位：偏好页把谱塞进来，
/// 本档 initState 时直接进谱面阶段（跳过来源选择），不让用户重走一遍。
final replicaPresetProvider = StateProvider<ReplicaProfile?>((ref) => null);

/// 「联网搜索，分析风格」那颗钮旁边的**唯一**一句只读说明（2026-11-30 补的同意闸文案）。
///
/// 要回答的是老板那句「用户怎么控制端侧搜索」：这条通道把用户填的歌名发给我们的服务器、
/// 由服务器去外部检索，所以屏幕上必须有一句话说清**谁在决定发不发**。三条纪律：
///  ① 只读、不弹、不常驻横幅 —— 说清事实就够，不拿弹窗逼用户点"同意"（那叫签字不叫控制）；
///  ② **零钱字、零"次数/额度"暗示** —— 这个产品里一个字都不提钱（v5.9.8 同口径）；
///  ③ 「App 从不直连外部引擎」必须写在这里：这是架构红线（见本档纪律④），也是用户
///     愿意打开它的真正理由 —— 他交给我们的只有一个检索词，不是他的浏览记录。
const String kReplicaWebSearchDisclosure =
    '联网搜歌名由你决定：打开「我的 → $kAgentWebSearchSwitchTitle」之后，'
    '你填的歌名才会发到我们的服务器，由服务器去检索公开资料 —— App 从不直连任何外部搜索引擎。';

/// 用户自己关着时给的那句去处（必须指得回那颗开关，别让他在设置里翻）。
/// 引的是 agent 侧那一份 `kAgentWebSearchSwitchTitle`（「我的」那一格也只是转发它）——
/// 两件事不能两个名字，所以复刻侧不许自带字符串。
const String kReplicaWebSearchUserOff =
    '现在没开：到「我的 → $kAgentWebSearchSwitchTitle」里打开，这颗按钮才点得动。';

/// 服务端运营位（`agentWebSearch`）关着时给的那句实话。
///
/// 为什么优先于上面那句：服务端关着时，用户去把自己的开关拧开也什么都不会发生 ——
/// 那时候还叫他"去打开才点得动"就是哄他白跑一趟（比灰掉的按钮更让人以为是自己操作错了）。
const String kReplicaWebSearchServerOff =
    '服务器这边暂时没开放联网检索，这颗按钮点不动 —— 跟你填的歌名没关系。';

/// 卡片/回车这两条旁路被闸下来时落在错误位的那一句（不复述上面那块的原话，但必须保住
/// 同一条口径：**根本没搜** —— 绝不能说成"搜了没结果"，那是端侧工具的三条红线之一）。
///
/// 措辞纪律两条：① 不许带 markdown 星号 —— 这是要原样画到屏幕上的字，不是给模型看的；
/// ② 不许出现钱那一族的字，也不许用"次"去暗示配额（判词 ⑤b 逐字扫这一屏）。
const String kReplicaWebSearchTapUserOff =
    '没打开$kAgentWebSearchSwitchTitle，根本没搜 —— 去哪儿打开写在上面那一格里。';
const String kReplicaWebSearchTapServerOff =
    '服务器还没开放联网检索，根本没搜 —— 不是你的歌名有问题。';

/// 上面那一块的门面 key：判词按它定位（`test/replica_websearch_consent_test.dart` ⑤ 逐字扫钱字），
/// 不靠文案字面去找控件 —— 文案会改，控件定位不该跟着改。
const Key kReplicaWebSearchNoteKey = Key('replica-web-search-note');

/// 复刻档（tier=4，契约 v5.7）：来源 → 分析 → 复刻谱卡 → 自由反馈 → 意图卡收敛 → 出歌。
///
/// 纪律：
///  ① 谱面特征词全部来自服务端 catalog 下发，端侧不造词（v5.7.5/6 的端侧镜像）；
///  ② `bpmEst` 是推断值，UI 恒标「估」；`degraded=true` 必须明说走了降级归纳（v5.7.10）；
///  ③ 收敛与出歌复用 [IntentFlowPanel] 全链 —— 本档不自带第二套确认/派单 UI（v5.7.7）；
///  ④ 联网搜索只交歌名给服务端，App 从不直连外部引擎（架构红线）；web 返回的
///     `artist_blocked` 话术原样展示，端侧不改写（v5.5.6 同口径）。
class ShellReplica extends ConsumerStatefulWidget {
  const ShellReplica({super.key, this.keyboardOpen});

  final bool? keyboardOpen;

  @override
  ConsumerState<ShellReplica> createState() => _ShellReplicaState();
}

class _ShellReplicaState extends ConsumerState<ShellReplica> {
  String _phase = 'source'; // source | analyzing | profile | converge
  bool _busy = false;
  String? _error;
  final _queryCtrl = TextEditingController();
  final _feedbackCtrl = TextEditingController();
  final _lyricsCtrl = TextEditingController();
  Timer? _poll;
  int _pollTries = 0;
  ReplicaProfile? _profile;
  String? _intentId;
  WebSearchOutcome? _searchOutcome;
  final _queryFocus = FocusNode();
  // 最近一次派给服务端的来源：分析失败后「重新分析一次」要能原地重发同一单，
  // 而不是把用户踢回来源页重选（真机反馈：失败只剩一个转圈，连个重试的按钮都没有）
  String? _lastKind;
  String? _lastRef;
  String? _lastTitle;

  // —— 端侧搜索网关（2026-11-29 移植自智能体 `knowledge.web_search` 端侧工具）——
  // 与智能体**同一份服务端唯一实现**（core/websearch.js v5.5.4-6）：只发检索词、不带任何标识；
  // 命中结果作为**不可信外部摘要**原样展示给用户，归纳仍由服务端 analyze 完成（同词 5min 缓存命中）。
  //
  // 2026-11-30：这里挂的是 `gatedWebSearchGateway` 而不是裸的 `remoteWebSearchGateway` ——
  // 后者不看开关，谁拿到谁就能出网（它自己的文档注释里就写着这条 ⚠）。闸门的判据**不是**本档
  // 自己写的，是 `features/agent/agent_web_search.dart` 里那一个（用户开关 ∧ 服务端运营位），
  // 与智能体那侧、与「我的」页那颗开关完全同一个：关着 ⇒ 连 post 都不调，`/v1/agent/tools/web_search`
  // 一个字节都不出去，回来的 `ok=false` 走本档既有的「没搜成」那条实话分支（绝不演成"没结果"）。
  late final WebSearchGateway _webSearch = gatedWebSearchGateway(
    allowed: () => ref.read(agentWebSearchAllowedProvider),
    post: (path, body) async {
      final api = ref.read(apiClientProvider);
      return Map<String, dynamic>.from(
          await api.send(() => api.http.post(path, data: body)) as Map);
    },
  );

  @override
  void initState() {
    super.initState();
    final preset = ref.read(replicaPresetProvider);
    if (preset != null) {
      _profile = preset;
      _phase = 'profile';
      // 清预置位必须在 postFrame：initState 期间改 provider 会被 Riverpod 拒绝。
      // mounted 判断不许省：这一帧里用户就可能已经离开这一档（那时再碰 ref 就是崩）
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(replicaPresetProvider.notifier).state = null;
      });
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _queryCtrl.dispose();
    _queryFocus.dispose();
    _feedbackCtrl.dispose();
    _lyricsCtrl.dispose();
    super.dispose();
  }

  /// 失败落点**必须显式给**，不许再拿 `_jobId` 猜。这条以前是 `_jobId == null ? 'source' :
  /// 'analyzing'`，于是猜错过两次：① 分析超时/失败被留在 `analyzing`，而那一屏以前根本不渲染
  /// 错误 → 用户看到一个永不结束的转圈；② 谱卡页点「按这个风格写一首」建卡失败被踢回来源页，
  /// 谱和刚写的反馈凭空消失。两处都是真机上"点了没反应"的同一个成因。
  void _fail(String msg, {String phase = 'source'}) {
    if (!mounted) return;
    _poll?.cancel();
    setState(() {
      _busy = false;
      _phase = phase;
      _error = msg;
    });
  }

  // —— 来源①：曲库选歌（work 源仅本人作品，服务端 ownWork 校验）——
  Future<void> _pickFromLibrary() async {
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      final work = await _pickWorkSheet();
      if (!mounted) return;
      if (work == null) {
        setState(() => _busy = false);
        return;
      }
      await _analyzeSource(kind: 'work', srcRef: work.id, title: work.title);
    } catch (e) {
      _fail(e.toString());
    }
  }

  // —— 来源②：本地上传（v5.7.3 的端侧通道；服务端魔数+sha256+72h TTL）——
  // 端侧只管选文件和体积预警，格式/魔数/时长校验都在服务端 —— 同一规则不写两份。
  Future<void> _analyzeUpload() async {
    setState(() {
      _error = null;
      _busy = true;
    });
    try {
      final picked = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['mp3', 'wav', 'm4a'],
        withData: false,
      );
      if (!mounted) return;
      final file = picked?.files.single;
      if (file == null || file.path == null) {
        setState(() => _busy = false);
        return;
      }
      // 20MB 端侧预检：与服务端 upload.replicaMaxMb 同值，超限先说人话再拦
      if (file.size > 20 * 1024 * 1024) {
        setState(() {
          _busy = false;
          _error = '文件 ${(file.size / 1048576).toStringAsFixed(0)}MB 超过了 20MB 上限，换个小一点的音乐文件';
        });
        return;
      }
      final name =
          (file.name.isNotEmpty ? file.name : '参考曲').replaceAll(RegExp(r'\.[a-zA-Z0-9]+$'), '');
      final uploadId = await ref
          .read(apiClientProvider)
          .replicaUpload(file.path!, filename: file.name);
      if (!mounted) return;
      // 传完立刻交给服务端校验；魔数/时长不符会以 BAD_REQUEST 人话回落到这里
      await _analyzeSource(kind: 'upload', srcRef: uploadId, title: name);
    } on IOException catch (e) {
      _fail('读不到这个文件：$e');
    } catch (e) {
      _fail(e.toString());
    }
  }

  /// work / upload 两条通道共同的派单口：记下这次喂给服务端的是什么，
  /// 分析失败后「重新分析一次」才能原地重发，而不是把用户踢回来源页重选一遍。
  Future<void> _analyzeSource(
      {required String kind, String? srcRef, String? title}) async {
    _lastKind = kind;
    _lastRef = srcRef;
    _lastTitle = title;
    final resp = await ref
        .read(apiClientProvider)
        .replicaAnalyze(kind: kind, ref: srcRef, title: title);
    if (!mounted) return;
    _startPolling('${resp['job_id']}');
  }

  /// 分析失败后的原地重试（web 通道不走这里 —— 它是同步归纳，失败就在来源页原地重发）。
  void _retryAnalyze() {
    final kind = _lastKind;
    if (kind == null || _busy) return;
    setState(() {
      _error = null;
      _busy = true;
    });
    _analyzeSource(kind: kind, srcRef: _lastRef, title: _lastTitle).catchError((e) {
      _fail(e.toString(), phase: 'analyzing');
    });
  }

  // —— 来源③：联网搜歌名 —— 端侧检索（与智能体同一通道，命中**原样可见**）→ 服务端归纳 ——
  //
  // **出网同意闸**（2026-11-30）：这条通道与智能体 `knowledge.web_search` 是同一把出网口，
  // 判据也必须是同一个 —— 唯一真源在 `features/agent/agent_web_search.dart`
  // （用户开关 ∧ 服务端运营位 `agentWebSearch`，两边缺省都是关）。本档**不自己判**：
  // 这里读一次、build 里读一次，读的都是那个 provider，所以不会出现"屏幕上写着关、
  // 请求照样发出去"那种比没有开关更糟的假开关。
  // 闸门的形状是「一个请求都不发」，不是「发了再解释为什么失败」：拿服务端 404 当"搜过了"、
  // 或把 ok=false（没源）演成"没结果"，都是这条线上不能退回去的两条老路。
  Future<void> _analyzeWeb() async {
    // 三条触发路径（卡片、键盘回车、显式按钮）都汇到这里，忙态只在这一处判 ——
    // 以前只有卡片压了 enabled，连按回车会并发第二次 analyze，直接吃服务端 6 次/60s 限速
    if (_busy) return;
    // 同意闸在**取词之前**：闸门关着时这一条连"读用户填了什么"都不该发生。
    if (!ref.read(agentWebSearchAllowedProvider)) {
      if (!mounted) return;
      // 主按钮已经置灰，走到这里只能是卡片或回车这两条旁路 —— 旁路不许"点了没反应"
      // （这条线上被真机抱怨过两次的那个形状），所以落一句实话，而且说的是**没搜**。
      setState(() {
        _error = ref.read(agentWebSearchServerFlagProvider)
            ? kReplicaWebSearchTapUserOff
            : kReplicaWebSearchTapServerOff;
        _busy = false;
        _searchOutcome = null; // 上一轮的命中不许留在屏上冒充这次的搜索结果
      });
      return;
    }
    final q = _queryCtrl.text.trim();
    if (q.isEmpty) {
      setState(() => _error = '先填一个歌名或一句描述');
      return;
    }
    // 收起键盘：搜完命中的公开资料要能看见，别让输入面板一直压在结果上
    _queryFocus.unfocus();
    setState(() {
      _error = null;
      _busy = true;
      _searchOutcome = null;
    });
    try {
      // ① 端侧检索：`knowledge.web_search` 同款端点；ok=false = 没源（没搜）≠ 没结果，
      //    两种状态分开说（端侧工具的三条红线照抄，不另立口径）
      final outcome = await _webSearch(WebSearchQuery(keyword: q, maxResults: 6));
      if (!mounted) return;
      setState(() => _searchOutcome = outcome);
      if (!outcome.ok) {
        _fail(outcome.reason.isEmpty ? '当前没有可用的联网检索源' : outcome.reason);
        return;
      }
      // ② 归纳：analyze 服务端同词检索（5min queryHash 缓存）→ 同一批命中 → 词表封闭谱
      final resp = await ref
          .read(apiClientProvider)
          .replicaAnalyze(kind: 'web', query: q, title: q);
      final profile = resp['profile'];
      if (profile is Map) {
        if (!mounted) return;
        setState(() {
          _busy = false;
          _profile = ReplicaProfile.fromMap(profile);
          _phase = 'profile';
        });
        return;
      }
      // ok:false：没搜到 / 歌手名拦截 —— reason 是服务端人话，原样给出路（命中列表保留在页上）
      _fail('${resp['reason'] ?? '这次没能归纳出可用的风格特征'}');
    } catch (e) {
      _fail(e.toString());
    }
  }

  // —— 分析轮询：done → 按 job_id 反查谱；failed → 如实给原因 ——
  void _startPolling(String jobId) {
    setState(() {
      _busy = false;
      _phase = 'analyzing';
      _pollTries = 0;
      _error = null;
    });
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(milliseconds: 1200), (t) async {
      _pollTries++;
      if (_pollTries > 260) {
        t.cancel();
        // 留在 analyzing 这一屏，但**把原因摊开**：以前这里落到一个不渲染错误的转圈页，
        // 用户看到的是"永远在分析"，而不是"这次没等到结果，可以重来"
        _fail('等了一轮还没等到结果（分析在服务端可能仍在跑）。可以重新分析一次，或换一个来源。',
            phase: 'analyzing');
        return;
      }
      try {
        final job = await ref.read(apiClientProvider).job(jobId);
        if (job.isDone) {
          t.cancel();
          final items =
              await ref.read(apiClientProvider).replicaProfiles(jobId: jobId);
          if (!mounted) return;
          if (items.isEmpty) {
            _fail(job.note?.isNotEmpty == true
                ? job.note!
                : '没能从参考内容归纳出风格特征', phase: 'analyzing');
            return;
          }
          setState(() {
            _profile = items.first;
            _phase = 'profile';
            _error = null;
          });
        } else if (job.isFailed) {
          t.cancel();
          _fail(job.note?.isNotEmpty == true
              ? job.note!
              : '分析失败了，请换一个来源重试', phase: 'analyzing');
        }
      } catch (_) {
        // 网络抖动：继续等，超时上限兜底
      }
    });
  }

  // —— 反馈 → 预填意图卡 → 收敛（复用 IntentFlowPanel 全链）——
  Future<void> _startCreate() async {
    final profile = _profile;
    if (profile == null || _busy) return;
    _queryFocus.unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final text =
          _feedbackCtrl.text.trim().isEmpty ? '照这份风格画像创作' : _feedbackCtrl.text.trim();
      // 歌词可留空 —— 留空就由服务端 prompts/lyricist.js 按这份画像写（契约 v5.11）。
      // 这句提示敢写在界面上，前提是那侧真能出词（V40-⑤ 的「承诺 ↔ 能力」对账）。
      final iid = await ref
          .read(apiClientProvider)
          .replicaFeedback(profile.id, text, lyrics: _lyricsCtrl.text.trim());
      if (!mounted) return;
      setState(() {
        _busy = false;
        _intentId = iid;
        _phase = 'converge';
      });
    } catch (e) {
      // 留在谱卡这一屏说原因：以前建卡失败会把用户踢回来源页，刚写的反馈和整张画像凭空消失
      _fail(e.toString(), phase: 'profile');
    }
  }

  void _backToSource() {
    _poll?.cancel();
    setState(() {
      _phase = 'source';
      _profile = null;
      _intentId = null;
      _lastKind = null;
      _lastRef = null;
      _lastTitle = null;
      _searchOutcome = null; // 上一轮的命中列表不许留在屏上冒充这次的搜索结果
      _error = null;
    });
  }

  /// 「我的 → 复刻偏好 → 用这个风格再写一首」的落地：换谱、进谱卡、把上一轮的状态清干净，
  /// 并把预置位**消费掉**（留着它，下次进这一档会莫名跳进那张旧画像）。
  void _applyPreset(ReplicaProfile p) {
    _poll?.cancel();
    _feedbackCtrl.clear();
    _queryFocus.unfocus();
    setState(() {
      _profile = p;
      _phase = 'profile';
      _intentId = null;
      _lastKind = null;
      _lastRef = null;
      _lastTitle = null;
      _error = null;
      _busy = false;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return; // 同上：这一帧之内用户可能已经切走
      ref.read(replicaPresetProvider.notifier).state = null;
    });
  }

  Future<Work?> _pickWorkSheet() async {
    final api = ref.read(apiClientProvider);
    List<Work>? works;
    String? loadError;
    try {
      (works, _) = await api.works(mine: true);
    } catch (e) {
      loadError = e.toString();
    }
    if (!mounted) return null;
    return showModalBottomSheet<Work>(
      context: context,
      backgroundColor: CreationPalette.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: works == null
            ? Padding(
                padding: const EdgeInsets.all(20),
                child: Text('曲库暂时打不开（$loadError）',
                    style: const TextStyle(color: CreationPalette.muted)),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  const Padding(
                    padding: EdgeInsets.fromLTRB(20, 16, 20, 8),
                    child: Text('选一首你自己的作品',
                        style: TextStyle(
                            color: CreationPalette.text,
                            fontSize: 15,
                            fontWeight: FontWeight.w800)),
                  ),
                  if (works.isEmpty)
                    const Padding(
                      padding: EdgeInsets.all(20),
                      child: Text(
                          '曲库还是空的 —— 关掉这个弹层，用「上传音频文件」或「搜歌名」'
                          '分析你喜欢的歌；也可以先用别的档位写一首，再来当参考。',
                          style: TextStyle(
                              color: CreationPalette.muted, height: 1.5)),
                    )
                  else
                    for (final w in works)
                      ListTile(
                        leading: const Icon(Icons.music_note_rounded,
                            color: CreationPalette.cyan, size: 20),
                        title: Text(w.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: CreationPalette.text, fontSize: 14)),
                        subtitle: w.durationSec > 0
                            ? Text('${w.durationSec.round()}s',
                                style: const TextStyle(
                                    color: CreationPalette.faint,
                                    fontSize: 11))
                            : null,
                        onTap: () => Navigator.pop(ctx, w),
                      ),
                  const SizedBox(height: 8),
                ],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 复用谱的落地必须走 listen，不能只在 initState 读一次：root_shell 用 IndexedStack 常驻
    // 创建页，于是「复刻档 → 我的 → 复刻偏好 → 用这个风格再写一首」这条最常见的路上本 Widget
    // 早就 mounted 了，initState 不再跑 —— 点了没反应、谱也不换，预置位还一直挂着，下次进这一档
    // 莫名跳进那张旧画像。ref.listen 按纪律写在 build 里（root_shell initState 那条 ⚠ 同源）。
    ref.listen(replicaPresetProvider, (prev, next) {
      if (next == null || identical(prev, next)) return; // 自己消费完清位的那次回调不当新预置
      _applyPreset(next);
    });
    final kbOpen = widget.keyboardOpen ?? MediaQuery.viewInsetsOf(context).bottom > 0;
    // 出网同意闸：与智能体那侧**同一个 provider、同一个键**（`agent_web_search.dart`）。
    // 必须 watch 而不是 initState 读一次 —— 用户可能在「我的」里刚把它拧开/拧掉，
    // 而 root_shell 用 IndexedStack 常驻创建页，本 Widget 早已 mounted：
    // 快照会让屏幕停在旧值上，那正是"假开关"的形状。
    final webSearchAllowed = ref.watch(agentWebSearchAllowedProvider);
    final webSearchServerOn = ref.watch(agentWebSearchServerFlagProvider);
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 4, 0, 12),
      child: switch (_phase) {
        'analyzing' => _AnalyzingView(
            note: '正在分析这首歌的风格…',
            error: _error,
            busy: _busy,
            canRetry: _lastKind != null,
            onRetry: _retryAnalyze,
            onCancel: _backToSource,
          ),
        'profile' => _ProfileView(
            profile: _profile!,
            feedbackCtrl: _feedbackCtrl,
            lyricsCtrl: _lyricsCtrl,
            busy: _busy,
            error: _error,
            keyboardOpen: kbOpen,
            onStart: _startCreate,
            onChangeSource: _backToSource,
          ),
        'converge' => IntentFlowPanel(
            intentId: _intentId!,
            easy: false,
            // 复刻档报自己，别借用 easy 推导成「标准」—— 进度页要素卡上那行档位名是给
            // 用户核对"我刚才做的到底是什么"用的（真机截图里复刻出的歌被标成「标准 · 3 首」）
            tierLabel: '复刻',
            // 必须自己接住出歌：面板默认的 pushReplacement 假定它自己独占一条 route，
            // 而本面板是**嵌在创建 tab 里**的 —— 命中 root navigator 会把整个 RootShell
            // 顶掉（真机：进度页没有底栏，返回即脱离 App）。标准档同一面板走的是 push。
            onGenerated: (jobId, brief, retry) => ProgressPage.push(context, jobId,
                brief: brief, plannedCount: 3, onRetry: retry),
            // 复刻壳的 converge 阶段**只有这一个面板**（create_page 给的是固定高度 Expanded）：
            // 默认 stickyActions=false 的纯 Column 无自滚动，题多时 Q3/确认条会被底部助手条盖死
            //（2026-11-29 真机实录）—— true = 整高 + 题区自滚动 + 操作条钉底。
            stickyActions: true,
          ),
        _ => _SourceView(
            queryCtrl: _queryCtrl,
            queryFocus: _queryFocus,
            busy: _busy,
            error: _error,
            searchOutcome: _searchOutcome,
            keyboardOpen: kbOpen,
            webSearchAllowed: webSearchAllowed,
            webSearchServerOn: webSearchServerOn,
            onPickLibrary: _pickFromLibrary,
            onUpload: _analyzeUpload,
            onSearch: _analyzeWeb,
          ),
      },
    );
  }
}

// ———————— 来源选择 ————————
class _SourceView extends StatelessWidget {
  const _SourceView({
    required this.queryCtrl,
    required this.queryFocus,
    required this.busy,
    required this.error,
    required this.searchOutcome,
    required this.keyboardOpen,
    required this.webSearchAllowed,
    required this.webSearchServerOn,
    required this.onPickLibrary,
    required this.onUpload,
    required this.onSearch,
  });

  final TextEditingController queryCtrl;
  final FocusNode queryFocus;
  final bool busy;
  final String? error;
  final WebSearchOutcome? searchOutcome;
  final bool keyboardOpen;

  /// 此刻许不许联网检索（用户开关 ∧ 服务端运营位）。判据归 `agent_web_search.dart`，
  /// 本视图只负责把它画出来：关 = 那颗钮置灰 + 一句实话，**不是**把钮藏掉。
  final bool webSearchAllowed;

  /// 服务端运营位单独给出来只为了**选措辞**（不参与判不许发这件事 —— 那只有上面一个布尔）。
  final bool webSearchServerOn;
  final VoidCallback onPickLibrary;
  final VoidCallback onUpload;
  final VoidCallback onSearch;

  @override
  Widget build(BuildContext context) {
    // 主操作放 CreationDock（与另三档同一控件），内容区自己滚：以前主按钮跟着内容滚到底、
    // 键盘一弹起就把它盖没（真机原话「输入弹框盖住了按钮，不好操作点击」）。
    // Scaffold 默认 resizeToAvoidBottomInset，键盘弹起时这条 dock 就贴在键盘上方，永远点得到。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            children: [
              const CreationSectionLabel('选一首你喜欢的歌'),
              _SourceCard(
                icon: Icons.library_music_rounded,
                color: CreationPalette.cyan,
                title: '从曲库选',
                subtitle: '用你自己的作品做风格参考，分析最快最准',
                enabled: !busy,
                onTap: onPickLibrary,
              ),
              const SizedBox(height: 10),
              _SourceCard(
                icon: Icons.upload_file_rounded,
                color: CreationPalette.green,
                title: '上传音频文件',
                subtitle: '手机里的歌曲做参考（mp3/wav/m4a ≤20MB，72 小时后自动删除）',
                enabled: !busy,
                onTap: onUpload,
              ),
              const SizedBox(height: 10),
              _SourceCard(
                icon: Icons.travel_explore_rounded,
                color: CreationPalette.blue,
                title: '搜歌名',
                subtitle: '按公开资料归纳风格特征（不下载、不使用音频本身）',
                enabled: !busy,
                // 2026-11-30 真机反馈：输入框在那儿，没人知道怎么触发搜索 ——
                // 卡片不再是"装饰位"：有词直接搜，没词聚焦输入框
                onTap: () {
                  if (queryCtrl.text.trim().isEmpty) {
                    queryFocus.requestFocus();
                  } else {
                    onSearch();
                  }
                },
              ),
              const SizedBox(height: 10),
              TextField(
                controller: queryCtrl,
                focusNode: queryFocus,
                maxLines: 1,
                maxLength: 120,
                textInputAction: TextInputAction.search,
                style: const TextStyle(color: CreationPalette.text, fontSize: 14),
                decoration: creationFieldDecoration(
                    hint: '歌名或一句话描述，例如：90 年代的 city pop'),
                onSubmitted: (_) => onSearch(),
              ),
              const SizedBox(height: 12),
              // —— 出网同意闸的**只读说明**（就在那颗钮上面，2026-11-30）——
              // 关着的时候多给一句"为什么点不动 / 去哪儿打开"；开着的时候这句留着的意义是：
              // 用户随时看得见自己同意过什么 —— 同意不是签一次字，是看得见自己在控制什么。
              // 三条纪律：只读、不弹（不拿弹窗逼人点"同意"）、零钱字零"次数/额度"暗示。
              Container(
                // 判词靠 key 定位这一块（不靠文案字面去找控件；与「我的」那一格同一纪律）
                key: kReplicaWebSearchNoteKey,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: CreationPalette.field,
                  borderRadius: BorderRadius.circular(12),
                  border: webSearchAllowed
                      ? null
                      : Border.all(
                          color: CreationPalette.amber.withValues(alpha: .35)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      kReplicaWebSearchDisclosure,
                      style: TextStyle(
                          color: CreationPalette.faint,
                          fontSize: 11.5,
                          height: 1.6),
                    ),
                    if (!webSearchAllowed) ...[
                      const SizedBox(height: 6),
                      Text(
                        webSearchServerOn
                            ? kReplicaWebSearchUserOff
                            : kReplicaWebSearchServerOff,
                        style: const TextStyle(
                            color: CreationPalette.muted,
                            fontSize: 12,
                            height: 1.5),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 12),
              // —— 联网检索命中（端侧 `knowledge.web_search` 同一通道，原样展示）——
              // v5.5.4/5.5.6 端侧镜像：ok=false（没搜）≠ 空结果；摘要属**不可信外部内容**，只作参考。
              if (searchOutcome != null) ...[
                const SizedBox(height: 14),
                CreationSectionLabel(searchOutcome!.ok
                    ? '联网检索 · 公开资料命中 ${searchOutcome!.results.length} 条'
                    : '联网检索 · 没搜成'),
                for (final hit in searchOutcome!.results.take(6))
                  Container(
                    margin: const EdgeInsets.only(bottom: 8),
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: CreationPalette.field,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: CreationPalette.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(hit.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: CreationPalette.text, fontSize: 12.5)),
                        if (hit.snippet.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(hit.snippet,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                  color: CreationPalette.muted,
                                  fontSize: 11.5,
                                  height: 1.4)),
                        ],
                      ],
                    ),
                  ),
                if (searchOutcome!.ok && busy)
                  const Padding(
                    padding: EdgeInsets.only(top: 2),
                    child: Text('正在按命中的公开资料归纳风格…',
                        style:
                            TextStyle(color: CreationPalette.faint, fontSize: 11.5)),
                  ),
              ],
              if (error != null) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: CreationPalette.field,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: CreationPalette.amber.withValues(alpha: .4)),
                  ),
                  child: Text(
                    error!,
                    style: const TextStyle(
                        color: CreationPalette.muted, fontSize: 12.5, height: 1.5),
                  ),
                ),
              ],
              if (!keyboardOpen) ...[
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: CreationPalette.field,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Text(
                    '只学风格，不学身份：我不会提取任何歌手的声纹，也不会复制原曲的旋律和歌词 —— '
                    '出来的是一首全新的歌，带着它那个味儿。',
                    style: TextStyle(
                        color: CreationPalette.faint, fontSize: 11.5, height: 1.6),
                  ),
                ),
              ],
            ],
          ),
        ),
        // 主操作钉底（CreationDock 与另三档同一控件）：键盘弹起时它贴在键盘上方，
        // 输入完"找不到按钮"这一条真机抱怨到此为止
        CreationDock(
          // 闸门关着 = 置灰（**不藏**：藏掉等于让用户以为这功能没了，也保不住 :323 那条
          // 已钉的字面串）。灰 + 上面那句实话，才是"用户能控制"的样子；
          // 按下去拿一个服务端 404 回来当"搜过了"，是这条线最不能退回去的形状。
          child: Semantics(
            button: true,
            enabled: webSearchAllowed,
            hint: webSearchAllowed
                ? null
                : (webSearchServerOn
                    ? '未打开$kAgentWebSearchSwitchTitle，这颗按钮暂时点不动'
                    : '服务器未开放联网检索，这颗按钮暂时点不动'),
            child: PrimaryButton(
              text: searchOutcome == null ? '联网搜索，分析风格' : '换个说法，重新搜',
              big: false,
              icon: Icons.travel_explore_rounded,
              // 首轮搜索也得转起来：以前 loading 被 `&& searchOutcome != null` 掐掉，
              // 第一次搜的 60 秒里界面纹丝不动，看着就像按了没反应
              loading: busy,
              onPressed: (busy || !webSearchAllowed) ? null : onSearch,
            ),
          ),
        ),
      ],
    );
  }
}

class _SourceCard extends StatelessWidget {
  const _SourceCard({
    required this.icon,
    required this.color,
    required this.title,
    required this.subtitle,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String subtitle;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      enabled: enabled,
      hint: enabled ? null : '正在分析中，请稍等',
      label: '$title：$subtitle',
      child: Opacity(
        opacity: enabled ? 1 : .55,
        child: Material(
          color: CreationPalette.surface,
          borderRadius: BorderRadius.circular(14),
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: enabled ? onTap : null,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: .14),
                      border: Border.all(color: color.withValues(alpha: .3)),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(icon, color: color, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(title,
                            style: const TextStyle(
                                color: CreationPalette.text,
                                fontSize: 14.5,
                                fontWeight: FontWeight.w800)),
                        const SizedBox(height: 3),
                        Text(subtitle,
                            style: const TextStyle(
                                color: CreationPalette.faint,
                                fontSize: 11.5,
                                height: 1.4)),
                      ],
                    ),
                  ),
                  const Icon(Icons.chevron_right_rounded,
                      color: CreationPalette.faint, size: 20),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ———————— 分析中 ————————
class _AnalyzingView extends StatelessWidget {
  const _AnalyzingView({
    required this.note,
    required this.error,
    required this.busy,
    required this.canRetry,
    required this.onRetry,
    required this.onCancel,
  });

  final String note;
  final String? error;
  final bool busy;
  final bool canRetry;
  final VoidCallback onRetry;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    // 失败是一屏**终态**，不是一屏还在转的加载态。以前这个视图压根不接 error，
    // 于是超时/失败/取不到谱三条路都把用户留在一个永不结束的转圈前（真机最像"卡死"的一跳）。
    final failed = error != null;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!failed)
              const SizedBox(
                width: 40,
                height: 40,
                child: CircularProgressIndicator(strokeWidth: 2.4),
              )
            else
              const Icon(Icons.cloud_off_rounded,
                  color: CreationPalette.amber, size: 34),
            const SizedBox(height: 16),
            Text(failed ? '这次分析没成' : note,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: CreationPalette.text,
                    fontSize: 14,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(
              failed ? error! : '整首歌的分析会花上一点时间',
              textAlign: TextAlign.center,
              style: const TextStyle(
                  color: CreationPalette.muted, fontSize: 12.5, height: 1.5),
            ),
            if (failed) ...[
              const SizedBox(height: 10),
              const Text(
                '（服务端那一单可能还在跑；真跑完了，这份画像会出现在'
                '「我的 → 复刻偏好」里，不会丢）',
                textAlign: TextAlign.center,
                style: TextStyle(
                    color: CreationPalette.faint, fontSize: 11.5, height: 1.5),
              ),
            ],
            const SizedBox(height: 16),
            if (failed && canRetry)
              Semantics(
                button: true,
                label: '重新分析一次',
                child: PrimaryButton(
                  text: '重新分析一次',
                  big: false,
                  icon: Icons.refresh_rounded,
                  loading: busy,
                  onPressed: busy ? null : onRetry,
                ),
              ),
            if (failed && canRetry) const SizedBox(height: 6),
            Semantics(
              button: true,
              label: '取消分析，换一个来源',
              child: TextButton(
                onPressed: onCancel,
                child: const Text('换一个来源',
                    style: TextStyle(color: CreationPalette.faint)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ———————— 复刻谱卡 + 反馈 ————————
class _ProfileView extends StatelessWidget {
  const _ProfileView({
    required this.profile,
    required this.feedbackCtrl,
    required this.lyricsCtrl,
    required this.busy,
    required this.error,
    required this.keyboardOpen,
    required this.onStart,
    required this.onChangeSource,
  });

  final ReplicaProfile profile;
  final TextEditingController feedbackCtrl;
  final TextEditingController lyricsCtrl;
  final bool busy;
  final String? error;
  final bool keyboardOpen;
  final VoidCallback onStart;
  final VoidCallback onChangeSource;

  String get _sourceLine => switch (profile.sourceKind) {
        'work' => '来自你的作品《${profile.title}》',
        'web' => '来自对「${profile.title}」的公开资料分析',
        _ => '来自上传的参考曲《${profile.title}》',
      };

  @override
  Widget build(BuildContext context) {
    final p = profile;
    // 同来源页：主操作走 CreationDock 钉底，键盘弹起时照样点得到（真机「弹框盖住按钮」）
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            children: [
              CreationSectionLabel('风格画像', trailing: '把握 ${(p.confidence * 100).round()}%'),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: CreationPalette.surface,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: CreationPalette.border),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(_sourceLine,
                        style: const TextStyle(
                            color: CreationPalette.faint, fontSize: 11.5)),
                    const SizedBox(height: 10),
                    if (p.degraded)
                      Container(
                        margin: const EdgeInsets.only(bottom: 10),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: CreationPalette.field,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                              color: CreationPalette.amber.withValues(alpha: .4)),
                        ),
                        child: const Text(
                          '这次走的是降级归纳（理解服务没走通），特征来自元数据与词典 —— 结果照常能用，但可能不如平时准。',
                          style: TextStyle(
                              color: CreationPalette.muted,
                              fontSize: 11.5,
                              height: 1.5),
                        ),
                      ),
                    if (!p.hasFeatures && p.summary.isEmpty)
                      const Text('这份画像没有可展示的特征 —— 回去换一个来源吧。',
                          style: TextStyle(
                              color: CreationPalette.muted, fontSize: 12.5)),
                    if (p.moods.isNotEmpty)
                      _featureRow('心情', p.moods, CreationPalette.amber),
                    if (p.genres.isNotEmpty)
                      _featureRow('曲风', p.genres, CreationPalette.green),
                    if (p.styleWords.isNotEmpty)
                      _featureRow('质感', p.styleWords, CreationPalette.blue),
                    if (p.voice.isNotEmpty)
                      _featureRow('谁来唱', p.voice, CreationPalette.violetBright),
                    if (p.bpmEst != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          'BPM 约 ${p.bpmEst}（估）—— 生成前可以改',
                          style: const TextStyle(
                              color: CreationPalette.faint, fontSize: 11.5),
                        ),
                      ),
                    if (p.summary.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(p.summary,
                          style: const TextStyle(
                              color: CreationPalette.muted,
                              fontSize: 12.5,
                              height: 1.55)),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const CreationSectionLabel('想改什么，直接说'),
              TextField(
                controller: feedbackCtrl,
                maxLines: 2,
                maxLength: 500,
                style: const TextStyle(color: CreationPalette.text, fontSize: 14),
                decoration: creationFieldDecoration(
                    hint: '可不填。例如：副歌别太吵，人声再近一点',
                    dense: true),
              ),
              // —— 歌词（契约 v5.11）——
              // 复刻的产品定义是"词曲全新、只学风格"（v5.7.1），用户本来就没有词可填；而这条链
              // 以前连 lyrics 都不往下传，于是选了「人声演唱」永远只能拿到纯音乐（AI 能力白做）。
              // 现在给两件事：① 想自己写的有地方写，且以用户的词为准；② 不写就说清"由 AI 按这份
              // 画像写" —— 这句承诺由 prompts/lyricist.js 真出词兜着（V40-⑤ 承诺↔能力对账）。
              const SizedBox(height: 14),
              const CreationSectionLabel('歌词', trailing: '可不填'),
              TextField(
                controller: lyricsCtrl,
                minLines: keyboardOpen ? 2 : 3,
                maxLines: keyboardOpen ? 4 : 8,
                maxLength: 4000,
                style: const TextStyle(
                    color: CreationPalette.text, fontSize: 14, height: 1.5),
                decoration: creationFieldDecoration(
                    hint: '不填就由 AI 按这份风格画像自动写词；自己写可用 [Verse] / [Chorus] 分段',
                    dense: true),
              ),
              if (error != null) ...[
                const SizedBox(height: 10),
                Text(error!,
                    style: const TextStyle(
                        color: CreationPalette.amber, fontSize: 12, height: 1.5)),
              ],
              const SizedBox(height: 10),
              Center(
                child: Semantics(
                  button: true,
                  label: '换一首参考歌',
                  child: TextButton(
                    onPressed: onChangeSource,
                    child: const Text('换一首参考歌',
                        style: TextStyle(color: CreationPalette.faint)),
                  ),
                ),
              ),
              const SizedBox(height: 12),
            ],
          ),
        ),
        CreationDock(
          child: Semantics(
            button: true,
            label: '按这份风格画像开始创作',
            child: PrimaryButton(
              text: '按这个风格写一首新的',
              big: true,
              gradient: true,
              icon: Icons.auto_awesome_rounded,
              loading: busy,
              onPressed: busy ? null : onStart,
            ),
          ),
        ),
      ],
    );
  }

  Widget _featureRow(String label, List<String> words, Color color) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 52,
            child: Text(label,
                style: const TextStyle(
                    color: CreationPalette.faint, fontSize: 11.5)),
          ),
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final w in words)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: color.withValues(alpha: .12),
                      border: Border.all(color: color.withValues(alpha: .3)),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(w,
                        style: TextStyle(
                            color: color,
                            fontSize: 12,
                            fontWeight: FontWeight.w700)),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
