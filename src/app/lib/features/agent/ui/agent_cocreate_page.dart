import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/state.dart';
import '../../../core/server_url_editor.dart';
import '../../../core/speech/speech_service.dart';
import '../../assistant/assistant_voice.dart';
import '../../create/creation_ui.dart';
import '../../creation/tier_config.dart';
import '../../player/player_provider.dart';
import '../engine/agent_offline_copy.dart';
import 'agent_ask_panel.dart';
import 'agent_composer.dart';
import 'agent_offline_tile.dart';
import 'agent_step_tile.dart';
import 'agent_view_model.dart';
import 'brief_card.dart';

/// 伴创主页（底部第 4 个 tab 的内容；方案 §2.4 / §6.1 / §6.6）。
///
/// 版面纪律（写死在这里，别改回弹层）：
/// · **常驻状态条 = 这一批的真相**：步骤流（[AgentStepFlow]）住在消息区**外面**的固定位上，
///   收起态永远摆着「最近有动静的那一条 + 这一批的定性行」，不跟着聊天滚、不要求先点「看」
///   （2026-11-29 真机第二轮：失败终态只有误点「看」才拍得到 —— 那条判词钉的就是这里）；
/// · **上半 = 聊天流 = 主角**：助手说的话排在最前，过程只露最近一条，旧的收成一行
///   「刚才 N 步 · 看」，点开才展开整份清单 —— 过程是给眼睛扫的，话才是给人读的；
/// · **下半 = 主动提问卡片区**：至多 3 题、选择式、与聊天**同屏**——开场一次问齐，
///   不做分步向导、不做弹层（分步 = 用户不知道还要答几题）；
///   每题只有**题干 + 选项**（[AgentAskPanel]），同一句引导语不许在区头和卡里各念一遍；
/// · 消息区 : 卡片区按**内容实际高**分（[kCardFloor] / [kCardCeiling]，见 [_body]）：
///   卡片少不许霸半屏空白，卡片多（三题一次问齐）也得够得着最后一张的选项 ——
///   写死的 6:4 治好了前者、制造了后者，两边各留一条线才是正解；
///   而"够得着"靠的是**卡区自己滚 + 把该答的那一题带到视口上沿**（[_focusFirstUnanswered]），
///   不是把消息区压矮：卡区天花板 .60 ⇒ 消息区恒有**四成**地板（老板 2026-11-28 那句
///   「智能体消息没啥位置看了」的量化形态，判词在 `test/agent_layout_compact_test.dart`）；
/// · 出曲前只有简报卡这**一次**总确认，按钮永远站在「待你确认」这一侧；
/// · 底部输入区 = 打字 + 语音（[AssistantVoiceButton]）。
///
/// 接线（lead 只要这两处，其余都不用碰）：
/// ```dart
/// // ① ProviderScope（main.dart / root_shell）：
/// agentSessionProvider.overrideWithValue(engineSession),        // 引擎同事的 AgentSession
/// agentTicketGatewayProvider.overrideWithValue(assistantTicketGateway), // 可选：票面通道
/// // ② tab 列表按 CreationTiers.visible(cocreateEnabled: …) 数据驱动，
/// //    第 4 槽（顶掉「人格」）放：
/// AgentCocreatePage()   // 没有「交给小助手」的下沉入口：层级只能向上交，老大不把难题推回本页小助理
/// ```
/// 灰度关闭时**整页不该被挂上**（`CreationTiers.visible()` 里没有它）；万一被挂上，
/// 页面自己退化成"这里还没开放"的说明，而不是白屏或假可用。
class AgentCocreatePage extends ConsumerStatefulWidget {
  const AgentCocreatePage({
    super.key,
    this.controller,
    this.enableVoice = true,
    this.initialPrompt,
    this.tierLabel,
  });

  /// 不传则读 [agentUiProvider]（接线方 override `agentSessionProvider` 即可）。
  final AgentUiController? controller;
  final bool enableVoice;

  final String? initialPrompt;

  /// 顶部显示的档位名（来自 [CreationTiers]，缺省「伴创」）。
  final String? tierLabel;

  @override
  ConsumerState<AgentCocreatePage> createState() => _AgentCocreatePageState();
}

class _AgentCocreatePageState extends ConsumerState<AgentCocreatePage> {
  final _input = TextEditingController();
  final _scroll = ScrollController();
  final _askScroll = ScrollController();
  AssistantVoiceController? _voice;
  int _lastEntryCount = -1;

  /// 消息区 : 卡片区的**地板与天花板**（2026-11-29 真机第二轮把写死的 6:4 换掉，见 [_body]）。
  ///
  /// 原来是 `flex 6 : 4` 的写死配额（2026-11-28 老板判词「卡片提问占的位置太多，智能体消息
  /// 没啥位置看了」）。它治好了那个病，却留下反面：三题一次问齐时，四成那点高度装不下
  /// 三张卡（`tmp/evidence/mi13-ag7/defectC-01..08`），第三张的选项落在卡区视口之外，
  /// 主 CTA 永远停在「还有 1 题没答，可以点「跳过这题」」；而只有一题时那四成又空着，
  /// 同一版版面被吐槽了两次。
  ///
  /// 现在按**内容实际高**分配（见 [_cardExtent]），两条线各保一头 —— 但**消息区那条地板
  /// 不许为了让卡片装得下再往下调**（2026-11-29 那次把天花板放到 `.72`，等于把老板的
  /// 六成一路改成两成八：病治了，原话也改弱了。判词在 `test/agent_layout_compact_test.dart`
  /// 的「最坏内容（三题 + 简报卡 + 一长段话 + 四个步骤）」，红过之后再收到 `.60` 才绿的）：
  ///  · [kCardCeiling] = 卡区的天花板 = **.60** ⇒ **消息区的地板 = 四成**：话永远是主角，
  ///    卡片再多也不许把消息区压成一条缝；装不下的那部分归卡区自己滚（[_lowerArea]）
  ///    加把该答的那一题带到视口上沿（[_focusFirstUnanswered]）—— 版面负责滚，不是用户，
  ///    更不许拿消息区的地方去补；
  ///  · [kCardFloor] = 只保**第一帧**（内容高还没量到时别塌成一条缝）—— 内容只有一张卡时
  ///    绝不按它摆，那半格空白正是上一版被吐槽的地方。
  static const double kCardFloor = .30;
  static const double kCardCeiling = .60;

  /// 量到过的"卡区内容实际高"与"两个区可分的总高"（null = 还没量过，第一帧先按 4:6 摆）。
  double? _cardContentHeight;
  double? _areaHeight;

  /// 卡区内容的量尺：读它渲染出来的**真实高度**。
  ///
  /// 为什么不用 `_askScroll.position.maxScrollExtent` 算：内容比视口短时它是 0，
  /// 于是"内容其实只有一张卡"永远量不出来 —— 那正是"单题半屏空白"量不出来所以改不掉的原因。
  final GlobalKey _cardContentKey = GlobalKey();

  /// 步骤流必须带一个**永久 key**（2026-11-28）。
  ///
  /// 为什么：聊天流是 `ListView(children: [...])`，上面多出一条气泡/一行「助手在想」
  /// 就把下面所有件的槽位往后挪一格；没有 key 的话 Flutter 按槽位认件，步骤流会被**当成
  /// 新建的件**重建 —— 用户刚点开的清单自己收回去（"折叠必须能展开回来"当场失效），
  /// 那份"谁最后有动静"的时序记录也一起清零，"最新一条"就退化成按列表顺序猜。
  ///
  /// 2026-11-29 起它**不再住在聊天流里**（见 [_body]）：住在那儿就得跟着消息滚，
  /// 用户往上翻一眼历史，这一批"没办成"那条就跟着滚出视口 —— 可滚走的历史不叫常驻状态。
  static const Key _stepFlowKey = ValueKey('agent-step-flow');

  AgentUiController get _controller =>
      widget.controller ?? ref.read(agentUiProvider.notifier);

  @override
  void initState() {
    super.initState();
    if (widget.enableVoice) {
      _voice = AssistantVoiceController(
        service: ref.read(speechServiceProvider),
        inputController: _input,
        coordination: SpeechCoordination(
          isPlaying: () => ref.read(playerProvider).playing,
          pause: () => ref.read(playerProvider.notifier).audio.pause(),
          resume: () => ref.read(playerProvider.notifier).audio.play(),
        ),
      );
    }
    final p = widget.initialPrompt?.trim();
    if (p != null && p.isNotEmpty) _input.text = p;
    // 这里**不再去读价格**（2026-11-28 产品拍板）：智能体页不呈现计费，
    // 也就没有一进页面就打 `/v1/credits` 的理由 —— 少一次无谓请求，也少一处能红的地方。
  }

  @override
  void dispose() {
    if (_askFocusWaitUser && _askScroll.hasClients) {
      for (final p in _askScroll.positions) {
        p.isScrollingNotifier.removeListener(_onUserScrollEnd);
      }
    }
    _voice?.dispose();
    _input.dispose();
    _scroll.dispose();
    _askScroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rc = ref.watch(remoteConfigProvider);
    final AgentUiController ctrl =
        widget.controller ?? ref.watch(agentUiProvider.notifier);
    return ListenableBuilder(
      listenable: ctrl.listenable,
      builder: (context, _) => _scaffold(context, ctrl.snapshot, rc),
    );
  }

  Widget _scaffold(BuildContext context, AgentUiState state, RemoteConfig? rc) {
    // 老板 2026-12-02 拍板：这一页**任何情况都渲染智能体本体**，固定的 —— 不许再拿「远端灰度位没命中 /
    // 离线 / 配置没下来」当理由给一屏未开放占位：那一屏就是现场那句「什么傻逼版本，智能体都不带，
    // 你还是智能体任务线的」的成因 —— 包里带着（capability 自证块 agentTier assembled/wired 均为真），
    // 屏幕上看不见，而在用户那儿「看不见」就等于「没做」。
    // `!open` 那一支与 [_closedHint] **故意留着不删**：它是这条拍板的反面证据，也是哪天拍板撤销时的落点。
    // ignore: prefer_const_declarations  —— 同上：不折叠成死代码，`!open` / [_closedHint] 那一支留着当反面证据
    final open = kAgentSlotAlwaysVisible;
    if (_lastEntryCount != state.entries.length) {
      _lastEntryCount = state.entries.length;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) {
          _scroll.animateTo(0,
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOut);
        }
      });
    }
    return Scaffold(
      backgroundColor: CreationPalette.background,
      body: Stack(
        children: [
          const Positioned.fill(child: CreationBackdrop()),
          SafeArea(
            bottom: false,
            child: Column(
              children: [
                _header(state, open),
                if (!open) _closedHint() else ..._body(state),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 版面分配（2026-11-28 老板判词「卡片提问占的位置太多，智能体消息没啥位置看了」；
  /// 2026-11-29 真机第二轮补上反面 —— 缺陷 C：写死的 6:4 让第三张提问卡够不着）。
  ///
  /// 四条都靠**布局约束**成立，不写死一个像素，也就不怕换机型：
  /// · 步骤流（这一批的常驻状态）住在**消息区之外**：它不跟着聊天滚，收起态永远在屏上；
  /// · 消息区与卡片区按内容分（[kCardFloor] 只兜第一帧，[kCardCeiling] = .60 是硬顶）：
  ///   卡片少不许霸着半屏空白，卡片多（三题一次问齐）也够得着最后一张的选项，
  ///   而消息区**恒有四成** —— 装不下从不许拿消息区的地方去补（下一行那条就是它的出路）；
  /// · 卡片区自己内部滚（[SingleChildScrollView]），内容再多也只在自己那一格里滚，
  ///   不会把上面的消息区顶没；
  /// · 输入区是 Column 里的**定高件**，排在弹性区之外 —— 卡片永远顶不到它下面，
  ///   「看不见输入框」这一条从结构上就不成立。
  ///
  /// 没有卡片时（没提问、没简报）消息区独占。
  List<Widget> _body(AgentUiState state) {
    final hasCards = state.questions.isNotEmpty || state.showBrief;
    return [
      // ── 常驻状态条（这一批的真相）────────────────────────────────────────
      // 以前它住在聊天流的 ListView 里：跟着消息滚 = 用户往上翻一眼历史，那条"没办成"
      // 就随之滚走。可滚走的历史不叫常驻状态（真机 71/72/73 那屏什么都没有的另一条成因）。
      if (state.steps.isNotEmpty)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          // 展开那份清单可能比留给它的地方还高：让它自己滚，别把外面这条 Column 撑爆。
          child: SingleChildScrollView(
            child: AgentStepFlow(key: _stepFlowKey, steps: state.steps),
          ),
        ),
      Expanded(
        // 两个区能分的总高在这里才量得到（输入区是定高件，排在外面）——
        // 配额按内容算，见 [kCardFloor] / [kCardCeiling] 的来由。
        child: LayoutBuilder(
          builder: (context, box) {
            final avail = box.maxHeight;
            _areaHeight = avail;
            if (!hasCards) {
              _cardContentHeight = null; // 下次再挂卡片要从"没量过"重新量
              return _chatStream(state);
            }
            return Column(
              children: [
                Expanded(child: _chatStream(state)),
                SizedBox(height: _cardExtent(avail), child: _lowerArea(state)),
              ],
            );
          },
        ),
      ),
      CreationDock(
        child: AgentComposer(
          controller: _controller,
          input: _input,
          voice: _voice,
        ),
      ),
    ];
  }

  /// 卡区该占多高：**内容实际高**，封顶在天花板上（[kCardCeiling]）。
  ///
  /// 为什么**不**再往上涨到 [kCardFloor]：真机与老板都吐槽过"只有一题时那半屏空白"——
  /// 内容只有一张卡却按配额摆出半格高，那半格就是空白。所以卡区的高度只认内容，
  /// 上限是天花板（消息区的地板由它保证）；地板只在"还没量到内容高"的第一帧兜个底，
  /// 免得卡区第一帧塌成一条缝。
  double _cardExtent(double avail) {
    final hi = avail * kCardCeiling;
    final want = _cardContentHeight ?? 0;
    if (want <= 0) return avail * kCardFloor;
    return want > hi ? hi : want;
  }

  /// 排完这一帧去把两件事办了：量卡区内容的真实高度、把**该答的那一题**摆到眼前。
  void _settleCardArea(AgentUiState state) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 还没进过 LayoutBuilder（总高未知）时量了也不算：那一刻的尺寸没有意义，
      // 拿它当"内容高"会把卡区永远锁在地板上。
      final avail = _areaHeight;
      if (avail == null || avail <= 0) return;
      final h = _cardContentKey.currentContext?.size?.height;
      if (h != null && h > 0 && (h - (_cardContentHeight ?? -1)).abs() > 2) {
        setState(() => _cardContentHeight = h); // 没真变就别 setState（否则永远停不下来）
      }
      _focusFirstUnanswered(state);
    });
  }

  /// 每题那张卡的把手 —— 页面只借它把"该答的那一题"滚到眼前，卡片本体一个字不动。
  final Map<int, GlobalKey> _askKeys = <int, GlobalKey>{};
  GlobalKey _askKey(int qIdx) => _askKeys.putIfAbsent(qIdx, GlobalKey.new);

  /// **缺陷 H 的根因**（2026-11-30 真机定案 FAIL，小米13 `98fc9410`）：
  ///
  /// 这颗把手原来只在 [_focusFirstUnanswered] 自己的 post-frame 回调里被 `putIfAbsent` 出来 ——
  /// 那一刻它**还没挂上任何件**（`currentContext` 必是 null），于是那一回直接放弃；它要等到
  /// **下一次 build** 才被 `AgentAskPanel` 用出去、才挂得上。也就是说"该答的那一题"永远差一次重建。
  ///
  /// 而真机上那一次重建不会来（logcat 铁证 `tmp/evidence/mi13-hfix/logcat-hfix-prefix.txt`）：
  /// 答一题只改本地 `answers`（`agent_bootstrap._answerAsk`「齐了才发」），且回显「你选了「…」」
  /// 与「跳过这题 ›」共用同一行 ⇒ 卡区内容高一个字没变（`measuredH 808.0 → 808.0`）⇒
  /// [_settleCardArea] 里那条 `setState` 也不会响 ⇒ 没有任何东西再触发 build ⇒ 卡区永远停在
  /// `pixels=0.0`，第三题整张压在裁切线以下 ⇒ 常驻行停在「还差 1 题」、主 CTA 点了空响应。
  ///
  /// 修法就一条：**在渲染这一屏之前**把要问的每题的把手都造好（幂等），让它和卡片同一帧挂上。
  /// 卡片本体、题干、选项、回显、跳过钮照旧一个字不动（见 `agent_ask_panel.dart` 的 `cardKeys`）。
  void _armAskKeys(AgentUiState state) {
    for (final q in state.questions) {
      _askKey(q.qIdx);
    }
  }

  /// 上一次"滚到该答的那一题"是在什么局面下做的（同一局面不滚第二次，不许跟用户的手打架）。
  String? _askFocusSig;

  /// 把手这一帧还没挂上时**有界**补一次（≤3）。真机上"没有下一次 build"正是这条兜底的用武之地：
  /// 只靠 `addPostFrameCallback` 不够 —— 没人在排帧时它永远不跑，所以连 `scheduleFrame` 一起叫。
  static const int _kAskFocusRetries = 3;
  String? _askFocusPendingSig;
  int _askFocusRetryLeft = 0;

  /// 用户的手此刻正按在卡区上时挂的那一颗：手停再补这一滚（不等手就滚 = 跟用户抢滚动条）。
  bool _askFocusWaitUser = false;

  void _scheduleFocusRetry(String sig) {
    if (_askFocusPendingSig != sig) {
      _askFocusPendingSig = sig;
      _askFocusRetryLeft = _kAskFocusRetries;
    }
    if (_askFocusRetryLeft <= 0) return;
    _askFocusRetryLeft--;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusFirstUnanswered(_snapshot());
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// 卡区此刻是不是正被人拖着 / 在惯性里。
  /// 用 `positions` 而不是 `position`：后者断言"只挂了一个 view"，卡区重排的那一瞬可能同时挂着
  /// 新旧两条 position，真机 logcat 里就见过它 assert（`ScrollController attached to multiple
  /// scroll views`）—— 抢滚动这种事不能靠断言活着。
  bool get _cardAreaScrolling =>
      _askScroll.hasClients && _askScroll.positions.any((p) => p.isScrollingNotifier.value);

  /// 手停之后补那一滚（一次性，自己摘自己）。
  void _onUserScrollEnd() {
    if (_cardAreaScrolling) return; // 还在拖 / 惯性里，等它真停下来
    for (final p in _askScroll.positions) {
      p.isScrollingNotifier.removeListener(_onUserScrollEnd);
    }
    _askFocusWaitUser = false;
    if (mounted) _focusFirstUnanswered(_snapshot());
  }

  AgentUiState _snapshot() =>
      widget.controller?.snapshot ?? ref.read(agentUiProvider.notifier).snapshot;

  /// 缺陷 C 的另一半：配额（[_cardExtent]）负责"装得下"，这一颗负责**装不下时也要把该答的
  /// 那一题摆在眼前**。真机上主 CTA 一直停在「还有 1 题没答，可以点「跳过这题」」，
  /// 就是因为第三张卡压在卡区视口下沿之外 —— 用户不是不想答，是够不着。
  void _focusFirstUnanswered(AgentUiState state) {
    int? target;
    for (final q in state.questions) {
      if (!state.answers.containsKey(q.qIdx) && !state.skipped.contains(q.qIdx)) {
        target = q.qIdx;
        break;
      }
    }
    if (target == null) return;
    final sig = '$target/${state.questions.length}/${state.answers.length}/${state.skipped.length}';
    if (_askFocusSig == sig) return;
    final ctx = _askKey(target).currentContext;
    if (ctx == null || !ctx.mounted) {
      // 把手这一帧还没挂上件（这一帧还没渲染到它）。不能就这样"等下一次重建"——
      // 真机上答完一题并没有第二次重建会来（见 [_armAskKeys]），所以自己补一帧。
      _scheduleFocusRetry(sig);
      return;
    }
    if (_cardAreaScrolling) {
      // 用户的手此刻就在卡区上 ⇒ 这一回不滚，手停再补（sig 还没记账，所以补得上）。
      if (!_askFocusWaitUser) {
        _askFocusWaitUser = true;
        for (final p in _askScroll.positions) {
          p.isScrollingNotifier.addListener(_onUserScrollEnd);
        }
      }
      return;
    }
    _askFocusSig = sig;
    Scrollable.ensureVisible(
      ctx,
      alignment: .02,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  Widget _header(AgentUiState state, bool open) {
    final tierName =
        widget.tierLabel ?? CreationTiers.labelOf(CreationTiers.tierCocreate);
    return Container(
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: CreationPalette.border)),
      ),
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 9),
      child: Row(
        children: [
          const Icon(Icons.support_agent_rounded,
              size: 17, color: CreationPalette.violetBright),
          const SizedBox(width: 7),
          Text(
            tierName,
            style: const TextStyle(
              color: CreationPalette.text,
              fontSize: 15,
              fontWeight: FontWeight.w900,
              letterSpacing: .3,
            ),
          ),
          const SizedBox(width: 7),
          if (state.mode != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: CreationPalette.cyan.withValues(alpha: .1),
                borderRadius: BorderRadius.circular(999),
                border:
                    Border.all(color: CreationPalette.cyan.withValues(alpha: .3)),
              ),
              child: Text(
                state.mode!,
                style:
                    const TextStyle(fontSize: 10.5, color: CreationPalette.cyan),
              ),
            ),
          const Spacer(),
          if (!open)
            const Text(
              '还没对你开放',
              style: TextStyle(fontSize: 11, color: CreationPalette.faint),
            ),
        ],
      ),
    );
  }

  /// 灰度没命中却被人挂上来了：说清楚，并给一条出路，不白屏、不假可用。
  Widget _closedHint() {
    return const Expanded(
      child: Center(
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.hourglass_empty_rounded,
                  size: 30, color: CreationPalette.faint),
              SizedBox(height: 10),
              Text(
                '智能体还在小范围试用，还没轮到你这个账号。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: CreationPalette.muted,
                  fontSize: 13,
                  height: 1.5,
                ),
              ),
              SizedBox(height: 6),
              Text(
                '想马上做歌，回「创建」那一页照样能用。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: CreationPalette.faint,
                  fontSize: 12,
                  height: 1.5,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 上半：聊天流（最新在上），含「助手在想」占位。
  ///
  /// 步骤流**不在这里**了（2026-11-29）：它住在消息区外面的常驻位上（见 [_body]），
  /// 这一格里只留话 —— 过程不许被滚走，也不许占着话的地方。
  Widget _chatStream(AgentUiState state) {
    final entries = state.entries.reversed.toList(growable: false);
    // 离线：整条聊天流换成那张**说人话**的卡（离线整改 §六.2）。
    // 为什么是"换掉"而不是"再多加一行"：智能体没有任何本地能力 —— 唯一出口是服务端那一跳，
    // 断网 100% 失败。留着一个能打的输入框 + 一张绿卡 + 一句客套，就是给用户看一场戏。
    if (state.offline) return _offlineStream(state, entries);
    final empty = entries.isEmpty && state.draft == null && state.steps.isEmpty;
    if (empty) {
      return ListView(
        key: const ValueKey('agent-chat-stream'),
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        children: [AgentChatEmpty(onPrompt: _controller.send)],
      );
    }
    return ListView(
      key: const ValueKey('agent-chat-stream'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      children: [
        // 进行中那一行：按下发送到第一个字回来之间**必须有东西在动**（转的图标 + 走字的秒数），
        // 这是"一没有执行中的反馈跟卡死了一样"的直接对症。文案来自引擎的人话，界面不编句子。
        if (state.busy &&
            (state.awaitingFirstCharacter ||
                (state.draft != null && state.draft!.thinking)))
          AgentThinkingTile(
            label: state.activityLabel ?? '助手在想…',
            clock: state.thinkingClock,
          ),
        if (state.hasDraftText)
          AgentChatBubble(
            entry: AgentChatEntry(
              id: 'draft',
              role: AgentEntryRole.assistant,
              text: state.draft!.content!.trim(),
            ),
          ),
        for (final e in entries) AgentChatBubble(entry: e),
      ],
    );
  }

  /// 离线那一屏。四件事一次交代完（文案全部来自 `engine/agent_offline_copy.dart`，
  /// 本文件只管排布 —— 一句话两个版本是这轮要收的第二种病）：
  /// 连不上、在连哪个地址、现在还能干什么 / 这会儿办不成、一颗**还能点**的「重试」+「改地址」。
  Widget _offlineStream(AgentUiState state, List<AgentChatEntry> entries) {
    // 遗留的旧卡摆在卡**上面**：卡里那句「上面那 N 张卡是上一次连上时办的，不是这一轮」
    // 得真有个所指 —— 常驻状态条就在它上面，那句话指的正是那一排。
    return ListView(
      key: const ValueKey('agent-chat-stream'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      children: [
        AgentOfflineCardTile(
          card: agentOfflineCard(
            // 地址原样念出来：现场排障第一个问题永远是"它到底在连哪儿"。
            serverUrl: state.offlineServerUrl ?? _controller.baseUrl,
            staleCards: state.steps.length,
          ),
          onRetry: _controller.retryLast,
          // 离线时恰恰最需要改地址：以前只有「我的」页里有入口，现场只能 pm clear 救回来。
          onEditAddress: () => editServerUrl(context, ref),
        ),
        for (final e in entries) AgentChatBubble(entry: e),
      ],
    );
  }

  /// 下半：提问卡片区 + 简报卡（与聊天同屏，一起滚，不是弹层）。
  ///
  /// 这里**不再算 `屏幕高 × .55` 那种百分比**，也不再按写死的四成摆：高度由 [_cardExtent]
  /// 按**内容实际高**给（量法见 [_cardContentKey]），三题一次问齐也够得着最后一张的选项；
  /// 装不下时卡区自己内部滚。
  Widget _lowerArea(AgentUiState state) {
    // 把手必须在**渲染它的那一次 build 里就存在**（缺陷 H 的根因，见 [_armAskKeys]）：
    // 卡片本体的 key 由 `AgentAskPanel(cardKeys:)` 用出去，晚一帧就永远挂不上。
    _armAskKeys(state);
    _settleCardArea(state);
    return SingleChildScrollView(
      key: const ValueKey('agent-card-area'),
      controller: _askScroll,
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: Column(
        key: _cardContentKey,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AgentAskPanel(state: state, controller: _controller, cardKeys: _askKeys),
          if (state.showBrief) ...[
            const SizedBox(height: 10),
            AgentBriefCard(state: state, controller: _controller),
          ],
        ],
      ),
    );
  }
}

