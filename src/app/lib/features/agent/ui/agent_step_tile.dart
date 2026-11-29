import 'dart:async';

import 'package:flutter/material.dart';

import '../../create/creation_ui.dart';
import '../engine/agent_offline_copy.dart';
import 'agent_view_model.dart';

/// 助手气泡（§11.4：MusicBox 设计系统重建，配色一律 [CreationPalette]）。
///
/// 注：P7 把 `assistant_surface.dart:664` 的 `_MessageBubble` 提成公共件后，
/// 这个应与那个合并成一份；现在先各自存在，避免本次改动去动别人的文件。
class AgentChatBubble extends StatelessWidget {
  const AgentChatBubble({super.key, required this.entry});

  final AgentChatEntry entry;

  @override
  Widget build(BuildContext context) {
    switch (entry.role) {
      case AgentEntryRole.user:
        return Align(
          alignment: Alignment.centerRight,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 320),
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            decoration: BoxDecoration(
              color: CreationPalette.violet.withValues(alpha: .16),
              borderRadius: BorderRadius.circular(14),
              border:
                  Border.all(color: CreationPalette.violet.withValues(alpha: .3)),
            ),
            child: Text(
              entry.text,
              style: const TextStyle(
                color: CreationPalette.text,
                fontSize: 13.5,
                height: 1.45,
              ),
            ),
          ),
        );
      case AgentEntryRole.notice:
        return Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.info_outline_rounded,
                  size: 13, color: CreationPalette.faint),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  entry.text,
                  style: const TextStyle(
                    color: CreationPalette.faint,
                    fontSize: 11.5,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        );
      case AgentEntryRole.assistant:
        return Align(
          alignment: Alignment.centerLeft,
          child: Container(
            constraints: const BoxConstraints(maxWidth: 340),
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
            decoration: BoxDecoration(
              color: CreationPalette.raised,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: CreationPalette.border),
            ),
            // 模型按 markdown 写，我们按纯文本渲染，等于把源码甩给用户看：真机（小米13
            // 2026-11-28）截图里助手原样打出「**1. 情绪基调**」、句尾还挂着「**」。
            // 只渲染成对的 **加粗**；落单的星号吞掉（流式尾巴只出一半是常态，露半个星号
            // 比没格式更像 bug）。**用户气泡不这么做** —— 那是用户自己打的字，星号归他。
            child: Text.rich(
              TextSpan(
                children: agentMarkdownSpans(
                  entry.text,
                  base: const TextStyle(
                    color: CreationPalette.text,
                    fontSize: 13.5,
                    height: 1.45,
                  ),
                ),
              ),
            ),
          ),
        );
    }
  }
}

/// 「助手在想」占位：只说它在想，绝不把思考原文（reasoning）当回复上屏。
class AgentThinkingTile extends StatefulWidget {
  const AgentThinkingTile({super.key, required this.label, this.clock, this.showSpinner = true});

  final String label;

  /// 从发出请求那一刻起表的秒表（null = 不计时，退化成原来那行静止文案 —— 老调用点不破）。
  ///
  /// 为什么要它：三个静止的点之所以"跟卡死了一样"，是因为屏幕上没有任何证据表明请求还在路上。
  /// 秒针走一格 = 一次"它还活着"的凭据，成本为零。
  final Stopwatch? clock;

  /// 要不要那个转的圈。输入区那一条只要文字在读秒就够（同屏两个圈会像出了 bug）。
  final bool showSpinner;

  /// 秒表刷新节奏。这是**刷新频率**，不是进度：读数一律来自秒表本身，
  /// 界面上没有任何"预计 N 秒"之类的编造（编出来的等待时长迟早被现实打脸）。
  static const Duration _tickEvery = Duration(milliseconds: 500);

  /// 真实等待超过这个时长，追加一句"还在等它回话"。它只描述**此刻的事实**，
  /// 不是承诺，也不是预估。
  static const Duration _stillWaitingAfter = Duration(seconds: 15);

  @override
  State<AgentThinkingTile> createState() => _AgentThinkingTileState();
}

class _AgentThinkingTileState extends State<AgentThinkingTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1100),
  )..repeat();

  Timer? _ticker;
  int _seconds = 0;

  @override
  void initState() {
    super.initState();
    _startTicker();
  }

  @override
  void didUpdateWidget(covariant AgentThinkingTile old) {
    super.didUpdateWidget(old);
    if (!identical(old.clock, widget.clock)) {
      _ticker?.cancel();
      _ticker = null;
      _seconds = 0;
      _startTicker();
    }
  }

  void _startTicker() {
    final c = widget.clock;
    if (c == null) return;
    _seconds = c.elapsed.inSeconds;
    _ticker = Timer.periodic(AgentThinkingTile._tickEvery, (_) {
      if (!mounted) return;
      final s = c.elapsed.inSeconds;
      if (s != _seconds) setState(() => _seconds = s);
    });
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.clock;
    final waiting = c != null && c.elapsed >= AgentThinkingTile._stillWaitingAfter;
    final text = c == null ? widget.label : '${widget.label} $_seconds 秒${waiting ? '，还在等它回话' : ''}';
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Semantics(
        // 读屏要能听见这句在变的文案（否则它对读屏用户就是"什么都没发生"）。
        liveRegion: true,
        child: Row(
          children: [
            // 转 + 呼吸：静止的图标在用户眼里等于"死了"，这一位必须一直在动。
            if (!widget.showSpinner) ...[
              const SizedBox(width: 13),
              const SizedBox(width: 8),
            ] else
            FadeTransition(
              opacity: Tween<double>(begin: .45, end: 1).animate(
                CurvedAnimation(parent: _pulse, curve: Curves.easeInOut),
              ),
              child: const SizedBox(
                width: 13,
                height: 13,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: const TextStyle(
                  color: CreationPalette.muted,
                  fontSize: 12.5,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 步骤流（§11.4：替代 TongYi-Lite 的 agent_workflow / turn_clock）。
/// 令牌色状态点取自**真相**（`AgentStepTruth`）：green=服务器已回话 · cyan=正在办 ·
/// amber=没办成 / 没连上，没办 / 等你点头 · faint=本机自带，没问过服务器。
/// 「办好了 / 有结果了 / 办完了」这一类含糊话在 2026-11-28 离线整改里整类作废 ——
/// 它把"服务端办成了"和"我本地翻了段文字"渲染成同一件事。
/// 助手气泡的 markdown-lite：只认成对的 `**加粗**`，其余星号一律吞掉。
///
/// 为什么要专门写这个：模型的回答是按 markdown 写的（真机实录「就按这三条来：**安静专注 /
/// 纯音乐（无人声）/ Lo-fi**」），而气泡原来是裸 `Text` —— 星号被原样念出来，用户看到的是
/// 源码而不是话。落单的星号必须吞：流式输出尾巴上只写出一半 `**` 是常态。
List<InlineSpan> agentMarkdownSpans(String src, {required TextStyle base}) {
  final re = RegExp(r'\*\*([^*]+)\*\*');
  final out = <InlineSpan>[];
  var last = 0;
  for (final m in re.allMatches(src)) {
    if (m.start > last) {
      out.add(TextSpan(text: src.substring(last, m.start), style: base));
    }
    out.add(TextSpan(
      text: m.group(1),
      style: base.copyWith(fontWeight: FontWeight.w700),
    ));
    last = m.end;
  }
  if (last < src.length) {
    out.add(TextSpan(
      text: src.substring(last).replaceAll('*', ''),
      style: base,
    ));
  }
  return out;
}

class AgentStepTile extends StatelessWidget {
  const AgentStepTile({super.key, required this.step});

  final AgentStep step;

  /// 状态点与状态字：一律由**真相**（`step.truth`）决定，不再由 `state==done` 直接点绿。
  ///
  /// 旧写法是 `done → (green, '办好了')`，而 `done` 是引擎回一个 `ok` 就推出来的 ——
  /// 既不看连通性，也不问这一步有没有服务器背书。于是断网那一屏并排挂着两张绿卡，
  /// 而 `load_skill` 只是从 APK 里翻出一段文字（一个字节都没出网）也念「办好了」：
  /// 老板判词里那句「二、顶部那堆不知所谓」就是这两处凑出来的。
  ///
  /// 现在**成功态只有 `serverDone` 配亮**（判据走 `agentMayShowSuccess()`，界面自己不判 ok）。
  /// 配色仍全部取 [CreationPalette]，本文件不新增任何色值（§11.2）。
  (Color, String) get _dot {
    // 票那一档不是"办成了"，是在等人点头：它由 state 带出来，与真相无关。
    if (step.state == AgentStepState.awaiting) {
      return (CreationPalette.amber, '等你点头');
    }
    final word = agentStepTruthLabel(step.truth);
    // 唯一能亮绿灯的一档 —— 判据用 `agentMayShowSuccess()`，界面这边**不自己判 ok**。
    if (agentMayShowSuccess(step.truth)) return (CreationPalette.green, word);
    switch (step.truth) {
      case AgentStepTruth.working:
        return (CreationPalette.cyan, word);
      case AgentStepTruth.localOnly:
        // 本机自带：它确实返回了内容，但那内容从来没经过服务器 —— 灰着说，不装办成。
        return (CreationPalette.faint, word);
      case AgentStepTruth.failed:
      case AgentStepTruth.offline:
        return (CreationPalette.amber, word);
      case AgentStepTruth.none:
        // 连是哪一步都不知道：宁可不给状态字，也不编一个「办好了」出来。
        return (CreationPalette.faint, '');
      case AgentStepTruth.serverDone:
        // 到不了这儿（上面 agentMayShowSuccess 已经接走）；写出来是为了让这个 switch
        // 对枚举穷尽 —— 以后谁加一档，编译器会在这里逼他想清楚"这一档配什么颜色"。
        return (CreationPalette.faint, word);
    }
  }

  @override
  Widget build(BuildContext context) {
    final (color, stateLabel) = _dot;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Semantics(
        label: '${step.label}，$stateLabel',
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 5, right: 8),
              child: Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: color,
                  shape: BoxShape.circle,
                ),
              ),
            ),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    step.label,
                    style: const TextStyle(
                      color: CreationPalette.muted,
                      fontSize: 12.5,
                      height: 1.35,
                    ),
                  ),
                  if ((step.detail ?? '').isNotEmpty)
                    Text(
                      step.detail!,
                      style: const TextStyle(
                        color: CreationPalette.faint,
                        fontSize: 11.5,
                        height: 1.35,
                      ),
                    ),
                ],
              ),
            ),
            Text(
              stateLabel,
              style: TextStyle(fontSize: 10.5, color: color),
            ),
          ],
        ),
      ),
    );
  }
}

/// 步骤流容器：没有步骤就不占位；有条目时**屏上只摆最新那一条**。
///
/// 为什么收（2026-11-28 老板判词「感觉卡片提问占的位置太多，智能体消息没啥位置看了，
/// 顶部你还搞那堆消息，消息能否就显示一条最新的就好，塞不下了」）：
/// 步骤卡是**过程**，助手说的话才是**主角**。原来 N 步就往下堆 N 张卡，四步就能把聊天区
/// 顶出屏幕 —— 而用户真正要读的那一句被挤到看不见的地方。
///
/// 收成什么样：
/// · 屏上一条 [AgentStepTile]（最近有变化的那一步）+ 一行折叠入口「刚才 4 步 · 看」；
/// · 点「看」展开完整列表（含这一条），再点「收起」折回去 —— 折叠**必须**能展开回来，
///   这颗钮永远可点，不 disabled、不 Opacity(0)、不换位置。
///
/// 「最新一条」按**真实时序**判，不按列表末尾猜：见 [_observe]。
class AgentStepFlow extends StatefulWidget {
  const AgentStepFlow({super.key, required this.steps});
  final List<AgentStep> steps;

  /// 折叠行上那两个字（老板原话里的「看」；展开后换成「收起」）。
  static const String openWord = '看';
  static const String closeWord = '收起';

  /// 折叠入口的固定 key：测试与读屏都靠它找到这颗钮（不许因为展开而换掉或挪走）。
  static const Key toggleKey = ValueKey('agent-step-flow-toggle');

  @override
  State<AgentStepFlow> createState() => _AgentStepFlowState();
}

class _AgentStepFlowState extends State<AgentStepFlow> {
  bool _expanded = false;

  /// 步骤 → 它**最后一次真的变了**的时刻（自增序号，越大越新）。
  ///
  /// 为什么不能用 `steps.last`：列表是**开工顺序**追加的（见 `ToolCallRequested` 的
  /// `...state.steps, step`），可"谁最后有动静"是另一件事 —— 先起的那步慢、后起的那步快，
  /// 结果回来时最该露面的显然是先起的那条。所以每次刷这一屏，就把**签名变了**的步骤记一次
  /// 当下时刻；屏幕上永远摆序号最大的那条。签名没变的步骤不记新时刻（否则每帧重绘都会把
  /// "最新"抖成最后一条，跟按末尾猜没区别）。
  final Map<String, int> _changedAt = <String, int>{};
  final Map<String, String> _signatures = <String, String>{};
  int _clock = 0;

  /// 给每条步骤算一个稳定 key。引擎给的是 tool call id（天然唯一）；
  /// 万一两条撞了 id 或没带 id，就补上下标，绝不让两条共用同一份时序记录。
  List<String> _keysOf(List<AgentStep> steps) {
    final seen = <String>{};
    return [
      for (var i = 0; i < steps.length; i++)
        () {
          final base = steps[i].id.trim().isEmpty ? 'step' : steps[i].id.trim();
          var k = base;
          var n = 1;
          while (!seen.add(k)) {
            k = '$base#$n';
            n++;
          }
          return k;
        }()
    ];
  }

  /// 观察一遍（只写自己的缓存，不改 widget、不 setState）。
  List<String> _observe(List<AgentStep> steps) {
    final keys = _keysOf(steps);
    final live = keys.toSet();
    for (var i = 0; i < steps.length; i++) {
      final s = steps[i];
      final sig = '${s.state}|${s.truth}|${s.label}|${s.detail ?? ''}';
      final k = keys[i];
      if (_signatures[k] != sig) {
        _signatures[k] = sig;
        _changedAt[k] = ++_clock; // 同一屏里后出现的条目序号更大 = 更靠后，正是我们要的次序
      }
    }
    // 步骤被清掉（例如新的一轮重开）就把旧记录一并扔掉，别让上一步的"时刻"赖着不走。
    _signatures.removeWhere((k, _) => !live.contains(k));
    _changedAt.removeWhere((k, _) => !live.contains(k));
    return keys;
  }

  /// 屏上该露面的那一条：最近有变化的那条。
  int _latestIndex(List<AgentStep> steps, List<String> keys) {
    var best = 0;
    var bestAt = -1;
    for (var i = 0; i < steps.length; i++) {
      final at = _changedAt[keys[i]] ?? -1;
      if (at >= bestAt) {
        bestAt = at;
        best = i;
      }
    }
    return best;
  }

  /// 收起态除了"最近有动静的那一条"，还要**常驻**这一批的终态行。
  ///
  /// 为什么要有这个"钉住"（2026-11-29 小米13 `.ag7` 真机，`tmp/evidence/mi13-ag7/`）：
  /// 上一版把 job 的终态接到了真源，state 里是对的 —— 真机屏上却什么都没有。
  /// 因为收起态只摆 `_latestIndex` 那**一条**：job 定性之后，只要屏上还有别的东西动过
  /// （模型又起一步、下一条工具卡回了话），那条失败就被挤进「刚才 N 步 · 看」里面。
  /// 取证那几张 `71/72/73-r5-failed*.png` 收起态什么都没，`75-r5-receipt-expanded.png`
  /// 是**误点「看」**才拍到的 —— "点一下才看得见"不叫看得见。
  ///
  /// 只钉 `job` 这一族、且**真源已经定性**的那条：
  ///  · `working` 不钉 —— 那条本来就是最新一条，而且"还没问着"挂成一条常驻状态，
  ///    等于把我们自己的没问着说成后台的进度（与 V46-④ 那条红线同一条调子）；
  ///  · 只钉**最后**一批：连着派两批时屏上说最近那一批，更早的仍在折叠清单里；
  ///  · `toolName == kAgentJobToolName` 是硬条件 —— 模型自己那堆步骤卡（library.search 之流）
  ///    各自被 `TurnStarted` 标过的"没等到结果"是合法状态，不许借这条通道常驻。
  AgentStep? get _pinned {
    for (var i = widget.steps.length - 1; i >= 0; i--) {
      final s = widget.steps[i];
      if (s.toolName != kAgentJobToolName) continue;
      switch (s.truth) {
        case AgentStepTruth.failed:
        case AgentStepTruth.offline:
        case AgentStepTruth.serverDone:
          return s; // 真源定过性的那一条（成了 / 没办成 / 没连上，没办）
        case AgentStepTruth.working:
        case AgentStepTruth.none:
        case AgentStepTruth.localOnly:
          return null; // 最近这一批还没定性：不钉，见上面第二条
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final steps = widget.steps;
    if (steps.isEmpty) {
      // 没步骤就不占位；顺手把时序记录清干净 —— 下一轮万一复用了同名的步骤 id，
      // 不许拿着上一轮的"时刻"决定谁露面。
      _observe(const <AgentStep>[]);
      return const SizedBox.shrink();
    }
    final keys = _observe(steps);
    final n = steps.length;
    final latest = steps[_latestIndex(steps, keys)];
    final pinned = _pinned;
    // 只有一条时没什么可折叠的：不摆那行「刚才 1 步 · 看」糊用户。
    // 但一旦是展开态就必须留着那行 —— 展开着却没了「收起」，等于把人关在里面。
    final foldable = n > 1 || _expanded;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(11, 9, 11, 5),
        decoration: BoxDecoration(
          color: CreationPalette.surface,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: CreationPalette.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 收起态：常驻的那一条（如果有）+ 最近有动静的那一条；展开态：整份列表（下面那组）。
            // 两条是同一条时只摆一次（`_pinned` 与 `latest` 去重），不许并排出现两遍。
            if (!_expanded) ...[
              if (pinned != null && pinned.id != latest.id) AgentStepTile(step: pinned),
              AgentStepTile(step: latest),
            ],
            if (foldable) _foldLine(n),
            if (_expanded)
              for (final s in steps) AgentStepTile(step: s),
          ],
        ),
      ),
    );
  }

  /// 那一行折叠入口：「刚才 4 步 · 看」/「刚才 4 步 · 收起」。
  ///
  /// 整行都是钮（不是只有那两个字能点），并挂 [Semantics] —— §11.6：点不到就是要红。
  Widget _foldLine(int n) {
    final word = _expanded ? AgentStepFlow.closeWord : AgentStepFlow.openWord;
    return Semantics(
      button: true,
      enabled: true,
      label: '刚才 $n 步，$word',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          key: AgentStepFlow.toggleKey,
          // 永远可点：这里没有任何"忙时就别点了"的分支 —— 读一眼清单不该被网络状态扣住。
          onTap: () => setState(() => _expanded = !_expanded),
          child: Padding(
            padding: const EdgeInsets.only(top: 3, bottom: 3, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '刚才 $n 步',
                  style: const TextStyle(
                    color: CreationPalette.faint,
                    fontSize: 11.5,
                    height: 1.35,
                  ),
                ),
                const Text(
                  ' · ',
                  style: TextStyle(
                    color: CreationPalette.faint,
                    fontSize: 11.5,
                    height: 1.35,
                  ),
                ),
                Text(
                  word,
                  style: const TextStyle(
                    color: CreationPalette.cyan,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w800,
                    height: 1.35,
                  ),
                ),
                Icon(
                  _expanded
                      ? Icons.expand_less_rounded
                      : Icons.expand_more_rounded,
                  size: 14,
                  color: CreationPalette.faint,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 会话空态：必须给出路（§11.5），不许只留一句"暂无内容"。
///
/// 三条建议**全是要干活的事**（2026-11-28 产品拍板）：这里原来有一条「这次要花多少积分？」，
/// 等于我们主动把用户往钱上引 —— 活还没干就先谈价，是计费台不是产品。想问价的人自己会打字问，
/// 我们不摆在门面上。
class AgentChatEmpty extends StatelessWidget {
  const AgentChatEmpty({
    super.key,
    required this.onPrompt,
    this.prompts = const [
      '来一首深夜加班听的歌',
      '把刚才那首改得慢一点',
      '换个风格再来一版',
    ],
  });

  final ValueChanged<String> onPrompt;
  final List<String> prompts;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '想到什么说什么，我来把这首歌拼齐。',
          style: TextStyle(
            color: CreationPalette.muted,
            fontSize: 13,
            height: 1.45,
          ),
        ),
        const SizedBox(height: 9),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final p in prompts)
              Semantics(
                button: true,
                label: '照这句开始：$p',
                child: Material(
                  color: CreationPalette.field.withValues(alpha: .7),
                  borderRadius: BorderRadius.circular(12),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => onPrompt(p),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 8),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.north_east_rounded,
                              size: 12, color: CreationPalette.cyan),
                          const SizedBox(width: 5),
                          Text(
                            p,
                            style: const TextStyle(
                              color: CreationPalette.muted,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}
