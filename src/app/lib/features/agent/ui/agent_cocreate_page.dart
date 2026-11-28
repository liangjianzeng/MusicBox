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
/// · **上半 = 聊天流 = 主角**：助手说的话排在最前，它办的事只露**最近一条**步骤卡
///   （[AgentStepFlow]：旧的收成一行「刚才 N 步 · 看」，点开才展开整份清单）——
///   过程是给眼睛扫的，话才是给人读的，别拿卡片把话顶出屏幕；
/// · **下半 = 主动提问卡片区**：至多 3 题、选择式、与聊天**同屏**——开场一次问齐，
///   不做分步向导、不做弹层（分步 = 用户不知道还要答几题）；
///   每题只有**题干 + 选项**（[AgentAskPanel]），同一句引导语不许在区头和卡里各念一遍；
/// · 消息区 : 卡片区 = 6 : 4 的弹性配额（见 [_body]）：卡片不许把消息区压到六成以下，
///   也不许把输入区顶出屏幕；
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

  /// 消息区 : 卡片区 = 6 : 4（见 [_body] 的版面纪律）。
  /// 是**弹性配额**不是像素：卡片抢不走消息区的六成可视高度。
  static const int kMessageFlex = 6;
  static const int kCardFlex = 4;

  /// 步骤流必须带一个**永久 key**（2026-11-28）。
  ///
  /// 为什么：聊天流是 `ListView(children: [...])`，上面多出一条气泡/一行「助手在想」
  /// 就把下面所有件的槽位往后挪一格；没有 key 的话 Flutter 按槽位认件，步骤流会被**当成
  /// 新建的件**重建 —— 用户刚点开的清单自己收回去（"折叠必须能展开回来"当场失效），
  /// 那份"谁最后有动静"的时序记录也一起清零，"最新一条"就退化成按列表顺序猜。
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
    final open = cocreateEnabledOf(rc) || widget.controller != null;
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

  /// 版面分配（2026-11-28 老板判词：「卡片提问占的位置太多，智能体消息没啥位置看了」）。
  ///
  /// 三条都靠**布局约束**成立，不写死一个像素，也就不怕换机型：
  /// · 消息区与卡片区按 [kMessageFlex] : [kCardFlex] 抢输入框以上的那块地方 ——
  ///   卡片再怎么堆，也抢不走消息区的六成可视高度；
  /// · 卡片区自己内部滚（[SingleChildScrollView]），撑满配额也只是在自己那一格里滚，
  ///   不会把上面的消息区顶没；
  /// · 输入区是 Column 里的**定高件**，排在弹性区之外 —— 卡片永远顶不到它下面，
  ///   「看不见输入框」这一条从结构上就不成立。
  ///
  /// 没有卡片时（没提问、没简报）消息区独占，配额自动全是它的。
  List<Widget> _body(AgentUiState state) {
    final hasCards = state.questions.isNotEmpty || state.showBrief;
    return [
      Expanded(flex: kMessageFlex, child: _chatStream(state)),
      if (hasCards) Expanded(flex: kCardFlex, child: _lowerArea(state)),
      CreationDock(
        child: AgentComposer(
          controller: _controller,
          input: _input,
          voice: _voice,
        ),
      ),
    ];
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

  /// 上半：聊天流（最新在上），含「助手在想」占位与**只露最近一条**的步骤流。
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
        AgentStepFlow(key: _stepFlowKey, steps: state.steps),
        for (final e in entries) AgentChatBubble(entry: e),
      ],
    );
  }

  /// 离线那一屏。四件事一次交代完（文案全部来自 `engine/agent_offline_copy.dart`，
  /// 本文件只管排布 —— 一句话两个版本是这轮要收的第二种病）：
  /// 连不上、在连哪个地址、现在还能干什么 / 这会儿办不成、一颗**还能点**的「重试」+「改地址」。
  Widget _offlineStream(AgentUiState state, List<AgentChatEntry> entries) {
    // 遗留的旧卡摆在卡**上面**：卡里那句「上面那 N 张卡是上一次连上时办的，不是这一轮」
    // 得真有个所指 —— 我们刚刚才把它们的状态字从「办好了」改成真话。
    return ListView(
      key: const ValueKey('agent-chat-stream'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      children: [
        AgentStepFlow(key: _stepFlowKey, steps: state.steps),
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
  /// 这里**不再算 `屏幕高 × .55` 那种百分比**：那个数只管住卡自己别长太高，管不住它把
  /// 上面的消息区压成一条缝（六成地板在 [_body] 的弹性配额里，由布局本身保证）。
  /// 卡片区自己内部滚：内容再多也只在自己那一格里滚。
  Widget _lowerArea(AgentUiState state) {
    return SingleChildScrollView(
      key: const ValueKey('agent-card-area'),
      controller: _askScroll,
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          AgentAskPanel(state: state, controller: _controller),
          if (state.showBrief) ...[
            const SizedBox(height: 10),
            AgentBriefCard(state: state, controller: _controller),
          ],
        ],
      ),
    );
  }
}

