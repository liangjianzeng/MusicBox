/// 端侧智能体主循环（纯 Dart，禁止 import material —— 方案 §3.1 / §3.6）。
///
/// 形态：多回合「模型 → 工具 → 回填 → 再问模型」，直到模型自己收口或撞护栏。
///
/// 四条**必须自建**的闸门（TongYi-Lite 一条都没有，方案 §3.6）：
/// 1. 每回合 token / 成本硬闸门（它的 `TurnMeter` 只是读数，我们这里是闸门）；
/// 2. 步数上限 + 撞上限不死停的收敛注入（wrap-up），仍不收口则抛预算异常；
/// 3. **工具级连续失败熔断**：同一工具连续失败 ≥ [AgentEngineConfig.consecutiveFailureLimit]
///    次 → 本回合起对该工具直接停止调用（回填「已停用」而不是真去调）；
/// 4. 单回合工具调用总次数 / 单工具调用次数上限（联网类尤其要封）。
///
/// ⚠️ 思考模型的回复纪律（方案附录 A，本项目实测确认）：
/// 回复**只**取 `message.content`；`reasoning` 只发 [AgentReasoningRecorded] 事件，
/// 永不进回复、永不回填模型。`content ?? reasoning` 那种兜底是错的。
library;

import 'dart:async';

import '../agent_config.dart';
import '../skills/skill_provider.dart';
import 'agent_errors.dart';
import 'agent_events.dart';
import 'agent_guardrails.dart';
import 'agent_messages.dart';
import 'agent_registry.dart';
import 'agent_tool.dart';
import 'agent_transport.dart';

/// 事件出口（UI 侧订阅后按 [AgentEvent.userLabel] 渲染，配色走 CreationPalette）。
typedef AgentEventSink = void Function(AgentEvent event);

/// 一次回合的结果。
class AgentRunResult {
  const AgentRunResult({
    required this.text,
    required this.stopReason,
    required this.usage,
    required this.steps,
    required this.newMessages,
    this.loadedSkills = const [],
    this.deprecatedTools = const [],
    this.trippedTools = const [],
    this.budget,
    this.transportError,
    this.transportCode,
    this.sessionId,
    this.warnings = const [],
    this.degradationNotices = const [],
  });

  /// 本回合的**可归因降级**清单（审计那份：`工具名：原因`，带被操作的 id）。
  ///
  /// 它是查事故的凭据，**不是**上屏的那一行 —— 上屏走下面那份。两份是两条数据，
  /// 谁也不许拿对方删字当己方（2026-12-02，lead 拍板；判词 `test/agent_manual_card_status_truth_test.dart`）。
  final List<String> warnings;

  /// 本回合降级**上屏那一行**（屏幕那份，人话，零内部名 / 零 raw id / 零钱字）。
  ///
  /// 由工具自己写（`AgentToolResult.degradationNotice`），执行器只搬运不改字；
  /// 防腐层把它拼成 `TurnFinished.notice`。与 [warnings] 同序同源（同一次降级两条各一句），
  /// 但**内容不同**：那份留内部名给审计，这份给人看。
  final List<String> degradationNotices;

  /// 服务端创建/复用的智能体会话 id（宿主该存下来，下一回合带回来）。
  final String? sessionId;

  /// 给用户看的正文。**永不含 reasoning**。
  final String text;

  final AgentStopReason stopReason;
  final AgentUsage usage;
  final int steps;

  /// 本次回合新增的消息（含 user / assistant / tool），供服务端事件镜像（§3.4）。
  final List<AgentChatMessage> newMessages;

  final List<String> loadedSkills;
  final List<String> deprecatedTools;
  final List<String> trippedTools;

  /// [stopReason] == budget 时携带（runGuarded 用）。
  final AgentBudgetExceededException? budget;

  /// 传输失败时的可读原因。
  final String? transportError;

  /// 传输失败时 `AgentTransportException.code`（其余为 null）。
  ///
  /// 与 [transportError] 成对：那句人话是给用户念的，这个码是给接线层**分档**用的
  /// （自伤码不点亮离线卡 —— 判据见 `agent_offline_copy.dart` 的 [kAgentSelfInflictedCodes]）。
  final String? transportCode;

  /// 本回合正常问完（正文给了用户）或被澄清题就地收口 —— 两种都算办成了。
  ///
  /// `awaitingUser` 不是失败：题已经挂到用户眼前了，剩下的沉默是在等人，不是在等模型。
  bool get ok =>
      stopReason == AgentStopReason.completed ||
      stopReason == AgentStopReason.awaitingUser;
}

/// 主循环。
class AgentRunner {
  AgentRunner({
    required AgentTransport transport,
    required AgentToolRegistry registry,
    AgentEngineConfig config = const AgentEngineConfig(),
    AgentGuardrails? guardrails,
    AgentEventSink? onEvent,
    this.modelKey,
    this.systemPrompt,
    this.skillsCatalogText,
    this.skillsCatalogProvider,
    this.memoryText,
    this.personaText,
    this.skillLedger,
  })  : _transport = transport,
        _registry = registry,
        _config = config,
        _guardrails = guardrails ?? config.buildGuardrails(),
        _onEvent = onEvent;

  final AgentTransport _transport;
  final AgentToolRegistry _registry;
  final AgentEngineConfig _config;
  final AgentGuardrails _guardrails;
  final AgentEventSink? _onEvent;

  /// 模型档位 key（注册表按模型层过滤用；null = 不分档）。
  final String? modelKey;

  /// 基础 system 段（不含人格/技能目录/记忆）。
  final String? systemPrompt;

  /// 技能目录（每回合常驻的一行短句集，方案 §4.1）。
  ///
  /// ⚠️ 这是**装配那一刻的快照**，只当兜底：装配之后才合并进来的服务端技能（rank 150 下发层）
  /// 不会出现在这里。能给 [skillsCatalogProvider] 就给，别拿这一份当真值 —— 当年
  /// `refreshSkills()` 全仓没人调 + 这一份又是冻结字符串，两件事叠在一起，
  /// 服务端下发那条通道从接上那天起就没生效过（模型永远只见 APK 内置那几条）。
  final String? skillsCatalogText;

  /// 技能目录的**活取**出口（2026-12-01 补的这条链）。每步现取一次，于是
  /// 「服务端下发的技能合并进来」这件事会在**下一步**立刻反映到模型看见的目录里，
  /// 而不是等下一次冷启动。null = 沿用 [skillsCatalogText] 那份快照（老调用方与测试的形状）。
  final String? Function()? skillsCatalogProvider;

  /// `music.memory` 注入段（方案 §4.7 缺口 B：置于纪律之前，且不得覆盖纪律）。
  final String? memoryText;

  /// 智能体人格（追加段，置于工具/审批纪律之前，方案 §2.4）。
  final String? personaText;

  /// 技能装载台账（用于「本回合装了哪些技能」与去重播报）。
  final SkillLoadLedger? skillLedger;

  /// `load_skill` 的注册名（引擎不 import tools/，按名字识别）。
  static const String loadSkillToolName = 'load_skill';

  /// `agent.ask_user` 的注册名（同上：按名字识别，不 import tools/）。
  ///
  /// 主循环认这个名字是为了「问完就地收口」：把工具结果再发回模型，它只会自问自答
  /// 替用户选一个（真机 K90 上就是这个现象）。这个名字与 `tools/ask_tools.dart` 里的
  /// `kAskUserToolName` 逐字一致 —— 引擎刻意不 import tools/，所以这份重复是有意的，
  /// 改一处必须改两处。
  static const String askUserToolName = 'agent.ask_user';

  void _emit(AgentEvent e) => _onEvent?.call(e);

  // ── 真流式（2026-11-28）：模型一边说，界面一边长字 ──────────────────────────
  /// 本步"发出请求"的时刻 —— 界面用它把「从发出到第一个字」那段最难熬的空白
  /// 变成**看得见的等待**，而不是三个静止的点（老板原话：一没有执行中的反馈跟卡死了一样）。
  DateTime? _stepAskedAt;
  DateTime? _firstDeltaAt;
  final StringBuffer _streamed = StringBuffer();

  /// 本步已经流出去的字数（诊断与"说到一半 ≠ 说完"的判据）。
  int _streamedChars = 0;

  /// 向模型要一次回答：**能流式就流式，不能就整段**，两条路返回同一个形状。
  ///
  /// 为什么两条路必须同形：后续的 token 闸门 / 工具分派 / 空回复兜底全都只看
  /// [AgentLlmReply] 那一份形状。让流式另开一套状态，就是"流式那半边偷偷绕过了护栏"的开始。
  ///
  ///  · 流式：每来一帧正文发一枚 [AgentAssistantDelta]（界面逐字渲染），
  ///    **收尾仍由既有的 [AgentAssistantText] 带全文定稿** —— 增量与定稿两条腿都在，
  ///    尾巴上那半个星号也靠这次定稿被 markdown 重排掉；
  ///  · 整段：不发明中间态，与今天的行为一字不差（向后兼容的根）。
  ///
  /// ⚠️ 工具调用**不经这条路**：正文是增量、工具调用是整份（服务端在收尾帧一次带回），
  ///    所以"这一轮到底有没有工具调用"永远以 [AgentLlmReply.toolCalls] 为准，不会因为流式而丢。
  Future<AgentLlmReply> _askModel(AgentLlmRequest request, int step, int turnIndex) async {
    final t = _transport;
    final canStream = _config.streamingEnabled && t is AgentStreamingCapable;
    _stepAskedAt = DateTime.now();
    _firstDeltaAt = null;
    _streamedChars = 0;
    _streamed.clear();
    if (!canStream) return t.complete(request);
    final askedAt = _stepAskedAt!;
    return (t as AgentStreamingCapable).completeStream(request, (d) {
      if (d.isEmpty) return;
      final first = _firstDeltaAt == null;
      final at = DateTime.now();
      _firstDeltaAt ??= at;
      _streamedChars += d.length;
      _streamed.write(d);
      _emit(AgentAssistantDelta(
        step: step,
        turnIndex: turnIndex,
        text: d,
        first: first,
        elapsedMs: at.difference(askedAt).inMilliseconds,
      ));
    });
  }

  /// 跑一个用户回合。撞预算护栏**抛出** [AgentBudgetExceededException]。
  Future<AgentRunResult> run({
    /// 服务端返回过的会话 id；首次可为 null —— 服务端会创建并回传，后续步骤自动带上。
    String? sessionId,
    required String userText,
    List<AgentChatMessage> history = const [],
    String? systemPrompt,
    int? turnIndex,
    String? memoryTextOverride,
  }) async {
    final cfg = _config;
    var currentSessionId = sessionId;
    var forcedCompactions = 0;
    final turn = turnIndex ?? _historyTurn(history);
    final newMessages = <AgentChatMessage>[];
    if (userText.trim().isNotEmpty) newMessages.add(AgentChatMessage.user(userText));

    _emit(AgentTurnStarted(turnIndex: turn, preview: _clip(userText, 60)));

    final budget = _TurnBudget(cfg);
    final breaker = _ToolCircuitBreaker(cfg.consecutiveFailureLimit);
    final perToolCalls = <String, int>{};
    final loadedSkills = <String>[];
    // 本回合模型点过的**不在册**能力名 → 点名次数（2026-12-02）。
    //
    // 为什么按回合、不按引擎寿命：护栏那份 `_guardrails.unknownToolNames` 是引擎级的集合，
    // 同一个名字第二次撞见时它已经"报过了"—— 而日志要的恰恰是**这一次 run 里它又点了**，
    // 归因（哪个回合、第几步、哪一次调用）只有按 run 数才对得上。去重也在这儿做：
    // 一个名字一个 run 最多两行（首次一行 + 真熔断那一档一行），免得模型反复喊同一个名字
    // 把 `[MB-STREAM]` 刷爆（刷屏的日志等于没有日志）。
    final unknownToolHits = <String, int>{};
    final runWarnings = <String>[];
    // 同一次降级的**两份数据**（2026-12-02，lead 拍板）：上面那份是可归因的审计（带工具名与
    // 被操作的 id，查事故用），下面那份是屏上那一行（工具自己写的人话，零内部名）。
    // 屏上那行**永远不许**从 `runWarnings` 搬 —— 那是"先写脏再洗"，老板定过死规矩的反面。
    final runNotices = <String>[];
    var trippedOnlyRounds = 0; // 连续「只会调已停用能力」的轮数（连续两轮才收口）
    var step = 0;
    var wrapups = 0;
    var cap = cfg.maxStepsPerTurn; // 收敛轮会往上加（撞上限不死停）
    var partialText = '';

    AgentRunResult mk({
      required String text,
      required AgentStopReason reason,
      String? error,
      String? code,
      AgentBudgetExceededException? budgetError,
    }) =>
        AgentRunResult(
          text: text,
          stopReason: reason,
          usage: budget.usage,
          steps: step,
          newMessages: newMessages,
          loadedSkills: loadedSkills,
          deprecatedTools: _guardrails.unknownToolNames.toList(),
          trippedTools: breaker.tripped,
          budget: budgetError,
          transportError: error,
          transportCode: code,
          sessionId: currentSessionId,
          warnings: List.unmodifiable(runWarnings),
          degradationNotices: List.unmodifiable(runNotices),
        );

    String composedSystem() => composeAgentSystemPrompt(
          base: systemPrompt ?? this.systemPrompt,
          persona: personaText,
          memory: memoryTextOverride ?? memoryText,
          // 活取优先：装配之后合并进来的服务端技能要能在下一步进目录（见 skillsCatalogProvider）。
          skillsCatalog: skillsCatalogProvider?.call() ?? skillsCatalogText,
          extra: cfg.systemNotes,
        );

    while (true) {
      // ① 派发前硬闸门：上一轮读数超限就不许再发一次请求。
      _enforce(budget, partial: partialText);

      if (step >= cap) {
        if (wrapups >= cfg.maxWrapups) {
          throw _budgetStop(AgentBudgetKind.steps, cfg.hardStepCap, step, budget,
              partialText);
        }
        // 撞上限不死停：加一段收敛预算 + 注入收敛指令，逼模型用已有信息收口（方案 §3.1）。
        wrapups++;
        cap += cfg.wrapupSteps;
        newMessages.add(AgentChatMessage.user(
            '已达到本轮的步骤上限，请不要再调用任何能力，'
            '直接用你已经拿到的信息给出结论与下一步建议。'));
        _emit(AgentConvergenceInjected(wrapup: wrapups));
      }

      step++;
      _emit(AgentStepStarted(step: step, totalCap: cap));

      final rails = forcedCompactions > 0
          ? AgentGuardrails(
              contextTokenBudget:
                  (cfg.contextTokenBudget ~/ (2 * forcedCompactions)).clamp(1200, 1000000),
              toolResultMaxChars: cfg.toolResultMaxChars ~/ 2,
              keepRecentMessages: cfg.keepRecentMessages,
              maxArgumentRetries: cfg.maxArgumentRetries,
            )
          : _guardrails;
      final projection = rails.compact(
        messages: [...history, ...newMessages],
        systemPrompt: composedSystem(),
      );
      if (projection.compacted) {
        _emit(AgentContextCompacted(
          tokensBefore: projection.tokensBefore,
          tokensAfter: projection.tokensAfter,
          droppedItems: projection.droppedItems,
        ));
      }

      final request = AgentLlmRequest(
        sessionId: currentSessionId,
        turnIndex: turn,
        messages: projection.messages,
        tools: _registry.schemas(modelKey: modelKey),
        toolChoice: 'auto',
        maxTokens: cfg.maxTokensPerStep,
        thinkingEnabled: cfg.thinkingEnabled,
        // 只在传输层真的接上了流式出口时才生效；没接上自动退回整段（见 RemoteAgentTransport）。
        streaming: cfg.streamingEnabled,
      );

      AgentLlmReply reply;
      try {
        reply = await _askModel(request, step, turn);
      } on AgentBudgetExceededException {
        rethrow;
      } catch (e) {
        final te = e is AgentTransportException
            ? e
            : const AgentTransportException('NETWORK', '连不上服务，请稍后再试');
        // —— 分码处置（服务端 api/agent.js 的语义，一律不许「原样重试」蒙混）——
        if (te.sessionBroken) {
          // 409 SESSION_BROKEN：这是**预算护栏**，不是故障。文案必须诚实。
          final ex = AgentBudgetExceededException(
            kind: AgentBudgetKind.cost,
            limit: 0,
            used: budget.cost,
            steps: step,
            usage: budget.usage,
            partialText: partialText,
          );
          _emit(const AgentBudgetBlocked(detail: 'session_broken', userLabel: '这一轮到此为止了'));
          _emit(AgentTurnFinished(
              stopReason: AgentStopReason.budget, steps: step, text: ex.message));
          return mk(
              text: partialText.trim().isEmpty
                  ? ex.message
                  : '${partialText.trim()}\n\n${ex.message}',
              reason: AgentStopReason.budget,
              budgetError: ex);
        }
        if (te.grayedOff) {
          // 403/404：灰度没开 = 这条路此刻不存在 → 给出路，别让用户以为坏了。
          const text = '这条路现在没开放，我这边先不硬撑。'
              '你可以回到标准创作流程继续做，那边不受影响。';
          _emit(AgentTurnFinished(
              stopReason: AgentStopReason.unavailable, steps: step, text: text));
          return mk(text: text, reason: AgentStopReason.unavailable, error: te.message);
        }
        if (te.tooLarge && forcedCompactions < 2) {
          // 413：单回合过大 → 该压缩上下文再来一次，而不是原样重发（重试也白重试）。
          forcedCompactions++;
          step--;
          _emit(AgentContextCompacted(
            tokensBefore: projection.tokensAfter,
            tokensAfter: 0,
            droppedItems: 1,
          ));
          continue;
        }
        final why = te.message.trim();
        _emit(AgentTurnFinished(
            stopReason: AgentStopReason.transport,
            steps: step,
            text: '',
            errorCode: te.code));
        // **服务端自己给过原因，端侧就不许再猜**（2026-11-28，与 offline-honesty 的实测撞出来的）：
        // 以前这里无条件盖一句「我没连上后台」，而内容被拦 / 上游自断 / 成本护栏这些真因
        // 各有一句实话 —— 盖上去就等于把"内容被安全要求拦下"念成"断网"，用户顺着错方向查半天。
        // 只有服务端一个字都没说（纯网络断开）时，才由端侧补那句我们能负责的话。
        final prefix = why.isEmpty
            ? (te.serviceUnavailable
                ? '理解服务这会儿没就绪，你的话我留着了 —— 稍等一下再发一次就行。'
                : '我没连上后台，这次没能答上来。')
            : '';
        return mk(
            text: '$prefix$why',
            reason: AgentStopReason.transport,
            error: why.isEmpty ? null : why,
            code: te.code);
      }
      // 服务端可能新建了会话：带回来，后续步骤与下一回合都复用它
      if (reply.sessionId != null && reply.sessionId!.isNotEmpty) {
        currentSessionId = reply.sessionId;
      }

      budget.addUsage(reply.usage);
      if (reply.hasReasoning) {
        // 只留痕，不进回复（方案附录 A 的陷阱就在这里处理）。
        _emit(AgentReasoningRecorded(step: step, preview: _clip(reply.reasoning, 240)));
      }
      if (reply.hasContent) partialText = reply.content.trim();
      if (reply.truncated) {
        partialText = partialText.isEmpty ? '（这次的内容被截断了）' : partialText;
      }

      // ② 读数落地后硬闸门：这一轮的 token/成本已超 → 立刻断流，不再回填续跑。
      _enforce(budget, partial: partialText);

      if (!reply.wantsTools) {
        var text = reply.content.trim();
        if (text.isEmpty && _streamedChars > 0) {
          // 收尾帧没带全文、也没带工具调用，但这一轮**已经流给用户看过** _streamedChars 个字。
          // 此刻念"这次我没能给出可用的答复"是假的（屏幕上明明有字），把那些字抹掉也是假的。
          // 用户看见过的那些字就是这一轮的答复 —— 以它收口，并如实留一条警告。
          text = _streamed.toString().trim();
          if (text.isNotEmpty) {
            const note = '这一轮的收尾没带回全文，这里用的是已经说出来的那些字';
            runWarnings.add(note); // 审计那份
            runNotices.add(note); // 屏幕那份：这一句是执行器自己写的人话，零内部名，两份同源同句
          }
        }
        if (text.isEmpty) {
          // 诚实收口：宁可说「没能给出答复」，也**绝不**拿 reasoning 冒充回复。
          const fallback = '这次我没能给出可用的答复。'
              '你把要求再说具体一点，我重新来一次。';
          newMessages.add(AgentChatMessage.assistant(fallback));
          _emit(AgentAssistantText(step: step, text: fallback));
          _emit(AgentTurnFinished(
              stopReason: AgentStopReason.empty, steps: step, text: fallback));
          return mk(text: fallback, reason: AgentStopReason.empty);
        }
        newMessages.add(AgentChatMessage.assistant(text));
        _emit(AgentAssistantText(step: step, text: text));
        _emit(AgentTurnFinished(
            stopReason: AgentStopReason.completed, steps: step, text: text));
        return mk(text: text, reason: AgentStopReason.completed);
      }

      // 有工具调用：先落 assistant(带 tool_calls)，再逐段执行并回填。
      newMessages.add(AgentChatMessage.assistant(reply.content,
          toolCalls: reply.toolCalls));
      budget.stepsWithTools++;

      final calls = reply.toolCalls;
      var didRealWork = false; // 本轮是否真的执行过至少一条能力
      var askedUser = false; // 本步是否把澄清题交给了界面（见 askUserToolName）
      var i = 0;
      while (i < calls.length) {
        final end = _safeBatchEnd(calls, i);
        final batch = calls.sublist(i, end);
        // 并行安全的一起跑，不安全的单独跑（方案 §3.1 的 isConcurrencySafe 分批）。
        final produced = await Future.wait(
            batch.map((c) => _runToolCall(
                  call: c,
                  sessionId: sessionId,
                  turnIndex: turn,
                  step: step,
                  budget: budget,
                  breaker: breaker,
                  perToolCalls: perToolCalls,
                  loadedSkills: loadedSkills,
                  unknownToolHits: unknownToolHits,
                  warnings: runWarnings,
                  notices: runNotices,
                )));
        for (final o in produced) {
          if (o.message != null) newMessages.add(o.message!);
          if (o.executed) didRealWork = true;
          if (o.asked) askedUser = true;
        }
        i = end;
      }

      // 问完就地收口：题已经挂到用户眼前，接下来该发生的事是「等他点一下」，不是再问模型。
      // 走的是本文件已有的收口形状（`return mk(...)` + [AgentTurnFinished]），
      // 不另发明第二套停止逻辑 —— 多一套收口就多一处「谁也没想到它还会在这里结束」。
      //
      // 代价（明写）：同一条响应里排在 ask_user 之后的其它工具调用这一轮已经跑了，收不回；
      // 它们的结果仍留在 newMessages 里，下一回合模型看得见，所以不丢信息，只是白跑一步。
      // 题面与工具回填也都留在 newMessages 里：用户答完是**下一条用户消息**，
      // 模型需要看得到自己刚才问了什么，否则会对着一句「我选：…」猜题。
      if (askedUser) {
        final text = partialText.trim();
        _emit(AgentTurnFinished(
            stopReason: AgentStopReason.awaitingUser, steps: step, text: text));
        return mk(text: text, reason: AgentStopReason.awaitingUser);
      }

      // 熔断处置：本轮所有调用都撞在已停用的能力上 → 先给模型一次「用已有信息作答」的机会；
      // 连续两轮还是只会调已停用的能力，才如实收口（不硬撑到烧完预算）。
      final visibleNames = _registry.visible(modelKey: modelKey).map((t) => t.name).toSet();
      final allTripped =
          visibleNames.isNotEmpty && visibleNames.every(breaker.isTripped);
      // 只有「整轮一次真活都没干」（全被熔断挡回）才计数；
      // 首次触发熔断那一轮是干了活的，不算 —— 否则会把该给的收口机会吃掉。
      if (allTripped && !didRealWork) {
        trippedOnlyRounds++;
      } else if (!allTripped || didRealWork) {
        trippedOnlyRounds = 0;
      }
      if (allTripped && trippedOnlyRounds >= 2) {
        const text = '我把能用的几条路子都试过了，都没走通，就不继续试了。'
            '你换一个说法，或者稍后再让我试一次。';
        newMessages.add(AgentChatMessage.assistant(text));
        _emit(AgentAssistantText(step: step, text: text));
        _emit(AgentTurnFinished(
            stopReason: AgentStopReason.toolsExhausted, steps: step, text: text));
        return mk(text: text, reason: AgentStopReason.toolsExhausted);
      }
    }
  }

  /// 与 [run] 同义，但预算超限**不抛**，折成 [AgentRunResult]（stopReason=budget）。
  /// UI 的常规路径用它：断流了也要把已经拿到的东西显示出来。
  Future<AgentRunResult> runGuarded({
    String? sessionId,
    required String userText,
    List<AgentChatMessage> history = const [],
    String? systemPrompt,
    int? turnIndex,
    String? memoryText,
  }) async {
    try {
      return await run(
        sessionId: sessionId,
        userText: userText,
        history: history,
        systemPrompt: systemPrompt,
        turnIndex: turnIndex,
        memoryTextOverride: memoryText,
      );
    } on AgentBudgetExceededException catch (e) {
      final text = e.partialText.trim().isEmpty ? e.message : '${e.partialText}\n\n${e.message}';
      _emit(AgentTurnFinished(
          stopReason: AgentStopReason.budget, steps: e.steps, text: text));
      return AgentRunResult(
        text: text,
        stopReason: AgentStopReason.budget,
        usage: e.usage,
        steps: e.steps,
        newMessages: const [],
        deprecatedTools: _guardrails.unknownToolNames.toList(),
        budget: e,
        sessionId: sessionId,
      );
    }
  }

  // ------------------------------------------------------------- 工具执行

  Future<_CallOutcome> _runToolCall({
    required AgentToolCallDto call,
    required String? sessionId,
    required int turnIndex,
    required int step,
    required _TurnBudget budget,
    required _ToolCircuitBreaker breaker,
    required Map<String, int> perToolCalls,
    required List<String> loadedSkills,
    required Map<String, int> unknownToolHits,
    required List<String> warnings,
    required List<String> notices,
  }) async {
    final name = call.name.trim();
    AgentTool? tool;
    if (name.isEmpty) {
      return _CallOutcome(
          _backfill(call, name, '这次调用没写要用的能力名，我按未执行处理。'));
    }
    tool = _registry.lookup(name, modelKey: modelKey);

    // 护栏③：模型喊了不存在/被限制掉的能力 → 弃用并留痕，绝不执行、绝不猜。
    if (tool == null) {
      final firstTime = _guardrails.noteUnknownToolName(name);
      _registry.retire(name);
      _emit(AgentToolDeprecated(
        toolName: name,
        firstTime: firstTime,
        userLabel: firstTime ? '有个我用不上的路子，我跳过了' : '我跳过了一个用不上的路子',
      ));
      final trippedUnknown = breaker.recordFailure(name);
      // ── 留痕：把模型点了**什么名字**念进日志（2026-12-02，lead 拍板）──────────────────────
      // 真机那轮（`tmp/evidence/k40-0d96851/`）屏上反复出现「这条路现在走不通 / 有个我用不上的
      // 路子，我跳过了」，而 `[MB-STREAM]` 里只有 `tools=0`/`tools=1` 这种计数 —— 名字今天只活在
      // 护栏集合（`AgentRunResult.deprecatedTools`）里，捞日志的人看不见模型到底点了什么。
      //
      // 三条边界（判词 `test/agent_unknown_tool_trace_test.dart` 逐条钉住）：
      //  · **只进这一条通道**：`agentStreamTrace` 的去向是 `print('[MB-STREAM] …')` + debug 包里
      //    那份 `code_cache/mb_stream.log`（`agent_bootstrap.dart:_installStreamTraceSink`；取值是
      //    `run-as <包名> cat code_cache/mb_stream.log`，照 `cache/` 取会拿到假阴性）。屏上那句
      //    人话由防腐层写死（`agent_bootstrap.dart` 的 `AgentToolDeprecated` 那一档 →
      //    `这条路现在走不通`），本文件一个字都没往它身上加；也不许在这儿写正则删模型的话。
      //  · **可归因**：带得上 回合号 / 步号 / 第几次点名 / 模型自己那条调用的 id —— 同一次 run 里
      //    几条同名日志归得到一处，也回填得回 `newMessages` 里那条 tool 回填。
      //  · **不刷屏**：去重按**回合**（`unknownToolHits`），一个名字一个回合最多两行 ——
      //    首次一行，真撞出连续失败熔断那一档再一行。护栏那份是引擎级集合，同一个名字第二次
      //    撞见时它已经"报过了"，日志要的却是"这一次 run 里它又点了"，所以判据在这儿，不在那儿。
      final hits = (unknownToolHits[name] ?? 0) + 1;
      unknownToolHits[name] = hits;
      if (hits == 1 || trippedUnknown) {
        agentStreamTrace('未知工具：$name，已跳过（回合 $turnIndex 第 $step 步，'
            '本回合第 $hits 次点名，调用 ${call.id}'
            '${trippedUnknown ? '，连续失败 ${breaker.failuresOf(name)} 次已停用' : ''}）');
      }
      budget.toolCalls++;
      return _CallOutcome(_backfill(
        call,
        name,
        _guardrails.unknownToolHint(
            name, _registry.visible(modelKey: modelKey).map((t) => t.name).toSet()),
      ));
    }

    // 闸门③：同工具连续失败到达阈值 → 不再调用它（回填「已停用」）。
    if (breaker.isTripped(tool.name)) {
      _emit(AgentToolSkipped(
        toolName: tool.name,
        reason: '本回合连续失败已达 ${breaker.failuresOf(tool.name)} 次',
        userLabel: '有条路子刚才没走通，这轮我不再试它了',
      ));
      return _CallOutcome(_backfill(
          call,
          tool.name,
          '该能力本轮已停用（连续失败 ${breaker.failuresOf(tool.name)} 次）。'
          '请基于已有信息作答，或换一条路子。'));
    }

    // 闸门④：调用次数上限（总量 + 单工具）。
    if (budget.toolCalls + 1 > _config.maxToolCallsPerTurn) {
      throw _budgetStop(AgentBudgetKind.toolCalls, _config.maxToolCallsPerTurn,
          budget.toolCalls, budget, '');
    }
    final used = perToolCalls[tool.name] ?? 0;
    if (used >= _config.maxToolCallsPerToolPerTurn) {
      _emit(AgentToolSkipped(
        toolName: tool.name,
        reason: '本轮已查 $used 次',
        userLabel: '这件事我查得够多了，先按已有信息说',
      ));
      return _CallOutcome(_backfill(call, tool.name,
          '这个能力本轮已经用了 $used 次，请基于已有信息作答，别再重复查同一件事。'));
    }

    // 护栏②：入参 JSON 校验。不合格 → 回填**可执行**的改正提示，
    // 由下一步模型重发（真重试），同时按一次失败计入熔断，防止无限畸形参数。
    final decoded = AgentGuardrails.decodeArguments(call);
    var violations = <String>[];
    if (decoded.ok) {
      violations = validateToolArguments(decoded.args!, tool.parameters);
    }
    budget.toolCalls++;
    if (!decoded.ok || violations.isNotEmpty) {
      final tripped = breaker.recordFailure(tool.name);
      final hint = AgentGuardrails.argumentRetryHint(
          tool, call.argumentsJson, violations.isEmpty ? const [] : violations);
      _emit(AgentToolFinished(
        toolName: tool.name,
        callId: call.id,
        ok: false,
        preview: _clip(hint, 120),
        userLabel: '我刚才要到的信息不太对，我重新要一次',
      ));
      if (tripped) {
        _emit(AgentToolCircuitBroken(
          toolName: tool.name,
          consecutiveFailures: breaker.failuresOf(tool.name),
          userLabel: '有条路子连着没走通，这轮我先不用它了',
        ));
      }
      return _CallOutcome(_backfill(call, tool.name, hint));
    }

    final ctx = AgentToolCallContext(
      sessionId: sessionId,
      turnIndex: turnIndex,
      callId: call.id,
      step: step,
      args: decoded.args ?? const {},
    );
    perToolCalls[tool.name] = used + 1;
    _emit(AgentToolStarted(toolName: tool.name, callId: call.id, userLabel: tool.activityLabel));

    final scopeKey = AgentToolCallContext.scopeKeyOf(sessionId);
    final skillsBefore = skillLedger?.loadedIn(scopeKey).length ?? 0;
    AgentToolResult result;
    try {
      result = await tool
          .execute(ctx)
          .timeout(tool.timeout ?? _config.toolTimeout);
    } on TimeoutException {
      result = AgentToolResult.error('这条路子超时没回话（${(tool.timeout ?? _config.toolTimeout).inSeconds} 秒）');
    } catch (e) {
      result = AgentToolResult.error('这条路子没走通：$e');
    }

    final bool tripped;
    if (result.isError) {
      tripped = breaker.recordFailure(tool.name);
    } else {
      breaker.recordSuccess(tool.name);
      tripped = false;
    }

    _emit(AgentToolFinished(
      toolName: tool.name,
      callId: call.id,
      ok: !result.isError,
      preview: _clip(result.content, 120),
      userLabel: result.isError ? '${tool.activityLabel}，没走通' : '${tool.activityLabel}，有结果了',
    ));
    if (tripped) {
      _emit(AgentToolCircuitBroken(
        toolName: tool.name,
        consecutiveFailures: breaker.failuresOf(tool.name),
        userLabel: '有条路子连着没走通，这轮我先不用它了',
      ));
    }

    // 工具自报的降级（少做了某件事）→ **两条数据**：
    //  · `warnings`（审计那份）带上前缀 `${工具名}：`，内部名与被操作的 id 都留着 —— 查事故靠它；
    //  · `notices`（屏幕那份）用工具自己写的人话（`AgentToolResult.degradationNotice`），
    //    零内部名、零 raw id。工具没写屏幕那份时**不许**把审计那份搬上屏，
    //    退成一句由 `activityLabel`（§11.5 里那张"上屏用的人话"）带的实话。
    final note = result.degradation?.trim() ?? '';
    if (note.isNotEmpty) {
      warnings.add('${tool.name}：$note');
      final screen = result.degradationNotice?.trim() ?? '';
      notices.add(screen.isNotEmpty
          ? screen
          : '${tool.activityLabel}，有一步少做了点什么，这一趟先按现有信息继续。');
    }

    // 技能装载留痕：这一趟的**两份事实**都只认工具自己交出来的那一份（见下面那段注释）。
    if (!result.isError && tool.name == loadSkillToolName) {
      final ledger = skillLedger;
      if (ledger != null) {
        final now = ledger.loadedIn(scopeKey);
        final skillName = decoded.args?['name']?.toString() ?? '';
        if (skillName.isNotEmpty && !loadedSkills.contains(skillName)) {
          loadedSkills.add(skillName);
        }
        // ── 卡面 / 屏上「（第 N 份）」/ 右侧状态字：三处必须同源 ────────────────────────────
        // 工具在 `ToolResult.data` 里写了两件它**自己知道**的事实：`deduped`（这一趟是不是只回了
        // 一行摘要、一个字节都没新取 —— `tools/load_skill_tool.dart:124` 去重那一支）与
        // `remote`（这一趟到底为这份手册出过网没有 —— `:151` 成功那一支，值来自
        // `SkillProvider.skillTextOutcome` 三个分支里唯一真打了 GET 的那一支）。
        //
        // 右侧那几个字从 2026-12-02 起就只认 `remote`（`engine/agent_offline_copy.dart` 的
        // `agentManualStepTruth`，判词在 `test/agent_manual_card_status_truth_test.dart`）；
        // 卡面与份数却还在按台账**长度**猜（`now.length == skillsBefore`）。两份事实一个信工具、
        // 一个信猜测，同一趟就自己打自己：真机 K40 量到过一张「翻出一份服务端给的做法
        // **（第 2 份）**」+ 右侧灰点**无状态字**的卡 —— 卡面与份数说"这一趟真取到了一份新手册"，
        // 状态字说"这一趟一个字没出网"，而它俩说的正是同一趟。判词
        // `test/agent_manual_facts_single_source_test.dart`。
        final facts = result.data;
        final toolDeduped = facts?['deduped'] is bool ? facts!['deduped'] as bool : null;
        final toolRemote = facts?['remote'] is bool ? facts!['remote'] as bool : null;
        // 长度那份**降级成兜底**：只有工具没交事实时（不是这个装配、工具是别的版本、或压根没填
        // `data`）才回头猜一次。猜可以，但**不许无声** —— 无声的猜测与真凭据在日志里长得一样，
        // 排障的人只会看到一张"已翻过"的卡，没人知道那是推断出来的。所以兜底必须在这儿念出来
        // （只进 `[MB-STREAM]`，永不上屏：屏上那条通道由防腐层写死，§11.5）。
        final deduped = toolDeduped ?? now.length == skillsBefore;
        final remoteFetched = toolRemote ?? false;
        if (toolDeduped == null || toolRemote == null) {
          agentStreamTrace('手册留痕兜底：$skillName 这一趟工具没交 deduped/remote'
              '（deduped=${toolDeduped != null} remote=${toolRemote != null}），'
              '按台账长度 $skillsBefore→${now.length} 推断 deduped=$deduped');
        }
        _emit(AgentSkillLoaded(
            skillName: skillName.isEmpty ? tool.name : skillName,
            deduped: deduped,
            remote: remoteFetched));
      }
    }

    final content =
        result.isError ? '未成功：${result.content}' : result.content;
    return _CallOutcome(
      _backfill(call, tool.name, _guardrails.pruneToolResult(content)),
      executed: true,
      // 只有**真的把题挂出去了**才算问完：参数写歪时 result.isError=true，
      // 那种情况要继续让模型照着提示改一遍，而不是把这一轮就地结束（用户会看到一个空屏）。
      asked: !result.isError && tool.name == askUserToolName,
    );
  }

  AgentChatMessage _backfill(AgentToolCallDto call, String toolName, String content) =>
      AgentChatMessage.tool(toolCallId: call.id, toolName: toolName, content: content);

  /// 连续「并行安全」的调用合成一批；不安全的一条一批。
  int _safeBatchEnd(List<AgentToolCallDto> calls, int start) {
    final first = _registry.lookup(calls[start].name, modelKey: modelKey);
    final firstSafe = first?.concurrencySafeFor(const {}) ?? true;
    if (!firstSafe) return start + 1;
    var end = start + 1;
    while (end < calls.length) {
      final t = _registry.lookup(calls[end].name, modelKey: modelKey);
      if (t == null || !t.concurrencySafeFor(const {})) break;
      end++;
      if (end - start >= _config.maxParallelTools) break;
    }
    return end;
  }

  // ---------------------------------------------------------------- 闸门

  void _enforce(_TurnBudget budget, {String partial = ''}) {
    final v = budget.check();
    if (v == null) return;
    _emit(AgentBudgetBlocked(detail: v.describe(), userLabel: '这一轮我先停在这里，不再往下查了'));
    throw AgentBudgetExceededException(
      kind: v.kind,
      limit: v.limit,
      used: v.used,
      steps: budget.steps,
      usage: budget.usage,
      partialText: partial,
    );
  }

  AgentBudgetExceededException _budgetStop(
    AgentBudgetKind kind,
    num limit,
    num used,
    _TurnBudget budget,
    String partial,
  ) {
    _emit(AgentBudgetBlocked(detail: '$kind', userLabel: '这一轮我先停在这里，不再往下查了'));
    return AgentBudgetExceededException(
      kind: kind,
      limit: limit,
      used: used,
      steps: budget.steps,
      usage: budget.usage,
      partialText: partial,
    );
  }

  static int _historyTurn(List<AgentChatMessage> history) =>
      history.where((m) => m.role == AgentRole.user).length;

  static String _clip(String s, int n) {
    final t = s.replaceAll('\n', ' ').trim();
    return t.length <= n ? t : '${t.substring(0, n)}…';
  }
}

/// 回合内预算读数（闸门，不是仪表）。
class _TurnBudget {
  _TurnBudget(this._cfg);

  final AgentEngineConfig _cfg;
  int steps = 0;
  int stepsWithTools = 0;
  int toolCalls = 0;
  AgentUsage usage = AgentUsage.zero;
  double cost = 0;

  void addUsage(AgentUsage u) {
    usage = usage + u;
    steps++;
    cost += _cfg.costModel.costOf(u);
  }

  _BudgetViolation? check() {
    if (usage.totalTokens > _cfg.maxTokensPerTurn) {
      return _BudgetViolation(AgentBudgetKind.tokens, _cfg.maxTokensPerTurn,
          usage.totalTokens);
    }
    if (cost > _cfg.maxCostPerTurn) {
      return _BudgetViolation(
          AgentBudgetKind.cost, _cfg.maxCostPerTurn, num.parse(cost.toStringAsFixed(2)));
    }
    if (toolCalls > _cfg.maxToolCallsPerTurn) {
      return _BudgetViolation(
          AgentBudgetKind.toolCalls, _cfg.maxToolCallsPerTurn, toolCalls);
    }
    return null;
  }
}

class _BudgetViolation {
  const _BudgetViolation(this.kind, this.limit, this.used);

  final AgentBudgetKind kind;
  final num limit;
  final num used;

  String describe() => switch (kind) {
        AgentBudgetKind.steps => 'steps $used/$limit',
        AgentBudgetKind.tokens => 'tokens $used/$limit',
        AgentBudgetKind.cost => 'cost $used/$limit',
        AgentBudgetKind.toolCalls => 'tool_calls $used/$limit',
      };
}

/// 工具级连续失败熔断（方案 §3.6 第 2 行）。
/// 一次工具调用的产出：回填给模型的消息 + **是否真的执行过执行体**。
///
/// 「整轮一次真活都没干」与「干了活但结果不理想」在熔断收口上是两件事：
/// 前者才该尽快如实收口，后者还该给模型一次用已有信息作答的机会。
class _CallOutcome {
  const _CallOutcome(this.message, {this.executed = false, this.asked = false});

  final AgentChatMessage? message;
  final bool executed;

  /// 这条调用是否把澄清题成功交给了界面（`agent.ask_user` 且没报错）。
  /// 主循环据此「问完就地收口」，形状与 [executed] 一样是**一步一个事实**，
  /// 不是在循环里另立一套状态机。
  final bool asked;
}

class _ToolCircuitBreaker {
  _ToolCircuitBreaker(this.limit);

  final int limit;
  final Map<String, int> _failures = {};
  final Set<String> _tripped = {};

  bool isTripped(String name) => _tripped.contains(name);
  int failuresOf(String name) => _failures[name] ?? 0;
  List<String> get tripped => _tripped.toList();

  bool recordSuccess(String name) {
    _failures[name] = 0;
    return _tripped.contains(name);
  }

  /// 记一次失败；返回 `true` = **本次**触发熔断（用于只播报一次）。
  bool recordFailure(String name) {
    final n = (_failures[name] ?? 0) + 1;
    _failures[name] = n;
    if (n >= limit && !_tripped.contains(name)) {
      _tripped.add(name);
      return true;
    }
    return false;
  }
}
