import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/state.dart';
import '../../../core/connectivity.dart';
import '../../create/style_options.dart';
import '../agent_web_search.dart';
import '../engine/agent_offline_copy.dart';
import '../skills/agent_skill.dart' show AgentSkillSource;
// 步骤文案的单一真源住在**工具自己那一侧**（`tools/*.dart` 的 `k*ActivityLabel` 常量）。
// 这边只是兜底表引用它们 —— 真跑一次工具时上屏的是 `tool.activityLabel`
// （`engine/agent_runner.dart:653` → `agent_bootstrap.dart:601` → 本文件「label 非空优先」），
// 表里这句只对"没有引擎 label 的步骤"兜底。两处各写一句 = 表里那句是死字 = 会说谎的展示位。
// 判词：`test/agent_activity_label_single_source_test.dart`（`knowledge.web_search` 那条见
// `test/agent_web_search_label_test.dart`，2026-12-01 同一口径收的口）。
import '../tools/load_skill_tool.dart';
import '../tools/memory_tools.dart';
import '../tools/query_tools.dart';

// ═══════════════════════════════════════════════════════════════════════════
// 第 0 段 · 引擎对接面（集成时**只改这一段**）
// ═══════════════════════════════════════════════════════════════════════════
//
// 引擎由 `features/agent/engine/`（另一位同事并行实现，方案 §3）提供，契约签名
// 由 lead 定死：AgentTurnDraft / AgentToolCall / sealed AgentEvent（子类
// TurnStarted·AssistantTextDelta·ToolCallRequested·ToolResultReceived·
// TurnFinished·NeedsUserAnswer·BudgetExceeded）/ AgentSession。
//
// 下面这段是 **UI 侧的契约占位声明**，让界面能先落地、先跑测试。集成时做一件事：
//   删掉第 0 段全部声明，改成 `import '../engine/agent_engine.dart';`
// 若引擎的类名/字段与这里有出入，同样只改本文件——`ui/` 下其余文件一律只认
// [AgentUiState] 与 [AgentUiController]，不 import 任何引擎类型。
//
// ⚠️ 2026-11-27 20:12 核实：`engine/agent_events.dart` 已落地，但它的事件 taxonomy
// 与本契约**不同名**（`AgentTurnStarted / AgentStepStarted / AgentReasoningRecorded /
// AgentAssistantText / AgentToolStarted / AgentToolFinished / AgentToolSkipped /
// AgentToolCircuitBroken / AgentToolDeprecated / AgentContextCompacted /
// AgentConvergenceInjected / AgentBudgetBlocked / AgentSkillLoaded / AgentTurnFinished`，
// 每条自带 `kind` + **人话 `userLabel`**），且 `engine/` 里**没有** `AgentSession`。
// 引擎还在改，所以 UI 不在这里 import 它，
// 否则引擎同事改一个类名就把界面测试带崩。集成时在本文件写一层薄适配（约 20 行）：
//
//   AgentTurnStarted        → TurnStarted(turnId: e.turnIndex)
//   AgentAssistantText      → AssistantTextDelta(e.text)           // 正文才可上屏
//   AgentReasoningRecorded  → 只更新 draft.reasoning，**永不上屏**
//   AgentToolStarted        → ToolCallRequested(AgentToolCall(id: e.callId, name: e.toolName))
//                             （步骤文案用 e.userLabel，**不要用 e.toolName**）
//   AgentToolFinished       → ToolResultReceived(toolCallId: e.callId, ok: e.ok, summary: e.userLabel)
//   AgentToolSkipped        → ToolResultReceived(..., skipped: true)
//   AgentBudgetBlocked      → BudgetExceeded(reason: e.userLabel, wayOut: …)
//   AgentTurnFinished       → TurnFinished(ok: e.stopReason == completed || awaitingUser,
//                             reply: e.text, usedTool: e.steps > 0, mode: …)
//   澄清题（三题）：模型调 `tools/ask_tools.dart` 的 `agent.ask_user` 出题，由**会话层**
//   （`agent_bootstrap.dart`）调正式入口 [AgentUiController.applyQuestions] 发
//   `NeedsUserAnswer(questions)`；用户点选后同样由会话层攒成**一条用户消息**送回 `send`。
//   P3 的意图卡答题通道（`answerIntentInternal`）仍然并存，走 [AgentSession.answer] 的
//   非提问卡分支。
//
// 纪律：引擎事件里的 `reasoning` 只用于"助手在想"占位，**永不作为回复上屏**
// （方案 §1.2 / V35-㉟：reasoning 永不当回复）。

/// 一次工具调用（引擎原样透传；界面上只出现 [agentHumanToolLabel] 换算后的人话）。
class AgentToolCall {
  const AgentToolCall({
    required this.id,
    required this.name,
    this.arguments = const <String, dynamic>{},
    this.label,
  });

  final String id;
  final String name;
  final Map<String, dynamic> arguments;

  /// 引擎带来的**人话**步骤名（工具的 `activityLabel`）。
  /// 有它就用它：那条文案与工具本体写在同一处，改工具的人只会改那一处；
  /// 界面上这张对照表只剩兜底作用（真机上「我把这次要做的事列成清单了」就是在这儿
  /// 被换成一句含糊的「助手正在办一件事」，用户看不出这颗卡到底办了什么）。
  final String? label;
}

/// 本回合的草稿（流式累积）。`reasoning` 不上屏，只用来判断"助手还在想"。
class AgentTurnDraft {
  const AgentTurnDraft({
    this.content,
    this.reasoning,
    this.toolCalls = const <AgentToolCall>[],
  });

  final String? content;
  final String? reasoning;
  final List<AgentToolCall> toolCalls;

  bool get thinking => (content == null || content!.isEmpty) && toolCalls.isEmpty;

  AgentTurnDraft withDelta(String delta) => AgentTurnDraft(
        content: '${content ?? ''}$delta',
        reasoning: reasoning,
        toolCalls: toolCalls,
      );

  AgentTurnDraft withTool(AgentToolCall call) => AgentTurnDraft(
        content: content,
        reasoning: reasoning,
        toolCalls: <AgentToolCall>[...toolCalls, call],
      );
}

/// 引擎事件流（子类与 lead 定的清单一致，勿增删）。
sealed class AgentEvent {
  const AgentEvent();
}

class TurnStarted extends AgentEvent {
  const TurnStarted({this.turnId = 0});
  final int turnId;
}

class AssistantTextDelta extends AgentEvent {
  const AssistantTextDelta(this.text);
  final String text;
}

/// 正文**定稿**：用这一份**覆盖**草稿，而不是往尾巴上追加。
///
/// 为什么非要多这一个事件（清单上原本只有 `AssistantTextDelta` 一条，追加语义）：
/// 引擎现在两条腿一起发 —— 过程中一串 [AssistantTextDelta]（追加）+ 收尾一条全文（定稿）。
/// 收尾那条若还走追加语义，屏幕上就会把整段话**打印两遍**；若干脆不发，尾巴上少了哪一帧
/// 也没人补得回来。定稿必须能既"补齐"又"不重复"，那就只能是覆盖语义。
/// 没有增量过程时（整段通路 / 兜底那句），草稿本来是空的，覆盖与追加等价 —— 老行为不变。
class AssistantTextFinal extends AgentEvent {
  const AssistantTextFinal(this.text);
  final String text;
}

/// 「现在正在干什么」的一行进行中提示（2026-11-28）。
///
/// 来源只有引擎自己写的人话 `userLabel`（`step/start`、`tool/call`…），界面不发明句子。
/// 它解决的是"从按下发送到一个字都没出来"那几秒：那时屏幕上原本只有三个静止的点，
/// 用户无法区分"在想"、"在排队"和"死了"。
class AssistantActivity extends AgentEvent {
  const AssistantActivity(this.label);
  final String label;
}

class ToolCallRequested extends AgentEvent {
  const ToolCallRequested(this.call);
  final AgentToolCall call;
}

class ToolResultReceived extends AgentEvent {
  const ToolResultReceived({
    required this.toolCallId,
    this.ok = true,
    this.summary,
    this.skipped = false,
    this.label,
    this.toolName,
    this.serverBacked = true,
  });

  final String toolCallId;
  final bool ok;

  /// 服务端给的**人话**摘要（已过 lex.sanitize）；为空则界面上不追加内容。
  final String? summary;

  /// 该步没做（例如越界被拒），界面上标"跳过"而不是失败堆栈。
  final bool skipped;

  /// 这一步的人话名字。**必须有**：入参不合格、被跳过、模型喊了一个不存在的capability
  /// 这几类结果**不会**先来一条 [ToolCallRequested]，界面若只认"已存在的步骤"就会整条丢掉 ——
  /// 真机上"模型明明试过了，屏幕上连一张卡都没出现过"就是这么来的。
  final String? label;

  /// 引擎内部的工具名。**只用于判 `localOnly` 与挑文案，绝不上屏**（§11.5）。
  /// 没有开头那条 [ToolCallRequested] 的步骤（被跳过 / 入参不合格）全靠它才知道是哪一步。
  final String? toolName;

  /// 这一步有没有**服务器背书**（真打过一次服务器）。
  ///
  /// 缺省 `true` 但调用方必须自证：`load_skill` 读 APK 内置手册一个字节都不出网，
  /// 它 `ok=true` 也**不配**亮成功态（真机上那张「我翻出常用的做法 · 办好了」就是这么点绿的）。
  /// 判据一律走 `engine/agent_offline_copy.dart` 的 `agentToolIsServerBacked()`。
  final bool serverBacked;
}

/// 引擎把某一步**查清楚之后**补上来的准确名字（2026-11-28 离线整改）。
///
/// 为什么非要这么一条：`load_skill` 的 `activityLabel` 是写死在工具上的那一句
/// 「我翻出这套做法」，它到屏幕上的时候我们还不知道模型翻的是**哪一份**手册 ——
/// 于是同屏三张卡念的是同一句含糊话（老板判词「不知所谓」）。引擎随后会发一条
/// `AgentSkillLoaded` 带真名，防腐层把它转成这一条，界面就把那张卡改成点名的一份。
/// 名字念不出来就别占一张卡：这是这轮的红线。
class StepManualLoaded extends AgentEvent {
  const StepManualLoaded({
    required this.toolCallId,
    required this.skillName,
    this.source,
    this.deduped = false,
    this.remote = false,
  });

  final String toolCallId;

  /// 引擎台账里的那份手册名（内置集共三份：`interview-opening` / `genre-recipe` /
  /// `voice-casting`；服务端下发的用别的名字）。界面按它出**人话**名，不外泄内部名。
  final String skillName;

  /// 这份手册**来自哪一层**（`agent_bootstrap.dart:630` 从真技能层 `SkillProvider.byName`
  /// 现查出来带下来）。卡上要说清"是哪一份"，而内部名一个字符都不许上屏（§11.5），
  /// 于是"来路"是这一跳唯一还能诚实说出口的信息 —— 给 `null` 就是装配没告诉我们，
  /// 那时连来路也不许猜（判词见 `test/agent_manual_card_server_skill_test.dart`）。
  ///
  /// ⚠️ 它只回答"这份手册是哪一层的"，**不**回答"这一趟出过网没有" —— 后者是下面那个字段。
  /// 状态字认的是后者；卡片文案认的是前者。两个展示位各认各的凭据，谁也不许替对方判
  /// （"名字在内置表里就算本机"就是替对方判了，判词当场红）。
  final AgentSkillSource? source;

  /// 同会话已装载过（去重命中）：这一趟没取新东西，文案不许说"又取到一份"。
  final bool deduped;

  /// 这一趟**真的**为这份手册打过 `GET /v1/agent/skills/:name` 并取回了正文
  /// （`engine/agent_runner.dart` 从 `ToolResult.data['remote']` 带的原样事实，
  /// 源头是 `SkillProvider.skillTextOutcome` 那三个分支里唯一出网的那一支）。
  ///
  /// 它是这张卡右侧状态字的唯一凭据（判据在 `engine/agent_offline_copy.dart:agentManualStepTruth`）：
  /// 真出过网 ⇒ 「服务器已回话」；没出网 + 内置层 ⇒ 「本机自带，没问过服务器」；
  /// 没出网 + 下发/用户层（缓存命中）⇒ 不给状态字。缺省 `false` = 没自证就按没出网算。
  final bool remote;
}


class TurnFinished extends AgentEvent {
  const TurnFinished({
    this.ok = true,
    this.reply,
    this.usedTool = false,
    this.gated = false,
    this.mode,
    this.notice,
    this.transportFailed = false,
    this.transportCode,
  });

  final bool ok;

  /// 本回合终稿（与流式增量二选一：给了就以它为准）。
  final String? reply;

  /// 本回合是否真的动过工具（板块小助手据此判断"它答不上来"）。
  final bool usedTool;

  /// 命中付费/能力闸门被挡（方案 §2.3 的上交触发条件之一）。
  final bool gated;

  /// 'llm+rule' / 'rule'（界面只翻成「AI 对话」/「基础模式」，不外泄实现名）。
  final String? mode;

  final String? notice;

  /// 这一轮是**连不上后台**收的口（防腐层按 `AgentStopReason.transport` 填）。
  ///
  /// 为什么界面上要单独有这一位：护栏（409）、内容被拦（502）、灰度没开（403/404）
  /// 都不是断网，把它们一律渲染成"离线那一屏"就是把用户往拔网线的方向推。
  final bool transportFailed;

  /// 传输收口时 `AgentTransportException.code`（其余为 null）。
  ///
  /// 有 `transportFailed` 才谈得上它：[kAgentSelfInflictedCodes] 里的码是
  /// **连上了、200 也拿到了、我们没接住** —— 那一档不点亮离线卡（屏上念「连不上服务器」
  /// 就是谎报），只给实话 + 一颗用户主动点的「重试」。判据落在名单上，不拿码字符串现编 if。
  final String? transportCode;
}

class NeedsUserAnswer extends AgentEvent {
  const NeedsUserAnswer(this.questions, {this.lead});

  /// 服务端形状的澄清题：
  /// `{q_idx, q, options:[{idx,label,set:{…}}], recommended_idx}`（契约 v5.5.9）。
  final List<dynamic> questions;

  /// 助手在题目上方想说的一句话。
  final String? lead;
}

class BudgetExceeded extends AgentEvent {
  const BudgetExceeded({this.reason, this.wayOut});

  final String? reason;

  /// 必须给出路（§11.5：空态与失败态必须给下一步，不许只报错）。
  final String? wayOut;
}

/// 服务端已把这条建议落成一张**确认票**挂在界面上（简报卡里会长出「就按这张票办」）。
///
/// 真机上断掉的就是这一条：`music.propose_generate` 回了一句"等服务端出确认票"，
/// 而这张票从来没有人去要 —— 于是界面既没有票、也没有任务，用户点完了所有能点的。
class TicketIssued extends AgentEvent {
  const TicketIssued(this.ticket, {this.startedWork = false});

  final AgentTicketInfo ticket;

  /// 用户在主 CTA 上已经拍过板、服务端已验票开工（此时不再要他点第二遍）。
  final bool startedWork;
}

/// 一张票被消费掉了（服务端验过票、也真的动过手）。
///
/// [jobId] 非空 = **服务端建出了任务**，这是界面上那句「已经开始做了」的唯一凭据：
/// 它不许由模型的措言、也不许由"用户点过钮了"这一步推导出来 —— 真机上坏就坏在
/// 拿"用户点过了"当"活开始了"。[jobId] 为空表示这张票只是改了一张单子。
class TicketSettled extends AgentEvent {
  const TicketSettled({
    required this.ticketId,
    this.jobId,
    this.intentId,
    this.count,
    this.sec,
    this.reply,
  });

  final String ticketId;
  final String? jobId;
  final String? intentId;
  final int? count;
  final int? sec;

  /// 服务端替助手说的那句人话（已过禁词表）；为空则用界面自己那句。
  final String? reply;
}

// ── 任务终态（2026-11-29 小米13 `98fc9410` 真机：job 失败了两分钟，屏上还挂着「正在办」）──

/// 一行 `jobs` 表能拿到的**最小读数**（宿主从 `GET /v1/jobs/:id` 取回来）。
///
/// 刻意只带这四样：进度、百分比、预计时长**一律不许进这条路** —— 屏幕上一条没有依据的
/// "还差 40%" 与今天砍掉的"呼吸转圈里的假预计时长"是同一类东西。
class AgentJobSnapshot {
  const AgentJobSnapshot({
    required this.status,
    this.errorCode,
    this.errorMessage,
  });

  /// `queued` / `leased` / `running` / `done` / `failed` / `canceled`（服务端 jobs 表原文）。
  final String status;

  /// 服务端 `error_code` 原文（真机那条是 `MOCK_FAIL`）。上屏时一个字都不改。
  final String? errorCode;
  final String? errorMessage;

  bool get terminal =>
      status == 'done' || status == 'failed' || status == 'canceled';
  bool get succeeded => status == 'done';

  /// 取消也算没办成：它没有产出任何东西，把它说成"办好了"才是撒谎。
  bool get failed => status == 'failed' || status == 'canceled';

  /// 从响应体取读数。`GET /v1/jobs/:id` 的响应体**就是那一行 job 本身**
  /// （`{id,type,status,progress,note,error:{code,message}}`，契约 §「任务」），
  /// 没有 `job` 这一层包裹 —— 装配处以前按 `r['job']` 解，于是那条通道**永远拿到 null**。
  /// 这里两种形状都吃得下，是为了不把这一条再写错第二次。
  factory AgentJobSnapshot.fromBody(Map<String, dynamic> body) {
    var err = body['error'];
    if (err is Map && err.isNotEmpty) {
      return AgentJobSnapshot(
        status: '${body['status'] ?? ''}'.trim(),
        errorCode: err['code']?.toString(),
        errorMessage: err['message']?.toString(),
      );
    }
    return AgentJobSnapshot(
      status: '${body['status'] ?? ''}'.trim(),
      errorCode: body['error_code']?.toString(),
      errorMessage: body['error_message']?.toString(),
    );
  }
}

/// 「给我这一行任务的读数」—— 由宿主接到 `GET /v1/jobs/:id` 上（见 `agent_bootstrap.dart`）。
typedef AgentJobWatch = Future<AgentJobSnapshot?> Function(String jobId);

/// 会话带得出任务读数时，界面就把派出去的那一批盯到**真终态**。
///
/// 为什么必须由端上来拉（而不是"等服务器推"）：服务端**确实**推 ——
/// `core/engine.js` 的 `requeueOrFail` 在定失败时调 `bus.jobError(...)`，把
/// `{type:'job.done', job_id, error}` 发给挂在 `/ws` 上的连接；但 `lib/features/agent/**`
/// 里**没有任何一处 import `ws_client`**（用它的只有 features/create、features/mv、
/// features/assistant），智能体这条线一个字都没订阅。唯一那条拉取通道 `job.status`
/// 要模型自己想起来才调，而它的解包是错的（见 [AgentJobSnapshot.fromBody]）。
/// 两头都指望不上，job 的终态就到不了屏幕 —— 这就是真机那一屏停了 2 分钟的「正在办」。
abstract class AgentJobWatchCapableSession {
  AgentJobWatch? get jobWatch;
}

/// 一条任务在界面上的两个固定身份：步骤卡的 id 与我们那条回执的 id。
/// 两边共用同一份，是为了让"终态到来时该改哪一条"这件事只有一个答案。
String agentJobStepId(String jobId) => 'agent-job:$jobId';
String agentJobReceiptId(String jobId) => 'agent-job-receipt:$jobId';

/// 拍板那一步（派单那一跳）在界面上的固定身份 —— 与上面那两个同一套规矩：
/// **固定 id** 才能被后来的真源改口，也才谈得上"屏上常驻的那一条到底是哪一条"。
const String kAgentBriefDispatchStepId = 'agent-brief-dispatch';
const String kAgentBriefDispatchReceiptId = 'agent-brief-dispatch-receipt';

/// 端侧引擎的会话接口（唯一依赖面）。
abstract class AgentSession {
  Stream<AgentEvent> get events;
  Future<void> send(String text);

  /// 选择某题的某个选项（optionIdx 为 null 表示"这题不选"）。
  Future<void> answer(int qIdx, int? optionIdx);

  /// 跳过某题（服务端按 recommended_idx 填，方案 §1.4）。
  Future<void> skipQuestion(int qIdx);

}

/// 「用户亲自在主 CTA 上拍过板」这件事的出口（由宿主实现的可选能力）。
///
/// 为什么需要它：方案 D-2 把"出曲前"的总确认定成**一次**（简报卡），而方案 §6.5 又要求
/// "派单永远走票"。两者不冲突 —— 人只拍一次板，票照发：这一句就是告诉宿主
/// 「这一轮用户已经按过那颗钮了，草稿可以直接开工，不必再让他点第二遍」。
///
/// 它是**一次性**的（宿主用完即销），而且模型没有任何途径把它写成 true：
/// 它是界面 → 宿主的一条方法调用，不在模型能填的任何入参里。
abstract class AgentBriefApproval {
  void grantBriefApproval();
}

/// 确认票通道（拍板权在人）。引擎契约里没有票的确认方法，所以界面对接的是
/// 这个由集成方注入的窄接口（现网 `AssistantApiClient.confirmTicket/denyTicket`
/// 可直接适配），不在 [AgentSession] 上私自发明方法。
abstract class AgentTicketGateway {
  Future<void> confirm(String ticketId);
  Future<void> deny(String ticketId);
}

/// 「会话自己带得出票面通道」这件事（宿主接上了出票通道时才实现它）。
///
/// 为什么要有它：`agentTicketGatewayProvider` 以前恒为 null，而没人 override 过它 ——
/// 于是 `_runTicket` 拿到 null 就 `return`，**用户点「就按这张票办」时屏幕上连一句
/// "我做不到"都没有**。现在默认从会话身上取，接线方漏 override 也不会再出现死钮。
abstract class AgentTicketCapableSession {
  AgentTicketGateway get ticketGateway;
}

// ═══════════════════════════════════════════════════════════════════════════
// 第 1 段 · 文案净化（§11.5 黑话纪律）
// ═══════════════════════════════════════════════════════════════════════════

final List<RegExp> _agentBannedAscii = [
  RegExp(r'\btool[\s_-]?calls?\b', caseSensitive: false),
  RegExp(r'\bfunction[\s_-]?calls?\b', caseSensitive: false),
  RegExp(r'\breasoning[\s_-]?tokens?\b', caseSensitive: false),
  RegExp(r'\btokens?\b', caseSensitive: false),
  RegExp(r'\bskills?\b', caseSensitive: false),
  RegExp(r'\bmodels?\b', caseSensitive: false),
  RegExp(r'\bllms?\b', caseSensitive: false),
  RegExp(r'\blanes?\b', caseSensitive: false),
  RegExp(r'\bapis?\b', caseSensitive: false),
  RegExp(r'\bprompts?\b', caseSensitive: false),
  RegExp(r'(searxng|vllm|llama|gguf|nvfp4|int8|qwen[\w.-]*|deepseek|gpt[\s-]?[\d.]*|ace[\s_-]?step|comfyui|whisper|sherpa)', caseSensitive: false),
];
const List<String> _agentBannedAsciiRepl = [
  '要办的事',
  '要办的事',
  '思考用量',
  '字数',
  '配方',
  '后台',
  '后台',
  '路线',
  '服务',
  '说明',
  '后台',
];

/// 只作用于「助手/服务端回传的字符串」的幂等禁词过滤（与 mvHuman 同思路）。
/// **不要**用在语音控件自己的文案上（那句"到「我的 · 语音能力」下载模型"是成品话术）。
String agentHuman(String? raw) {
  var s = (raw ?? '').trim();
  if (s.isEmpty) return s;
  for (var i = 0; i < _agentBannedAscii.length; i++) {
    s = s.replaceAll(_agentBannedAscii[i], _agentBannedAsciiRepl[i]);
  }
  // 内部能力名（`music.propose_generate` 这种 `命名段.名字` 形状）不许上屏：引擎把工具自报的
  // 降级拼成「能力名：那句话」直接进告警，念出来就是把内部名念给了用户（§11.5 黑话纪律）。
  // 只认**已知的命名段**（工具名都出自这几个命名空间），刻意不写宽的 `[a-z]+\.[a-z]+` ——
  // 宽版会把用户/助手句子里的「wikipedia.com」「1.5 分钟」这类一起咬掉，那是另一种难读。
  s = s.replaceAllMapped(
    RegExp(r'\b(?:music|agent|mv|job|jobs|catalog|knowledge|memory|intent|library|skill|skills|works)\.[a-z][a-z0-9_.]*\b'),
    (_) => '这一步',
  );
  // 拍板权在人：智能体不得宣布"办成了"（CONTRACTS.md:828）。
  s = s
      .replaceAll('已完成', '已提交确认')
      .replaceAll('已生成', '已提交确认')
      .replaceAll('已出歌', '已提交确认')
      .replaceAll('大模型', '助手')
      .replaceAll('引擎', '后台')
      .replaceAll('意图卡', '灵感卡')
      .replaceAll('意图', '想法');
  return s;
}

/// 工具名 → 人话。界面**绝不**把引擎内部名（`music.set_card` 之类）显示给用户。
String agentHumanToolLabel(String name) {
  const map = <String, String>{
    // 端侧**有真工具**的行，2026-12-01 起一律引用工具那一侧的常量，本表不再自己写句子
    // （判词 `test/agent_activity_label_single_source_test.dart`）：真跑工具时上屏的是
    // `activityLabel`，这里另写一句就是死字 + 会说谎的展示位。
    // 还留着自由文案的只剩两类：
    //  ① 端侧没有对应工具、但**逐行登记在册**的那几行（`music.set_card` / `music.adjust_params` /
    //    `music.memory` / `memory_get`）—— 判词 I 按名字点名管着它们（名单外多一行就红），
    //    判词 J 管着它们的句子不许与某条活通道的真句相近，判词 K 管着它们不许带完成时口吻。
    //    为什么这几行是**死字**：屏幕读这张表只有一条通道（本文件 `agentHumanToolLabel(call.name)`
    //    在 label 缺省时兜底），而 `call.name` 只可能来自注册表；模型喊了一个注册表里没有的名字，
    //    引擎发的是 `AgentToolDeprecated`（`agent_bootstrap.dart:643-650`，念「这条路现在走不通」），
    //    压根不查这张表。
    //  ② 今天恰好与工具同句的几行（`job.status` / `intent.read` / `memory.forget` /
    //    `agent.ask_user` / 三条 propose…）—— 它们还没并成引用，但判词 H
    //    （真装配注册表逐个工具比 `activityLabel == 表里那句`）已经把它们钉住，谁劈成两套当场红。
    //
    // 2026-12-02 摘掉的四行（`memory_set` 是 lead 点名的那条，其余三行是同一条判词顺手抓出来的）：
    //  `'memory_set': '我记下了你的偏好'`      —— 端侧/服务端都没有这个工具（`src/server` 全仓 0 命中，
    //    偏好走 `memory.write` / `memory.forget`），句子却与 `memory.write` 的真句「我记下了这个偏好」
    //    只差两个字（判词 J），还是完成时口吻（判词 K）：替一条不存在的路宣布"记下了"。
    //  `'music.set_title': '我改好了标题'`      —— 同上，「改好了」是完成时（改标题今天没有工具，
    //    真改标题走 `music.propose_card_patch` 那张要用户点头的票）。
    //  `'memory_delete': '我删掉了那条偏好'`    —— 删偏好走 `memory.forget`（真句「我把那条偏好撤掉了」），
    //    这行是它的近重复死孪生（判词 J + K）。
    //  `'music.generate': '我准备把这首歌做出来'` —— 出歌必须由 `music.propose_generate` 出票、用户确认，
    //    端侧没有 `music.generate` 这个工具；这句话正是"票没确认前不许说办成了"（CONTRACTS.md:828）
    //    里"准备把它做出来"那一档。
    // 今天再有人想加这种行，判词 I 当场红；哪天真注册了同名工具，那一行必须改成引用工具的
    // `activityLabel`（判词 H），不许在这里自己编一句。
    'library.search': kLibrarySearchActivityLabel, // 刻意带「你的」：读的是用户自己的作品，与 catalog.lookup 查平台目录区分开
    // 单一真源（D2 定案）：真工具调用走的是引擎带下来的 `activityLabel`，这张表只对
    // "没有 label 的步骤"兜底 —— 过去它在这里另写了一句「我去查了一下外面的说法」，
    // 于是屏幕上一句、代码里另一句（读代码的人以为屏幕上会出现后者）。同一条通道不许
    // 有两套话，所以这里引用工具用的那一个常量。
    'knowledge.web_search': kWebSearchActivityLabel,
    'music.set_card': '我把你的想法记进卡里', // 死表行（端侧无此工具，助手侧的票面动作名）：在册，见判词 I 名单
    'music.adjust_params': '我调了要用的说法', // 死表行（同上）：在册，见判词 I 名单
    'music.memory': '我看了看你平时的偏好', // 死表行（读的口吻，端侧无此工具）：在册，见判词 I 名单
    'memory_get': '我看了看你的偏好', // 死表行（抄上游的名字，端侧无此工具）：在册，见判词 I 名单
    // 2026-12-02 这里少四行：`memory_set`（「我记下了你的偏好」）/ `music.set_title`（「我改好了标题」）/
    // `memory_delete`（「我删掉了那条偏好」）/ `music.generate`（「我准备把这首歌做出来」）。
    // 四个名字端侧与服务端都没有工具（见上面那条注释逐行的判决），句子全是完成时口吻，
    // 其中两句还与 `memory.write` / `memory.forget` 的真句只差两个字 —— 判词 I/J/K 一并抓出来删了。
    // 今天到不了屏幕的句子不许留在表里：它会骗下一个读代码的人，也会在真注册同名工具那天劈成两套。
    // `load_skill` 这一行 2026-12-01 并成了工具那一句（判词 A/B/C/D）。这里**刻意保留**的分叉
    // 不是"表 vs 工具"，而是「通用句 vs 点名句」：卡最终念的是 [agentManualCardText] 那句
    // 「翻出《曲风配方》这份做法」，通用那句只归"还不知道是哪一份"的那一段（刚开卡 / 结果没回来 /
    // 正文没取到 —— `engine/agent_runner.dart:696` 只在 `!result.isError` 时才补真名）。
    // 旧注释拿"同屏三张卡念同一句 = 不知所谓"当"表里再留一句通用话"的理由，逐条已查实**不成立**：
    //  · 份数不是三 —— 内置集 3 份（`skills/builtin_skills.dart:104/112/120`），但 2026-12-01 起
    //    服务端下发层真合进来了（`skills/agent_skills_refresh.dart`），屏上是 N 份；
    //  · 同屏并排要先点「看」—— 收起态只摆最近一条 (+钉住的 job)，`ui/agent_step_tile.dart:505-511`；
    //  · 成功的卡会被逐张点名（本文件 `StepManualLoaded` 那一档），念的本来就不是同一句；
    //  · 而「本机自带」对**服务端下发的正文**（`GET /v1/agent/skills/:name`）是假的 ——
    //    2026-12-02 起这条谎收掉了：那张卡右侧的状态字不再由本文件硬写 `localOnly`，
    //    改由"这一趟真为这份手册打过网络没有"点档（`StepManualLoaded.remote` →
    //    `engine/agent_offline_copy.dart:agentManualStepTruth`，判词
    //    `test/agent_manual_card_status_truth_test.dart`）：真出过网 ⇒ 「服务器已回话」；
    //    内置那三份照旧 ⇒ 「本机自带，没问过服务器」；下发那份命中缓存 ⇒ 不给状态字。
    //    卡片这边永远只说来路，不替状态字代言（`agentManualCardText` 的注释写着这条分工）。
    // 两套各管各的展示位，谁也不许把它们改成一样（判词 F/G 钉着）。
    'load_skill': kLoadSkillActivityLabel,
    // 提问卡这一步必须有一句自己的人话：落到兜底那句「助手正在办一件事」，
    // 用户会不知道屏幕上突然出现的三张卡片是谁在问什么（§11.5：步骤要说人话）。
    'agent.ask_user': '我把要问你的事列成了选项',
    // `'music.generate'` 那一行（「我准备把这首歌做出来」）2026-12-02 删：端侧没有这个工具，
    // 出歌走 `music.propose_generate` 出票 + 用户确认票，"准备把这首歌做出来"是替没发生的事宣布开工。
    'music.propose_card_patch': '我把这张任务单整理好了',
    'music.propose_generate': '我把这次要做的事列成清单了',
    'mv.propose_shot_rework': '我把这个镜头要改的地方写好了',
    'catalog.lookup': kCatalogLookupActivityLabel, // 「风格词」是产品对这批词条的既有统称，比「能用的说法」具体（含糊的那句已删）
    'job.status': '我看了一眼进度',
    'intent.read': '我又看了一眼那张任务单',
    'memory.write': kMemoryWriteActivityLabel, // 「这个」= 一次只记一条；「你的偏好」那种整片画像的口吻已删
    'memory.forget': '我把那条偏好撤掉了',
  };
  for (final e in map.entries) {
    if (e.key == name) return e.value;
  }
  // 未知工具一律收敛成一句人话：宁可含糊，也不外泄内部名（§11.5）。
  return '助手正在办一件事';
}

/// APK 自带的那三份做法：内部名 → （人话名，它到底是干什么用的）。
///
/// 内置集只有这三份（`skills/builtin_skills.dart`；服务端还会往下发别的，所以屏上这张卡
/// 的份数是 N 不是三，`skills/agent_skills_refresh.dart`）。为什么要**点名 + 说用途**：
/// 结果回来之前它们念的都是同一句通用话「我翻出这套做法」，而**收起态**只摆最近一条
/// （`ui/agent_step_tile.dart:505-511`），用户点「看」摊开就可能看到并排几张一模一样的 ——
/// 读完仍然不知道它翻了什么、翻了有什么用。要么别出这张卡，要么就把是哪一份、干什么用说清
/// （老板那句「不知所谓」的正解；2026-12-01 复核：旧注释说"同屏三张卡念同一句"已过期，
/// 依据见上面 `load_skill` 那一行的注释与判词 F/G）。
///
/// ⚠️ **这份表只许装内置集**（`test/agent_manual_card_server_skill_test.dart` 那条"证据"判词
/// 当场拦着）：把某个**下发**技能的名字硬编码进来，就是下一个会说谎的展示位 —— 下发集是运营侧
/// 改的（`src/server/core/agentskills.js` 的 SEEDS 与 `agent_skills.delivered`），今天叫
/// 《曲风配方》的那份明天可能换成别的内容，而我们的中文名还挂在它身上。
const Map<String, (String, String)> _kAgentBuiltinManuals =
    <String, (String, String)>{
  'interview-opening': ('开场三问', '按它一次问齐情绪、谁来唱、曲风'),
  'genre-recipe': ('曲风配方', '按它定 BPM 与配器，只用平台真有的说法'),
  'voice-casting': ('人声选角', '按它把人声与性别单独落位，不被曲风挤掉'),
};

/// 认不出名字的那几档（= 不在 [_kAgentBuiltinManuals] 里的）该念的话。**一个字都不许带 raw id**。
///
/// 为什么退成"说清来路"而不是把服务端的 `description` 抄上来当名字：
///  * 下发响应里**没有**"给人看的名字"这个字段 —— 表 `agent_skills` 的列是
///    `name/description/body/rank/kind/enabled/delivered/updated_at`（`src/server/core/store.js:400-409`），
///    目录响应只递 `name/description/rank/kind`（`src/server/core/agentskills.js:166` 的 SELECT →
///    `src/server/api/agent.js:431-434`），正文响应同一批字段（`api/agent.js:436-443`）；
///    端侧 `RemoteSkillSource.fetchCatalog` 读到的也就那几个（`skills/remote_skill_source.dart:63-77`）。
///  * `description` 是运营侧写的"这份手册干什么用"，**不是名字**，而且是自由文本：服务端种子里
///    `budget-explain` 那句写着「讲清这次要花多少积分、为什么，以及怎么少花；不许许诺新开会话能重置额度」
///    （`src/server/core/agentskills.js:112-113`）—— 原样搬上卡就把钱与配额的字样念给了用户
///    （v5.9.8 红线：智能体一个字都不提钱）。
///  * 于是这里只说**我们真知道**的那件事：它来自哪一层。不假装知道里面写了什么，也不替它编一个
///    中文名 —— 下发集是运营侧随时会换的，硬编码一个中文名就是下一个会说谎的展示位。
const String _kAgentManualServerLabel = '翻出一份服务端给的做法';
const String _kAgentManualServerDedupLabel = '这份服务端给的做法刚才已翻过';
const String _kAgentManualBundledLabel = '翻出一份 App 里带着的做法';
const String _kAgentManualBundledDedupLabel = '这份 App 里带着的做法刚才已翻过';
const String _kAgentManualPlainLabel = '翻出一份这次拿到的做法';
const String _kAgentManualPlainDedupLabel = '这份做法刚才已翻过';
const String _kAgentManualNoNameDetail = '这份做法没带给人看的名字，按它写的步骤往下做';
const String _kAgentManualDedupDetail = '这一趟没取新东西，照上文那份做';

/// 上面那六句**不再用来数份数**（2026-12-02）。
///
/// 以前这里挂着一张 `_kAgentManualUnknownLabels` + `_looksLikeUnnamedManualCard()`：reducer
/// 现数"步骤流里有几张卡的卡面长着我产的这六句"来排第几。它数的是**卡片与趟次**，不是手册 ——
/// 去重命中那一趟（一个字节都没新取）也占一个号，于是真机上出现了
/// 「这份服务端给的做法刚才已翻过（第 3 份）」，而那一轮真取到正文的只有两份
/// （帧 `tmp/evidence/k40-0d96851/crops/I1-2.png` 与 `crops/F4-1.png`）。
/// 今天份数由 `StepManualLoaded` 那一档按 `AgentStep.manualFetched` + `manualName` 分配，
/// 判词 `test/agent_manual_count_truth_test.dart`。留着这张表就是留着第二条会数错的路子，删。

/// 一张"翻手册"的卡该念出来的标题与结果行（见 [StepManualLoaded]）。
///
/// 标题 = 动词 + 具体对象（哪一份），结果行 = 拿到什么、拿来干什么。两行不许同义重复。
///
/// 两条红线（2026-12-02 真机 K40 量到第一条，帧 `tmp/evidence/k40-labels/crops/AO0-1.png`）：
///  1. **内部名不许上屏**（§11.5）。旧写法在认不出名字时排了一个 `'《$name》'`，于是屏上念的是
///     「翻出《create-pipeline》这份做法 / 按这份手册往下做」—— 把模型填的调用参数念给了用户。
 ///  2. **「本机自带」不归这里说**。那是状态字（`engine/agent_offline_copy.dart:58`）的话，
 ///     而状态字从 2026-12-02 起按"这一趟真打过网络没有"点档（`agentManualStepTruth`）——
 ///     对服务端下发的正文它既不念「本机自带」（那是 APK 里带着的东西的话），
 ///     命中缓存那一趟也不演「服务器已回话」。卡片这边只说真知道的来路，不替状态字代言。
///
/// [source] = 这份手册来自哪一层（[StepManualLoaded.source]）。null = 装配没说，那就连来路都不猜。
/// [unnamedOrdinal] = 它是这份会话里第几份**真取到过正文的**"没名字的"手册（两份并排时屏上必须
/// 互相分辨得开，否则摘掉 raw id 就退化成老板那句「不知所谓」）。这个号由 reducer 按
/// `AgentStep.manualName` **分配**、只发给真取到正文的那一趟（`AgentStep.manualFetched`）：
/// 降级趟不占号、去重命中复用原号 —— 一个号对一份真存在的手册，见 `StepManualLoaded` 那一档
/// 与判词 `test/agent_manual_count_truth_test.dart`。序号里不许带范围词，理由写在那儿。
({String label, String detail}) agentManualCardText(
  String skillName, {
  bool deduped = false,
  AgentSkillSource? source,
  int? unnamedOrdinal,
}) {
  final name = skillName.trim();
  final known = _kAgentBuiltinManuals[name];
  if (known != null) {
    final who = '《${known.$1}》';
    return (
      // 去重命中 = 这一趟什么都没新取，只是提醒模型照上文做 —— 卡上就得这么说，
      // 不许再念一遍"翻出了什么"（那又是一次同义复读）。
      label: deduped ? '$who刚才已翻过' : '翻出$who这份做法',
      detail: deduped ? _kAgentManualDedupDetail : known.$2,
    );
  }
  final base = switch (source) {
    AgentSkillSource.server => deduped ? _kAgentManualServerDedupLabel : _kAgentManualServerLabel,
    AgentSkillSource.builtin =>
      deduped ? _kAgentManualBundledDedupLabel : _kAgentManualBundledLabel,
    // 用户自己存的那层、以及装配没告诉我们来路的那些：只说"拿到了"，不替它认领任何来路。
    AgentSkillSource.user => deduped ? _kAgentManualPlainDedupLabel : _kAgentManualPlainLabel,
    null => deduped ? _kAgentManualPlainDedupLabel : _kAgentManualPlainLabel,
  };
  final n = unnamedOrdinal;
  return (
    // 序号**刻意不带"这一轮"这种范围词**：步骤流跨回合不清屏（`TurnStarted` 那一档只把
    // 没等到结果的旧卡标成"没等到结果"，整份列表留着），所以它数的是"这份会话里排第几"。
    // 范围说错也是一句谎，宁可只说个光秃秃的序号。
    label: (n != null && n > 1) ? '$base（第 $n 份）' : base,
    detail: deduped ? _kAgentManualDedupDetail : _kAgentManualNoNameDetail,
  );
}


// ═══════════════════════════════════════════════════════════════════════════
// 第 2 段 · UI 视图模型（界面只认这一段）
// ═══════════════════════════════════════════════════════════════════════════

/// 澄清题的选项：`{idx, label, set:{…}}`。
/// 选项自带生效参数（契约 v5.5.9），界面**不靠**猜 label 字面。
class AgentAskOption {
  const AgentAskOption({
    required this.idx,
    required this.label,
    this.set = const <String, dynamic>{},
  });

  final int idx;
  final String label;

  /// 生效载荷（`tags_add/genre_add/mood_add/vocal/bpm/sec/count`）。
  /// 只用于算简报，键名永不上屏。
  final Map<String, dynamic> set;

  factory AgentAskOption.fromMap(Map m) {
    final s = m['set'];
    return AgentAskOption(
      idx: m['idx'] is num ? (m['idx'] as num).toInt() : int.tryParse('${m['idx']}') ?? 0,
      label: '${m['label'] ?? ''}'.trim(),
      set: s is Map
          ? s.map((k, v) => MapEntry('$k', v))
          : const <String, dynamic>{},
    );
  }
}

class AgentAskQuestion {
  const AgentAskQuestion({
    required this.qIdx,
    required this.title,
    required this.options,
    this.recommendedIdx,
    this.hint,
  });

  final int qIdx;
  final String title;
  final List<AgentAskOption> options;
  final int? recommendedIdx;

  /// 题目下的一行补充（可选，说人话）。
  final String? hint;

  factory AgentAskQuestion.fromMap(Map m, {int fallbackIdx = 0}) {
    final opts = (m['options'] as List? ?? const [])
        .whereType<Map>()
        .map(AgentAskOption.fromMap)
        .toList(growable: false);
    final rec = m['recommended_idx'] ?? m['recommendedIdx'];
    return AgentAskQuestion(
      qIdx: m['q_idx'] is num
          ? (m['q_idx'] as num).toInt()
          : int.tryParse('${m['q_idx']}') ?? fallbackIdx,
      title: agentHuman('${m['q'] ?? m['title'] ?? ''}'),
      options: opts,
      recommendedIdx: rec == null
          ? null
          : (rec is num ? rec.toInt() : int.tryParse('$rec')),
      hint: m['note'] == null ? null : agentHuman('${m['note']}'),
    );
  }

  AgentAskOption? get recommended {
    final r = recommendedIdx;
    if (r == null) return null;
    for (final o in options) {
      if (o.idx == r) return o;
    }
    return null;
  }

  AgentAskOption? optionAt(int idx) {
    for (final o in options) {
      if (o.idx == idx) return o;
    }
    return null;
  }
}

enum AgentEntryRole { user, assistant, notice }

class AgentChatEntry {
  const AgentChatEntry({
    required this.id,
    required this.role,
    required this.text,
  });

  final String id;
  final AgentEntryRole role;
  final String text;
}

enum AgentStepState { running, done, awaiting, skipped }

class AgentStep {
  const AgentStep({
    required this.id,
    required this.label,
    required this.state,
    this.detail,
    this.truth = AgentStepTruth.working,
    this.toolName = '',
    this.manualName,
    this.manualFetched = false,
    this.manualOrdinal,
  });

  final String id;
  final String label;
  final AgentStepState state;
  final String? detail;

  /// 这张卡此刻的**真相** —— 状态字与配色只认它（见 `ui/agent_step_tile.dart` 的 `_dot`）。
  ///
  /// 为什么不能只看 [state]：真机上 `state=done` 是由「引擎回了个 ok」推出来的，
  /// 既不看连通性、也不问这一步有没有服务器背书，于是断网那一屏照样并排挂着两张绿卡
  /// 「办好了」。**成功态只有 [AgentStepTruth.serverDone] 配亮**（`agentMayShowSuccess()`）。
  final AgentStepTruth truth;

  /// 引擎内部的工具名。**只用于判 localOnly / 挑文案，绝不上屏**（§11.5）。
  final String toolName;

  /// 「翻手册」那几张卡：这一趟翻的是**哪一份**手册（内部名）。
  ///
  /// 与 [toolName] 同一档待遇：**只当判据，绝不上屏**（§11.5；判词
  /// `test/agent_manual_count_truth_test.dart` 定帧渲染那条当场拦）。
  /// 存它的唯一用途是给份数当**身份**：同一份手册的两张卡必须是同一个号，
  /// 换了一份才往后排一个号 —— 拿卡面文字当身份就会把"没取到正文的那趟"也算进份数。
  final String? manualName;

  /// 这一趟**真的把正文取到手、回填进了模型上下文**（= 工具那条成功分支，`deduped == false`）。
  ///
  /// 它是份数唯一的"占号资格"判据：正文取用失败 / 取回空 的那一趟发不出 `StepManualLoaded`，
  /// 这个字段就永远是 `false` ⇒ 不占号；去重命中那一趟也是 `false`（它只回一行摘要，
  /// 没取新东西）⇒ 同样不占号，只复用 [manualName] 已经占下的那个号。
  final bool manualFetched;

  /// 屏上那句「（第 N 份）」里的 N —— 由 reducer 在 [StepManualLoaded] 那一档**按名字分配**。
  ///
  /// `null` = 这张卡不参与份数（内置点名表里那三份念得出中文名，不需要序号分辨；
  /// 没取到正文的那趟没资格占号；去重命中而这个名字在本份会话里没占过号也不凭空给一个）。
  final int? manualOrdinal;

  AgentStep copyWith({
    String? label,
    AgentStepState? state,
    String? detail,
    bool clearDetail = false,
    AgentStepTruth? truth,
    String? toolName,
    String? manualName,
    bool? manualFetched,
    int? manualOrdinal,
  }) {
    return AgentStep(
      id: id,
      label: label ?? this.label,
      state: state ?? this.state,
      detail: clearDetail ? null : (detail ?? this.detail),
      truth: truth ?? this.truth,
      toolName: toolName ?? this.toolName,
      manualName: manualName ?? this.manualName,
      manualFetched: manualFetched ?? this.manualFetched,
      manualOrdinal: manualOrdinal ?? this.manualOrdinal,
    );
  }
}

/// 简报里的一行「将要生效」的参数。value 必须是人话，键名不外泄。
class AgentBriefRow {
  const AgentBriefRow(this.label, this.value);
  final String label;
  final String value;
}

class AgentTicketInfo {
  const AgentTicketInfo({
    required this.id,
    required this.actionLabel,
    this.credits,
    this.diff,
    this.minutes,
    this.status = 'pending',
    this.busy = false,
    this.count,
    this.sec,
    this.jobId,
  });

  final String id;
  final String actionLabel;
  final String? diff;
  final int? credits;
  final int? minutes;

  /// pending / confirmed / denied / succeeded …
  final String status;
  final bool busy;

  /// 服务端定下来的**权威**条数与时长（随票回带）。界面念的数、模型念的数、真正派单的数
  /// 必须由它出：三方各报一个数就是真机上「简报说 3 首、模型草稿说 1 条」那个自相矛盾。
  final int? count;
  final int? sec;

  /// 票消费后服务端建出的任务编号（有它才可以说「已经开始做了」）。
  final String? jobId;

  bool get pending => status == 'pending';
  bool get settled => status == 'succeeded' || status == 'confirmed';
}

enum AgentPhase { idle, thinking, awaitingAnswer, awaitingConfirm }

/// 界面唯一读取的状态。
class AgentUiState {
  const AgentUiState({
    this.entries = const [],
    this.draft,
    this.steps = const [],
    this.questions = const [],
    this.answers = const {},
    this.skipped = const {},
    this.askLead,
    this.askLocked = false,
    this.briefRows = const [],
    this.briefHeadline = '',
    this.ticket,
    this.phase = AgentPhase.idle,
    this.sending = false,
    this.confirming = false,
    this.confirmed = false,
    this.error,
    this.mode,
    this.thinkingClock,
    this.activityLabel,
    this.offline = false,
    this.offlineServerUrl,
    this.lastFailedText,
  });

  final List<AgentChatEntry> entries;

  /// 正在流出的本回合草稿（`reasoning` 永不上屏）。
  final AgentTurnDraft? draft;
  final List<AgentStep> steps;

  /// 主动提问卡片区（至多 3 题，与聊天同屏）。
  final List<AgentAskQuestion> questions;
  final Map<int, int> answers;
  final Set<int> skipped;
  final String? askLead;
  final bool askLocked;

  final List<AgentBriefRow> briefRows;
  final String briefHeadline;
  final AgentTicketInfo? ticket;
  final AgentPhase phase;
  final bool sending;
  final bool confirming;
  final bool confirmed;
  final String? error;
  final String? mode;

  /// 「助手在想」的秒表 —— 按下发送那一刻起表，回合收尾停表（null = 没在等）。
  ///
  /// 为什么是 [Stopwatch] 而不是 `DateTime`：widget 测试里只有 Stopwatch 走 FakeAsync 的假时钟，
  /// 拿 `DateTime.now()` 写出来的计时条在测试里永远停在 0 秒，"秒级进行中态"就等于没测到。
  final Stopwatch? thinkingClock;

  /// 当前在干什么（**只**取引擎自己写的人话 `userLabel`，例：'正在整理下一步'）。
  /// null = 引擎没说，界面用它自己那句默认的「助手在想…」。
  final String? activityLabel;

  /// 连不上后台（`sessionProvider.netOnline` + 常驻连通性判据，或这一轮按 transport 收的口）。
  ///
  /// 真机上这一位从来没有过：智能体页根本不读连通性，于是顶部红横幅写着连不上、
  /// 底下照样给用户一个能打的输入框、一张绿卡、一句客套话（离线整改 §二 / §六）。
  final bool offline;

  /// 离线卡上要**原样念出来**的那个地址（`configProvider.baseUrl`）。空串 = 地址没设。
  final String? offlineServerUrl;

  /// 没发出去 / 没办成的那**一句原话**。它是「重试」的弹药：点重试 = 原样重发这一句。
  final String? lastFailedText;

  bool get busy => sending || confirming;
  bool get hasDraftText => (draft?.content?.trim().isNotEmpty ?? false);

  /// 「已经发出去了，但一个字都还没回来」—— 这一段就是老板说的"跟卡死了一样"。
  /// 界面上这一位必须**在动**：转的图标 + 走字的秒数，一个都不能少。
  bool get awaitingFirstCharacter => busy && !hasDraftText;
  /// 简报卡出现条件**不含价格**：没定下参数之前，不该为了念账本而把卡撑出来。
  bool get showBrief => briefRows.isNotEmpty || ticket != null;

  int get unansweredCount {
    var n = 0;
    for (final q in questions) {
      if (!answers.containsKey(q.qIdx) && !skipped.contains(q.qIdx)) n++;
    }
    return n;
  }

  bool get questionsAnswered => questions.isNotEmpty && unansweredCount == 0;

  /// 主 CTA 是否可点 + 不可点的原因（§11.6：不可点的件必须说清为什么）。
  ({bool enabled, String reason}) get confirmGate {
    if (confirming) return (enabled: false, reason: '正在提交你的确认');
    if (confirmed) return (enabled: false, reason: '已经交给你拍板过了');
    if (sending) return (enabled: false, reason: '助手还在说，稍等一下');
    if (questions.isNotEmpty && !questionsAnswered) {
      return (enabled: false, reason: '还有 $unansweredCount 题没答，可以点「跳过这题」');
    }
    // 这里**不看价格**（2026-11-28 产品拍板）：还没产出任何东西之前，主 CTA 不许被
    // "价格没取到 / 还在读 / 余额不够"扣住 —— 那是把计费台当成了产品。
    // 钱只由服务端裁决：真不够时它拒绝，失败原话经 _fail 如实上屏，不在此预演。
    return (enabled: true, reason: '');
  }

  AgentUiState copyWith({
    List<AgentChatEntry>? entries,
    AgentTurnDraft? draft,
    bool clearDraft = false,
    List<AgentStep>? steps,
    List<AgentAskQuestion>? questions,
    Map<int, int>? answers,
    Set<int>? skipped,
    String? askLead,
    bool clearAskLead = false,
    bool? askLocked,
    List<AgentBriefRow>? briefRows,
    String? briefHeadline,
    AgentTicketInfo? ticket,
    bool clearTicket = false,
    AgentPhase? phase,
    bool? sending,
    bool? confirming,
    bool? confirmed,
    String? error,
    bool clearError = false,
    String? mode,
    Stopwatch? thinkingClock,
    bool clearThinkingClock = false,
    String? activityLabel,
    bool clearActivity = false,
    bool? offline,
    String? offlineServerUrl,
    bool clearOfflineServerUrl = false,
    String? lastFailedText,
    bool clearLastFailedText = false,
  }) {
    return AgentUiState(
      entries: entries ?? this.entries,
      draft: clearDraft ? null : (draft ?? this.draft),
      steps: steps ?? this.steps,
      questions: questions ?? this.questions,
      answers: answers ?? this.answers,
      skipped: skipped ?? this.skipped,
      askLead: clearAskLead ? null : (askLead ?? this.askLead),
      askLocked: askLocked ?? this.askLocked,
      briefRows: briefRows ?? this.briefRows,
      briefHeadline: briefHeadline ?? this.briefHeadline,
      ticket: clearTicket ? null : (ticket ?? this.ticket),
      phase: phase ?? this.phase,
      sending: sending ?? this.sending,
      confirming: confirming ?? this.confirming,
      confirmed: confirmed ?? this.confirmed,
      error: clearError ? null : (error ?? this.error),
      mode: mode ?? this.mode,
      thinkingClock: clearThinkingClock ? null : (thinkingClock ?? this.thinkingClock),
      activityLabel: clearActivity ? null : (activityLabel ?? this.activityLabel),
      offline: offline ?? this.offline,
      offlineServerUrl: clearOfflineServerUrl
          ? null
          : (offlineServerUrl ?? this.offlineServerUrl),
      lastFailedText:
          clearLastFailedText ? null : (lastFailedText ?? this.lastFailedText),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 第 3 段 · 控制器（吃引擎事件，吐 AgentUiState）
// ═══════════════════════════════════════════════════════════════════════════

/// 出曲前确认时发给引擎的那句话（引擎据此走确认票 → 派单，永远先票后扣费）。
const String kAgentConfirmUtterance = '就用这些，开始做';

/// 伴创一次问齐的题数（方案 §6.1：伴创卡 ask_budget=3；板块小助手 0 题=单轮）。
const int kAgentAskBudget = 3;

class AgentUiController extends StateNotifier<AgentUiState> {
  AgentUiController({
    required AgentSession session,
    int askBudget = kAgentAskBudget,
    AgentTicketGateway? tickets,
    StyleCatalog? styleCatalog,
    bool Function()? isOnline,
    Future<void> Function()? reachabilityProbe,
    AgentJobWatch? jobWatch,
    Duration jobPollEvery = const Duration(seconds: 5),
    int jobPollMax = 120,
    this.baseUrl = '',
  })  : _session = session,
        _askBudget = askBudget,
        _tickets = tickets,
        _catalog = styleCatalog ?? StyleCatalog.fallback,
        _isOnline = isOnline ?? _alwaysOnline,
        _reachabilityProbe = reachabilityProbe,
        _jobWatch = jobWatch,
        _jobPollEvery = jobPollEvery,
        _jobPollMax = jobPollMax,
        super(const AgentUiState()) {
    _sub = _session.events.listen(_onEvent, onError: (Object e) {
      state = state.copyWith(
        error: '助手这边断了一下，再说一遍就行',
        sending: false,
        phase: AgentPhase.idle,
        clearDraft: true,
      );
    });
  }

  final AgentSession _session;
  final int _askBudget;
  final AgentTicketGateway? _tickets;
  // 不再是 final：远程配置晚到时由接线方 `updateStyleCatalog` **就地换**，
  // 而不是重建控制器（重建 = 把用户刚发出去的那句话连气泡一起抹掉，见 agentUiProvider 的注释）。
  StyleCatalog _catalog;

  /// 连通判据（由 `agentUiProvider` 从 `sessionProvider.netOnline` + 常驻连通性注入）。
  ///
  /// 默认"在线"是给**单测**的：那些用例自己造会话、自己决定成不成，界面凭空判它离线就是假离线。
  /// 真机上这一位一定被接线方填上 —— 智能体唯一的出口是 `POST /v1/agent/llm`，
  /// 断网 100% 失败，却照旧给一个能打的输入框 + 一张绿卡，那就是"演"（离线整改 §六.2）。
  final bool Function() _isOnline;

  /// 离线时的**当场复核**通道（装配层注入 `ConnectivityNotifier.probeNow`）。
  ///
  /// 为什么闸门抬起之前要先敲一次门：`_isOnline()` 读的是**上一次流量的结果**，不是此刻的实况。
  /// 服务端活过来之后，只要没人再发请求，那个读数就永远停在"连不上"—— 而"离线时不进引擎"
  /// 这条本意是好（省掉一次注定失败的往返）的闸口，恰好把唯一能翻回在线的那一发请求也拦了。
  /// 真机上这就是「服务端明明活着，屏上却一路『此刻连不上』并且拒绝干活」的收口处。
  ///
  /// 三条不许：复核走的仍是**同一颗真源**（一次真请求成功 ⇒ 拦截器 `markOnline`），
  /// 端侧不自己宣布在线；真死着的时候这一发照样不通 ⇒ 照旧走离线那一屏，诚实一分不减；
  /// 单飞与节流在探针那头，连点打不出风暴。null = 没接线（单测）⇒ 行为与今天完全一致。
  final Future<void> Function()? _reachabilityProbe;

  /// 在连的服务器地址（`configProvider.baseUrl`）。离线卡上要原样念出来排障用。
  final String baseUrl;

  static bool _alwaysOnline() => true;

  /// 接线方（`agentUiProvider` 的 `ref.listen`）在远程配置**晚到**时把风格目录换进来。
  ///
  /// 刻意**不**通知界面：目录只在出票时做风格词校验，屏上没有它的呈现 ——
  /// 更不许它的到达变成控制器重建的由头（那会清空整片聊天流，2026-11-28 小米13 实锤）。
  void updateStyleCatalog(StyleCatalog catalog) {
    _catalog = catalog;
  }

  /// 此刻连不连得上。**读不到判据时按"在线"放行**：宁可让引擎去撞、由失败分支说实话，
  /// 也不凭空对用户说"连不上"——那是把没依据的猜测当成事实，正是这轮要修的那种病。
  bool _online() {
    try {
      return _isOnline();
    } catch (_) {
      return true;
    }
  }

  /// 判据正说"连不上"时，先去敲一次门（一次真请求），别拿一次旧读数把用户堵死。
  ///
  /// 只做"问一句"这一件事：**通不通不由这里判**。真请求成功 ⇒ 既有拦截器把真源翻回在线，
  /// `_online()` 自然就说真话；不通 ⇒ 什么都不发生，调用方照旧走离线那一屏。
  /// 超时兜的是一个挂在半空的探针不许把发送按钮变成转圈（真连不上时它 2s 就回来了）。
  Future<void> _recheckConnectivity() async {
    final p = _reachabilityProbe;
    if (p == null) return;
    try {
      await p().timeout(const Duration(seconds: 3));
    } catch (_) {
      // 敲不开门就是没通：什么都不说，交给下面的闸口说实话。
    }
  }

  /// 真源翻回在线 ⇒ 把这张「此刻连不上」的卡收掉（由 `agentUiProvider` 的 `ref.listen` 调）。
  ///
  /// **只许撤卡，反向一概不做**：这张卡只由"真发不出去"点亮（闸口挡住、或传输层报回真失败）。
  /// 若这里允许凭空点亮离线卡，界面上就多出一颗能自己判离线的第二真源 —— 那正是这轮要拆的东西。
  /// 撤卡也不算"演在线"：判据刚拿到过一次真请求成功，"连不上"那句话已经不是事实了。
  void onConnectivityRestored() {
    if (state.offline) {
      state = state.copyWith(offline: false, clearOfflineServerUrl: true);
    }
  }

  /// 最近一次真按过发送的那句话 —— 「重试」要原样重发的就是它（不是重开一页、不是清空重来）。
  String? _lastUserText;

  /// 界面读状态的唯一入口（`state` 是 StateNotifier 的 protected 成员，
  /// 只允许子类与测试访问；widget 一律走这个只读快照）。
  AgentUiState get snapshot => state;

  /// widget 侧的重建句柄。`state_notifier` 自带一套 addListener，**不是** Flutter 的
  /// [Listenable]，所以 `ListenableBuilder` 要拿这个包一层再用。
  /// 缓存同一个实例：每次 build 新建会让 ListenableBuilder 反复摘挂监听。
  late final Listenable listenable = _ControllerListenable(this);

  StreamSubscription<AgentEvent>? _sub;
  int _entrySeq = 0;

  /// 「服务端真的建出了任务」的凭据，只由 [TicketSettled] 置位。
  /// 拍板之后界面上那句话必须看它说话：真机上坏就坏在拿"用户点过了"当"活开始了"。
  bool _workStarted = false;
  int? _workCount;
  bool _ticketPending = false;

  // ── 把派出去的那一批盯到真终态（2026-11-29 小米13 真机：job 失败 2 分钟，屏上还是「正在办」）──
  //
  // 为什么这一位必须存在：`jobs` 表里那一行早就 `status=failed / error_code=MOCK_FAIL` 了，
  // 而智能体这条线**谁都没去问** —— 服务端的 WSS 推送我们没订阅（`lib/features/agent/**`
  // 里零处 `ws_client`），`job.status` 那个工具要模型自己想起来才调、而且它的解包是错的。
  // 于是那条「已经交给后台排队 / 正在办」的回执从写下那一刻起**再没人改过**。
  // 这里补的就是"有人去问一句"：真源 = `GET /v1/jobs/:id`（与 MV 步③ V46 同一口径），
  // 问到的读数交给 [agentStepTruth] 判状态字 —— 界面自己不判 ok，也不许拿进度/时长演推进。
  final AgentJobWatch? _jobWatch;
  final Duration _jobPollEvery;

  /// 最多问这么多次（默认 5s × 120 = 10 分钟，覆盖得住引擎那边的租约超时清扫）。
  /// 问满就停手：继续敲服务端不改变任何事实，而"没问到"我们照旧不宣判（见 [syncJobsOnce]）。
  final int _jobPollMax;
  final Set<String> _watchedJobs = <String>{};
  Timer? _jobTimer;
  int _jobPolls = 0;
  bool _syncingJobs = false;

  // ── 预算用尽之后的"重挂"通道（2026-11-29 小米13 `.ag7` 真机第三条吞没路径）──────
  //
  // 旧写法是 `_jobPolls >= _jobPollMax ⇒ _jobTimer?.cancel()` 然后就**再也没有然后**：
  // 网络恢复了没人再去问一句，用户又问了一句也没人去问，那条「正在办」就这么停在屏上。
  // 这里保留预算概念（问满就停手，绝不靠常驻轮询换"看得见"），只补"什么时候可以再问一轮"：
  //  · **真在线判据从"连不上"翻回"连得上"** —— 判据沿用注入的那一颗
  //    （root_shell 的 `sessionProvider.netOnline && connectivityProvider`），端侧不自己造
  //    "看起来在线"；那颗判据读的是**本地**状态，看门狗读它不打网络，谈不上烧电；
  //    必须是个**翻转**：判据一直说在线、任务却一直不终态，那不是网络的事，再敲服务端也
  //    不改变任何事实（与"问满停手不宣判"同一条调子）。
  //  · **用户在这屏上有动静**（发言 / 拍板 / 点票 / 答题）—— 他还在等这一批的下文。
  // 节流：只在"已经饿着"时挂看门狗，起盯后立刻摘掉；用户动静也只在饿着时才起盯一次，
  // 于是最坏情况是"每隔 `_reviveEvery` 问一轮预算"，不是连点把轮询打满。
  bool _jobStarved = false;
  Timer? _reviveTimer;
  bool? _lastOnlineSeen;
  static const Duration _reviveEvery = Duration(seconds: 20);

  /// 这条盯梢现在到底挂没挂着（自检与测试读它 —— "修好了却没人调用"那一类缺陷的收尾判词）。
  bool get jobWatchArmed => _jobTimer != null;

  /// 预算用尽、还有没定性的任务在等恢复。
  bool get jobWatchStarved => _jobStarved;

  /// 起盯（或续盯）一轮：把轮询表挂上，预算清零。没这条通道就明说没有，绝不凭空轮询。
  void _armJobWatch() {
    if (_jobWatch == null) return;
    if (_watchedJobs.isEmpty) {
      _stopRevive();
      _jobStarved = false;
      return;
    }
    _stopRevive();
    _jobTimer?.cancel();
    _jobPolls = 0;
    _jobStarved = false;
    _jobTimer = Timer.periodic(_jobPollEvery, (_) => syncJobsOnce());
  }

  /// 问满停手：摘表，但**记下还欠着谁**，并挂上只看本地判据的看门狗等恢复。
  void _starveJobWatch() {
    _jobTimer?.cancel();
    _jobTimer = null;
    if (_watchedJobs.isEmpty) {
      _stopRevive();
      _jobStarved = false;
      return;
    }
    _jobStarved = true;
    if (_reviveTimer == null) {
      _lastOnlineSeen = null; // 新一轮：从"没读到过"开始，只有翻转才算恢复
      _reviveTimer = Timer.periodic(_reviveEvery, (_) => _reviveTick());
    }
  }

  void _stopRevive() {
    _reviveTimer?.cancel();
    _reviveTimer = null;
    _lastOnlineSeen = null;
  }

  void _reviveTick() {
    if (!_jobStarved || _watchedJobs.isEmpty) {
      _stopRevive();
      return;
    }
    final up = _online(); // 本地判据：读它不打网络，不构成额外耗电
    final prev = _lastOnlineSeen;
    _lastOnlineSeen = up;
    if (prev == false && up) _armJobWatch();
  }

  /// 用户有动静 ⇒ 若上一轮预算已经问满，就再起一轮（不重置正在跑的那一轮）。
  void _nudgeJobWatch() {
    if (_jobStarved && _watchedJobs.isNotEmpty) _armJobWatch();
  }

  /// 接线锁：这条通道到底挂上没有（测试与接线自检都读它 —— "修好了却没人调用"是这一类
  /// 缺陷最省钱的收尾判词，MV 那边 V46-⑥ 用同一招钉过）。
  bool get watchesJobs => _jobWatch != null;

  @override
  void dispose() {
    _sub?.cancel();
    _jobTimer?.cancel();
    _jobTimer = null;
    _reviveTimer?.cancel();
    _reviveTimer = null;
    _watchedJobs.clear();
    super.dispose();
  }

  /// 派单之后挂上这一条任务的回执卡，并开始盯它的终态。
  ///
  /// 这一档允许说「正在办」，因为它有真凭据：服务端刚回了一个真任务编号。
  /// 它**不是**"演在推进" —— 这里没有一个字是预估（无 ETA、无百分比、无"马上好"）。
  void _trackJob(String jobId, {int? count}) {
    final id = agentJobStepId(jobId);
    if (!state.steps.any((s) => s.id == id)) {
      state = state.copyWith(
        steps: <AgentStep>[
          ...state.steps,
          AgentStep(
            id: id,
            label: kAgentJobWaitingLabel,
            state: AgentStepState.running,
            truth: AgentStepTruth.working,
            toolName: kAgentJobToolName,
          ),
        ],
      );
    }
    _watchedJobs.add(jobId);
    _armJobWatch(); // 没这条通道就明说没有：只留这张卡，绝不凭空轮询。
  }

  /// 问一遍手上还没定性的任务（真源 `GET /v1/jobs/:id`）。
  ///
  /// 三条不许越过的线：
  ///  · **查不到 ≠ 失败**：返回 null 或这一跳抛错 → 状态一个字不改（与 MV V46-④ 同一口径）；
  ///  · 未到终态不改口：`queued/running` 就说「正在办」，不编进度；
  ///  · 一次定性：到了终态就摘掉盯梢，同一个任务不许被反复敲（V46-⑦ 同一口径）。
  Future<void> syncJobsOnce() async {
    final watch = _jobWatch;
    if (watch == null || _syncingJobs || _watchedJobs.isEmpty) return;
    _syncingJobs = true;
    final pending = _watchedJobs.toList();
    AgentJobSnapshot? snap;
    String? jobId;
    try {
      for (final id in pending) {
        snap = await watch(id);
        if (snap != null && snap.terminal) {
          jobId = id;
          break;
        }
      }
    } catch (_) {
      snap = null; // 打不通 / 抛错：维持原状，等下一次，绝不凭空宣判。
    } finally {
      _syncingJobs = false;
      _jobPolls++;
      // 问满停手（继续敲服务端不改变任何事实），但**留一条回来的路**：见 `_starveJobWatch`。
      if (_jobPolls >= _jobPollMax) _starveJobWatch();
    }
    if (jobId == null || snap == null) return;
    _applyJobTerminal(jobId, snap);
  }

  /// 终态落地：状态字走 [agentStepTruth]（界面不自己判 ok），回执句子由我们自己改口。
  void _applyJobTerminal(String jobId, AgentJobSnapshot snap) {
    _watchedJobs.remove(jobId);
    if (_watchedJobs.isEmpty) {
      _jobTimer?.cancel();
      _jobTimer = null;
      _stopRevive();
      _jobStarved = false;
    }
    final failed = snap.failed;
    // `online: true` 不是放宽判据：这条读数本身就是刚从服务器取回来的 ——
    // 那一刻它显然连得上，再判成「没连上，没办」就成了自相矛盾。
    final truth = agentStepTruth(
      toolName: kAgentJobToolName,
      ok: !failed,
      serverBacked: agentToolIsServerBacked(kAgentJobToolName, remoteReached: true),
      online: true,
    );
    final code = (snap.errorCode ?? '').trim();
    final msg = agentHuman((snap.errorMessage ?? '').trim());
    final detail = failed ? <String>[if (code.isNotEmpty) code, if (msg.isNotEmpty) msg].join(' · ') : null;
    final id = agentJobStepId(jobId);
    final exists = state.steps.any((s) => s.id == id);
    state = state.copyWith(
      steps: <AgentStep>[
        ...state.steps.map((s) => s.id == id
            ? s.copyWith(
                label: failed ? kAgentJobFailedLabel : kAgentJobDoneLabel,
                state: failed ? AgentStepState.skipped : AgentStepState.done,
                truth: truth,
                detail: detail,
                clearDetail: detail == null,
              )
            : s),
        // 中途被换过装配 / 没有开头那条卡：留痕，不许整条吞掉（与 ToolResultReceived 同一规矩）。
        if (!exists)
          AgentStep(
            id: id,
            label: failed ? kAgentJobFailedLabel : kAgentJobDoneLabel,
            state: failed ? AgentStepState.skipped : AgentStepState.done,
            truth: truth,
            detail: detail,
            toolName: kAgentJobToolName,
          ),
      ],
    );
    _upsertReceipt(
      agentJobReceiptId(jobId),
      failed
          ? agentJobFailedReceipt(code)
          : agentJobDoneReceipt(count: _workCount),
    );
  }

  // ── 用户动作 ────────────────────────────────────────────────────────────

  /// 发一句话给引擎。
  ///
  /// 返回值 = 这句话**真进了引擎**没有。`false` 时调用方（输入区）**必须**把自己框里的字
  /// 留着 —— 真机上按了发送、字没了、屏幕上什么都没发生，是这次判词里"感觉干不了活"的原文。
  ///
  /// [echoUser] = 要不要把这句话作为用户气泡贴上屏。`retryLast()` 传 false：那句话上一轮
  /// 已经在屏幕上了，再贴一条就是同一句话并排两遍。
  Future<bool> send(String text, {bool echoUser = true}) async {
    final t = text.trim();
    if (t.isEmpty || state.busy) return false;
    _nudgeJobWatch(); // 用户开口了 = 他还在等这一批的下文，问满过也该再去问一句真源
    if (echoUser) _push(AgentEntryRole.user, t);
    _lastUserText = t;

    // ── 离线闸（2026-11-28 离线整改 §六.2；2026-12-01 补"抬闸前先敲门"）─────────
    // 离线时智能体**没有任何本地能力**：唯一的出口是服务端那一跳，断网 100% 失败。
    // 不进引擎 = 省掉一次注定失败的往返、以及一张凭空点绿的卡；
    // 不吞字 = 原话留在 lastFailedText + 输入框里；给出路 = 「重试」这颗钮 + 那张离线卡。
    //
    // 但闸门读的是**上一次流量的结果**，不是此刻的实况：服务端活过来之后，如果没人再发请求，
    // 它一路都是"连不上"，于是这句话会变成谎报，而且这条闸恰好把唯一能翻回在线的请求也拦了
    // （真机小米13：`ss -tn` 还在 ESTAB、`/healthz` 还 ok，屏上却一路「此刻连不上」）。
    // 所以抬闸之前先花一发真请求问一句真源 —— 通不通仍由真源说，这里不自己判。
    if (!_online()) {
      await _recheckConnectivity();
    }
    if (!_online()) {
      _push(AgentEntryRole.notice, kAgentOfflineKeptDraft);
      state = state.copyWith(
        offline: true,
        offlineServerUrl: baseUrl,
        lastFailedText: t,
        sending: false,
        phase: AgentPhase.idle,
        clearDraft: true,
        clearThinkingClock: true,
        clearActivity: true,
      );
      return false;
    }

    _workStarted = false;
    _workCount = null;
    _ticketPending = false;
    // 起表：从这一秒起到第一个字回来之间，屏幕上必须有个**在动**的东西（转的图标 + 走字的秒数）。
    // 三个静止的点之所以像"卡死"，不是因为没内容，是因为没有任何证据表明它还活着。
    final clock = Stopwatch()..start();
    state = state.copyWith(
      entries: state.entries,
      sending: true,
      phase: AgentPhase.thinking,
      clearError: true,
      clearDraft: true,
      thinkingClock: clock,
      activityLabel: '助手在想…',
      // 真发出去了，就不再欠用户一张离线卡；上一轮留下的"等重试"标记也一并收掉。
      offline: false,
      clearOfflineServerUrl: true,
      clearLastFailedText: true,
    );
    try {
      await _session.send(t);
    } catch (_) {
      // 这句原话留着：这颗钮点下去还得能把**同一句**再发一次。
      _fail('没发出去，检查一下网络再试一次', keepText: t);
    } finally {
      if (state.sending) {
        state = state.copyWith(sending: false, phase: AgentPhase.idle);
      }
    }
    return true;
  }

  /// 「重试」= 把刚才那句**原样**再发一次（不是重开一页、不是清空重来、更不是换个说法）。
  ///
  /// 这颗钮永远点得动：连不上时它会把这一屏的实情再说一遍（并顺手清掉已经过时的离线标记），
  /// 而不是灰在屏幕上等用户去杀进程。
  Future<void> retryLast() async {
    final t = (state.lastFailedText ?? _lastUserText ?? '').trim();
    if (t.isEmpty) {
      // 手上没有可重发的原话（例如一进来就断网）。点它至少要如实回一句现在是什么状态 ——
      // 一句"点了没反应"的钮，和一颗灰掉的钮一样是死路。
      final up = _online();
      _push(
        AgentEntryRole.notice,
        agentStatusHeadline(ok: up, unverified: false, serverUrl: baseUrl),
      );
      if (up) state = state.copyWith(offline: false, clearOfflineServerUrl: true);
      return;
    }
    await send(t, echoUser: false);
  }


  /// 选项作答：本地立刻回显（不等网络），再落服务端。
  Future<void> selectOption(int qIdx, int optionIdx, {bool silent = false}) async {
    if (state.askLocked) return;
    _nudgeJobWatch();
    state = state.copyWith(
      answers: <int, int>{...state.answers, qIdx: optionIdx},
      skipped: state.skipped.difference({qIdx}),
      phase: AgentPhase.awaitingAnswer,
    );
    _rebuildBrief();
    try {
      await _session.answer(qIdx, optionIdx);
    } catch (_) {
      _fail('这一题没记上，再点一次就好');
    }
  }

  /// 跳过 = 按推荐答案填（方案 §1.4 标准档同款语义），界面上要说清"用推荐的"。
  Future<void> skipQuestion(int qIdx) async {
    if (state.askLocked) return;
    _nudgeJobWatch();
    state = state.copyWith(
      skipped: <int>{...state.skipped, qIdx},
      phase: AgentPhase.awaitingAnswer,
    );
    _rebuildBrief();
    try {
      await _session.skipQuestion(qIdx);
    } catch (_) {
      _fail('跳过没生效，再点一次就好');
    }
  }

  /// 简报卡上唯一一次总确认（拍板权在人：按钮文案永远是"待你确认"这一侧）。
  ///
  /// 方案 D-2 把"出曲前"的总确认定成**一次**，方案 §6.5 又要求"派单永远走票"：这里就是
  /// 那"一次"。按下它 = 人已经拍板，宿主于是拿到一次性授权，草稿直接换票开工，
  /// 不再要用户点第二遍（真机上用户点完这颗钮之后，屏幕上就再没有任何可点的东西了）。
  ///
  /// 收尾那句话**必须对得上服务端真做了什么**，三种可能各说各的实话：
  ///  · 服务端建出了任务 → 说「已排队」；
  ///  · 只换出一张待点的票 → 说「还差你点一下」，并把那颗钮留在屏幕上；
  ///  · 什么都没换出来 → 说「这次没真的开工」，**并且这颗钮还得能再按**。
  ///    旧代码在这里一律写 `confirmed: true`，于是"活没开始"和"已经办完"在屏幕上长得一样，
  ///    用户连重试的入口都没有 —— 那条断头路的最后一米就是这一步。
  Future<void> confirmBrief() async {
    final gate = state.confirmGate;
    if (!gate.enabled || state.busy) return;
    _nudgeJobWatch(); // 用户又来拍一次板 = 还在等这一批，问满过就再起一轮
    // 离线时这颗钮点下去**办不成任何事**（出票、派单全在服务端）。那就明说没发出去，
    // 并且不许把"拍过板"这件事偷偷记下来 —— 否则恢复在线后那一趟会拿着一次
    // 用户根本没真正按成的授权直接开工。
    // 与 `send()` 同一套：**抬闸前先敲一次门**（判据是旧读数，服务端活过来这件事它自己不知道）。
    if (!_online()) {
      await _recheckConnectivity();
    }
    if (!_online()) {
      _push(AgentEntryRole.notice, kAgentOfflineKeptDraft);
      state = state.copyWith(
        offline: true,
        offlineServerUrl: baseUrl,
        confirming: false,
        phase: AgentPhase.idle,
      );
      return;
    }
    // 「会话」与「拍板授权」是两件事：宿主实现了才认，没实现就当没这个能力
    // （测试里的假会话、以及灰度没接线的会话都走这条 —— 缺能力必须退化成"再点一次"，
    //   而不是把用户困在一张点了没反应的卡上）。
    final session = _session;
    if (session is AgentBriefApproval) {
      (session as AgentBriefApproval).grantBriefApproval();
    }
    _workStarted = false;
    _workCount = null;
    _ticketPending = false;
    state = state.copyWith(
      confirming: true,
      phase: AgentPhase.awaitingConfirm,
      clearError: true,
    );
    _push(AgentEntryRole.user, kAgentConfirmUtterance);
    try {
      await _session.send(kAgentConfirmUtterance);
      final started = _workStarted;
      final ticketed = _ticketPending || (state.ticket?.pending ?? false);
      state = state.copyWith(
        confirming: false,
        confirmed: started || ticketed,
        phase: AgentPhase.idle,
        askLocked: started,
      );
      // 这一次真交上去了（建出任务或长出票）⇒ 上一回"没交上去"那条常驻卡就过期了：
      // 撤掉它，否则屏上会并排挂着"没交上去"与"已排队"两句自相矛盾的话。
      if (started || ticketed) _clearBriefDispatchFailure();
      // 这句也是**我们自己的回执**：用 job 编号做键落，终态到来时 `_upsertReceipt` 才改得动它。
      // 真机上正是这一句在 job 已经 `failed` 之后还挂着「做好我会在这里放出来」（V60 的现场）。
      final receiptJobId = started ? (state.ticket?.jobId ?? '').trim() : '';
      _upsertReceipt(
        started && receiptJobId.isNotEmpty
            ? agentJobReceiptId(receiptJobId)
            : 'e${_entrySeq++}',
        // 这句是"人拍过板 + 服务端真建出了任务"才配说的；条数用服务端回带的那个，
        // 不用模型草稿里的（简报卡念 3 首、模型念 1 条那种自相矛盾就是这么来的）。
        started
            ? (_workCount == null
                ? '已按你确认的这份交给后台排队，做好我会在这里放出来'
                : '已按你确认的这份交给后台排队，出 $_workCount 条候选，做好我会在这里放出来')
            : (ticketed
                ? '还差你一下：按上面那张票点「就按这张票办」，我立刻开工。'
                : '这次没真的开工：我这边没拿到可以做活的清单。你再点一次上面那颗钮，或直接说一句「照刚才那版开始做」。'),
      );
    } catch (_) {
      state = state.copyWith(confirming: false, phase: AgentPhase.idle);
      // 这一跳抛了 = **用户拍过板的那一步没递出去**。以前这里只留一条 error 行就完事：
      // 网络瞬断那一下，屏上连"我按过开始做"这个痕迹都没有（真机 71/72/73 那屏什么都没有
      // 的三条成因之一）。现在按 job 那张卡的同一套做法留两条痕：
      //  · 一张**常驻**步骤卡（收起态就在屏上，见 `AgentStepFlow` 的常驻位）；
      //  · 一条按固定 id 落的回执 —— 后来真源到了，`_upsertReceipt` 改的是同一条。
      // 状态字仍走 `agent_offline_copy` 那六档：判据说连不上 ⇒ 没连上，没办；
      // 判据说在线却没办成 ⇒ 没办成。端侧不自己造"看起来在线"，也不拿异常猜断网。
      _recordBriefDispatchFailure();
      // `keepText` 不能省：这句原话留着，「重试」点下去重发的就是**同一次确认**，
      // 不许把用户已经打过的字吞掉（离线不许吞输入，今天定过）。
      _fail('这份没交上去，检查网络后点「重新提交」', keepText: kAgentConfirmUtterance);
    }
  }

  /// 派单那一跳失败后留下的那条**常驻**痕迹（步骤卡 + 可改口的回执）。
  ///
  /// 用固定 id（不按时间戳）：同一次拍板反复失败只会有这一条，改口而不是堆叠。
  void _recordBriefDispatchFailure() {
    final up = _online();
    final step = AgentStep(
      id: kAgentBriefDispatchStepId,
      label: kAgentBriefDispatchLabel,
      state: AgentStepState.skipped,
      truth: agentStepTruthNeverReached(online: up),
      toolName: kAgentDispatchToolName,
    );
    final i = state.steps.indexWhere((s) => s.id == kAgentBriefDispatchStepId);
    final next = <AgentStep>[...state.steps];
    if (i < 0) {
      next.add(step);
    } else {
      next[i] = step;
    }
    state = state.copyWith(steps: next);
    _upsertReceipt(
      kAgentBriefDispatchReceiptId,
      agentBriefDispatchReceipt(online: up),
    );
  }

  /// 后来这一次真交上去了 ⇒ 撤掉那条"没交上去"（它是上一回的真相，不是这一次的）。
  void _clearBriefDispatchFailure() {
    if (!state.steps.any((s) => s.id == kAgentBriefDispatchStepId) &&
        !state.entries.any((e) => e.id == kAgentBriefDispatchReceiptId)) {
      return;
    }
    state = state.copyWith(
      steps: state.steps.where((s) => s.id != kAgentBriefDispatchStepId).toList(),
      entries: state.entries.where((e) => e.id != kAgentBriefDispatchReceiptId).toList(),
    );
  }

  Future<void> confirmTicket(String id) => _runTicket(id, true);
  Future<void> denyTicket(String id) => _runTicket(id, false);

  Future<void> _runTicket(String id, bool yes) async {
    _nudgeJobWatch();
    final g = _tickets;
    if (g == null) {
      // 票面通道没接上 = 这颗钮按下去**什么都不发生**。那正是"用户点完了所有能点的、
      // 活却没开始"的另一半成因：宁可明说这条路没接上并给出去向，也绝不静默吞掉用户的点选。
      _fail('确认的通道没接上，这颗钮我这边点不动；回标准创作流程点「开始做」可以照常出歌。');
      _push(AgentEntryRole.notice, '确认的通道没接上，这一步我这边点不动。');
      return;
    }
    final t = state.ticket;
    state = state.copyWith(
      ticket: t == null
          ? null
          : AgentTicketInfo(
              id: t.id,
              actionLabel: t.actionLabel,
              diff: t.diff,
              credits: t.credits,
              minutes: t.minutes,
              status: t.status,
              busy: true,
            ),
    );
    try {
      if (yes) {
        _workStarted = false;
        _workCount = null;
        await g.confirm(id);
        // 「真开工」的凭据是宿主在网关里发回来的 [TicketSettled] 事件；
        // 这里不替服务端宣布开工，也不许因为"用户点了"就写"已经开始做"。
        _push(AgentEntryRole.notice, _workStarted
            ? '已按你的确认交给后台去做：${_workCount == null ? '正在排队' : '$_workCount 条候选正在排队'}，好了我会放在这里等你听。'
            : '这张票我已经交给后台，这一步按你说的办了。');
        if (!_workStarted) {
          state = state.copyWith(
            ticket: AgentTicketInfo(id: id, actionLabel: '', status: 'confirmed'),
          );
        }
      } else {
        await g.deny(id);
        _push(AgentEntryRole.notice, '已按你的意思撤掉这一步');
        state = state.copyWith(
          ticket: AgentTicketInfo(id: id, actionLabel: '', status: 'denied'),
        );
      }
    } catch (_) {
      _fail('这一步没处理成，可以重试');
    }
  }

  /// 集成方告诉界面当前是对话模式还是本地兜底模式（不外泄实现名）。
  void setMode(String? mode) {
    state = state.copyWith(mode: mode);
  }

  // ── 引擎事件 → 状态 ─────────────────────────────────────────────────────

  /// 集成热点：引擎事件形状若有出入，只改这个函数。
  void _onEvent(AgentEvent e) {
    switch (e) {
      case TurnStarted():
        // 上一轮还挂在 running 的卡：**没等到结果就是没等到结果**。
        //
        // 这里原来那四行把 `running` 直接提成 `done`（= 状态字「办好了」），旧卡又不清屏 ——
        // 老板那句「顶部那堆不知所谓」和断网那一屏并排的绿卡，根就在这一处：
        // 我们替一个从没回过话的步骤宣布了"办成"。现在它说真话：没等到结果，标 skipped + failed。
        state = state.copyWith(
          phase: AgentPhase.thinking,
          sending: true,
          clearDraft: true,
          clearError: true,
          steps: <AgentStep>[
            // 唯一例外是任务回执卡（`agent-job:` 打头）：它背后有一行**真任务**，
            // 用户又打一句话不构成"它没等到结果" —— 那张卡由 `syncJobsOnce` 拿真源定性，
            // 在这里顺手判它「没办成」就是我们自己在演失败（V60-⑦ 钉的就是这一条）。
            ...state.steps.map((s) => s.state == AgentStepState.running &&
                    !s.id.startsWith('agent-job:')
                ? s.copyWith(
                    state: AgentStepState.skipped,
                    truth: AgentStepTruth.failed,
                    detail: '没等到结果',
                  )
                : s),
          ],
        );

      case AssistantTextDelta(:final text):
        final d = (state.draft ?? const AgentTurnDraft()).withDelta(text);
        state = state.copyWith(
          draft: d,
          phase: AgentPhase.thinking,
          // 第一个字已经回来了，进行中那一行从"在想"改成"在说"（计时条继续走，不许停）。
          activityLabel: '助手正在说…',
        );

      case AssistantTextFinal(:final text):
        // 定稿 = **覆盖**草稿（见 [AssistantTextFinal] 的成因）。空定稿不覆盖：
        // 宁可能保留已经流出去的字，也不把它抹成空白装作没说过。
        final t = text.trim();
        if (t.isEmpty) break;
        state = state.copyWith(
          draft: AgentTurnDraft(
            content: text,
            reasoning: state.draft?.reasoning,
            toolCalls: state.draft?.toolCalls ?? const <AgentToolCall>[],
          ),
          phase: AgentPhase.thinking,
        );

      case AssistantActivity(:final label):
        final l = label.trim();
        if (l.isEmpty) break;
        state = state.copyWith(activityLabel: agentHuman(l));

      case ToolCallRequested(:final call):
        final step = AgentStep(
          id: call.id.isEmpty ? 'step_${state.steps.length}' : call.id,
          // 引擎带来的 activityLabel 优先（它与工具本体写在一起，改工具只会改那一处）；
          // 界面这张对照表只兜"会话自己造出来的步骤"与测试里的假会话。
          label: (call.label?.trim().isNotEmpty ?? false)
              ? agentHuman(call.label!)
              : agentHumanToolLabel(call.name),
          state: AgentStepState.running,
          // 进行中这一档是**唯一**允许在结果回来之前就显示的状态字（'正在办'）：
          // 它说的是"我们确实把这一跳发出去了"，不是"它办成了"。
          truth: AgentStepTruth.working,
          toolName: call.name,
        );
        state = state.copyWith(
          steps: <AgentStep>[...state.steps, step],
          draft: (state.draft ?? const AgentTurnDraft()).withTool(call),
          phase: AgentPhase.thinking,
          // 顶部那一行跟着换成"这一步在办什么"（引擎给的人话），不是笼统的"在想"。
          activityLabel: step.label,
        );

      case ToolResultReceived(
            :final toolCallId,
            :final ok,
            :final summary,
            :final skipped,
            :final label,
            :final toolName,
            :final serverBacked,
          ):
        // 状态字先由**真相**决定，再倒推界面状态 —— 旧写法是 `ok ? done : skipped`，
        // 既不看连通性也不看服务器背书，于是本机翻出一段文字也亮绿灯（真机那张「办好了」）。
        final known = state.steps.any((s) => s.id == toolCallId);
        var name = (toolName ?? '').trim();
        if (name.isEmpty) {
          for (final s in state.steps) {
            if (s.id == toolCallId && s.toolName.isNotEmpty) {
              name = s.toolName;
              break;
            }
          }
        }
        // `serverBacked` 由防腐层填，但界面这边**不指望它**：判据方向是自证，不是默认清白
        // —— 名字落在 `kAgentLocalOnlyTools`（`load_skill`：读 APK 内置手册，一个字节不出网）
        // 的这一步，就算事件里写着 serverBacked=true 也不给它服务器背书。
        // 少这一层，防腐层哪天漏填一个参数，那张绿卡就又回来了。
        final online = _online();
        final truth = agentStepTruth(
          toolName: name,
          ok: ok && !skipped,
          serverBacked:
              serverBacked && agentToolIsServerBacked(name, remoteReached: online),
          online: online,
        );
        final stepState = switch (truth) {
          AgentStepTruth.serverDone => AgentStepState.done,
          AgentStepTruth.working => AgentStepState.running,
          _ => AgentStepState.skipped,
        };
        final openLabel = known
            ? state.steps.firstWhere((s) => s.id == toolCallId).label
            : ((label?.trim().isNotEmpty ?? false)
                ? agentHuman(label!)
                : '助手试了一步，没走通');
        final detail = _agentResultDetail(summary, openLabel);
        state = state.copyWith(
          steps: <AgentStep>[
            ...state.steps.map((s) => s.id == toolCallId
                ? s.copyWith(
                    state: stepState,
                    truth: truth,
                    detail: detail,
                    clearDetail: detail == null,
                    toolName: name.isEmpty ? null : name,
                  )
                : s),
            // 没有开头却有结果 = 引擎确实试过了这一步，界面必须留痕，不许整条吞掉。
            if (!known)
              AgentStep(
                id: toolCallId,
                label: openLabel,
                state: stepState,
                detail: detail,
                truth: truth,
                toolName: name,
              ),
          ],
        );
        if (skipped && ok) {
          _push(AgentEntryRole.notice, '有一步先放着没做，不影响继续往下');
        } else if (!ok) {
          _push(AgentEntryRole.notice, '有一步没办成，我换个说法再试');
        }

      case StepManualLoaded(
            :final toolCallId,
            :final skillName,
            :final deduped,
            :final source,
            :final remote,
          ):
        // 「我翻出这套做法」→ 点名是哪一份、干什么用。说不出来路的一张卡就是老板那句「不知所谓」。
        final step = _stepById(toolCallId);
        if (step == null) break;
        // ── 「（第 N 份）」这个数：只数**真拿到正文、真进了模型上下文**的那些手册 ──────────────
        // 真机 K40 帧 `tmp/evidence/k40-0d96851/crops/I1-2.png` 上念的是
        // 「这份服务端给的做法刚才已翻过（第 3 份）」，而那一轮真取到正文的手册**只有两份**：
        // 第三份正是同屏那张 `body` 为空、右侧念「没办成」的降级卡（`crops/F4-1.png`）。
        // 旧写法拿"当前步骤流里长着我产的那几句的卡"当份数（`_looksLikeUnnamedManualCard`），
        // 于是它数的是**趟次与卡片**，不是手册：去重命中那一趟（一个字节都没新取）也占一个号，
        // 同一份被翻两次也多出一个号 —— 屏上给用户数了一个不存在的东西。
        //
        // 今天占不占号只认两件事实，谁都不许按名字猜：
        //  · `manualFetched`（= 工具那条成功分支，`deduped == false`，正文真回填进了模型上下文）
        //    ⇒ **才配占号**；正文取用失败/取回空的那趟发不出这条事件 ⇒ 不占号，
        //      也不许把后面的号顶上去（判词①：先一次 body 空、再两次成功 ⇒ 那两张是 1、2）；
        //  · 号码按 [AgentStep.manualName] **分配**（一份手册一个号，`putIfAbsent` 的形状）：
        //    同一份先失败后成功只占**一个**号（判词②），同一份被翻两次也还是那一个号，
        //    去重命中那一趟**复用**这个名字已有的号、不新占（判词③，就是真机那条「第 3 份」）。
        // 内置点名表里那三份点得出中文名，本来就不靠序号分辨 ⇒ 不参与份数（`null`）。
        // 数的是**这份会话**（步骤流跨回合不清屏），所以序号那句不许写"这一轮"（见上面函数注释）。
        final manual = skillName.trim();
        final named = _kAgentBuiltinManuals.containsKey(manual);
        final taken = <String, int>{}; // 名字 → 已占下的号（只有真取到正文的那些才有）
        for (final s in state.steps) {
          final n = s.manualName, o = s.manualOrdinal;
          if (n == null || o == null || !s.manualFetched) continue;
          taken.putIfAbsent(n, () => o);
        }
        final int? unnamed;
        if (named || manual.isEmpty) {
          unnamed = null;
        } else if (deduped) {
          // 去重命中：这一趟没取新东西，只许复用那份的号；这份会话里它没占过号就不凭空给一个。
          unnamed = taken[manual];
        } else {
          unnamed = taken[manual] ?? taken.length + 1;
        }
        final card = agentManualCardText(skillName,
            deduped: deduped, source: source, unnamedOrdinal: unnamed);
        state = state.copyWith(
          steps: <AgentStep>[
            ...state.steps.map((s) => s.id == toolCallId
                ? s.copyWith(
                    label: agentHuman(card.label),
                    detail: agentHuman(card.detail),
                    // 这一趟**真把正文取进上下文**了才 `manualFetched: true`（`deduped == false`
                    // 就是工具那条成功分支的形状）；份数只认这一个事实。
                    manualName: manual.isEmpty ? null : manual,
                    manualFetched: !deduped,
                    manualOrdinal: unnamed,
                    // 右侧那几个字（状态字）**不再硬写** `localOnly`（2026-12-02，lead 拍板）。
                    // 上一手把卡面改成「翻出一份服务端给的做法」之后，这里还钉着
                    // 「本机自带，没问过服务器」—— 同一张卡两句话互相打脸（真机 K40 帧
                    // `tmp/evidence/k40-labels/crops/AO0-1.png` 右侧就是那几个字）。
                    // 判据只认"这一趟真为这份手册打过 `GET /v1/agent/skills/:name` 没有"
                    // （`remote`，工具那一侧的事实），三档都在既有六档之内：见
                    // `engine/agent_offline_copy.dart:agentManualStepTruth`。
                    // 内置那三份照旧走 `localOnly`（`test/agent_offline_screen_test.dart:425-428` 钉着），
                    // 下发那份命中缓存时既不演「服务器已回话」也不说「本机自带」—— 不给状态字。
                    truth: agentManualStepTruth(remoteFetched: remote, source: source),
                  )
                : s),
          ],
        );

      case NeedsUserAnswer(:final questions, :final lead):
        applyQuestions(questions, lead: lead);

      case TurnFinished(
            :final reply,
            :final mode,
            :final notice,
            :final transportFailed,
            :final transportCode,
          ):
        // 只有**真没连上**才换成离线那一屏；护栏 / 内容被拦 / 灰度没开各有各的实话。
        //
        // 再分一档（2026-11-29，lead 拍板）：**端侧自伤码**（`STREAM_SILENT` / `STREAM_INCOMPLETE`
        // / `STREAM_MISSING` —— 连上了、200 也拿到了，是我们没接住响应）不点亮离线卡。
        // 那一档念「连不上服务器，智能体这会儿干不了活」是谎报 —— 与今天刚拆掉的
        // "超时被当断网"同一类错。判据用 `kAgentSelfInflictedCodes` 这份名单（与传输层
        // 的重试闸门同源），不拿 code 字符串现编一堆 if。屏上留：真空收口那句实话
        // （[kAgentNoResultReply]，锅在我们）+  composer 那颗用户主动点的「重试」
        // （`lastFailedText` 留住原话，`_SendButton` 据此翻成重试）。
        final selfInflicted =
            transportFailed && kAgentSelfInflictedCodes.contains(transportCode);
        final hardOffline = transportFailed && !selfInflicted;
        final text = (reply ?? state.draft?.content ?? '').trim();
        // 题已经挂在用户眼前 = 这一轮在等人，不是在等模型：那时沉默是正当的，
        // 不许在旁边补一句"没拿到结果"把提问卡说成失败（用户会以为答了也没用）。
        final awaitingUser = state.questions.isNotEmpty && !state.questionsAnswered;
        // 判据只看一件事：**这一轮到底有没有拿到正文**。
        //
        // 这里原来还有一支「像不像自我介绍」：正文命中 [agentLooksLikeSelfIntro] 且本轮没有
        // `serverDone` 的步骤、也没有票，就把整段换成 [kAgentNoResultReply]。方向用反了 ——
        // **这一步没有工具卡 ≠ 没有服务器背书：这段正文本身就是服务器回的**（`done` 已收到、
        // 逐字打完）。而本仓库里根本没有本地 transport（`lib/` 下只有一个
        // `implements AgentTransport`，就是打 `/v1/agent/llm` 的那个），所以"模型自我介绍"
        // 只可能来自服务器：那一支的实际效果是**审查掉模型的开场白**。
        // 真机现场（小米13 2026-11-28 22:36）：`ok deltas=40 chars=141` +
        // `turn stop=AgentStopReason.completed projected_ok=true text_chars=141`，
        // 屏幕上出现的却是那句"没拿到结果"。要开场白别那么客套，去改 `src/server/prompts/*`。
        //
        // 留下的只有**真空收口**这一支：trim 后零字 = 我们确实没拿到东西，必须说话（旧写法是
        // "非空才贴"，于是整屏什么都不出现 = 老板那句「跟卡死了一样」），而且锅在我们这边。
        if (text.isEmpty) {
          // **连着重复合并**：传输失败的一轮会来**两条** TurnFinished（引擎收尾那条 +
          // 防腐层的降级补发），两条都是零正文时这句会被贴两遍 —— 第二遍没有任何新信息，
          // 并排两条一样的气泡正是"念两遍"那一族。屏上已有这句时不再重复。
          final alreadySaid = state.entries.isNotEmpty &&
              state.entries.last.role == AgentEntryRole.assistant &&
              state.entries.last.text == kAgentNoResultReply;
          if (!awaitingUser && !alreadySaid) {
            _push(AgentEntryRole.assistant, kAgentNoResultReply);
          }
        } else {
          _push(AgentEntryRole.assistant, agentHuman(text));
        }
        if (notice != null && notice.trim().isNotEmpty) {
          _push(AgentEntryRole.notice, agentHuman(notice));
        }
        state = state.copyWith(
          sending: false,
          clearDraft: true,
          clearThinkingClock: true,
          clearActivity: true,
          phase: state.questions.isNotEmpty && !state.questionsAnswered
              ? AgentPhase.awaitingAnswer
              : AgentPhase.idle,
          mode: mode == null
              ? null
              : (mode == 'rule' ? '基础模式' : 'AI 对话'),
          // 只有**真没连上**（hardOffline）才换成离线那一屏；自伤码那一档不亮离线卡，
          // 但**原话照旧留**给「重试」—— 锅在我们这边，出路也得在。
          offline: hardOffline ? true : null,
          offlineServerUrl: hardOffline ? baseUrl : null,
          // 原话留着：那颗「重试」点下去要重发的就是用户刚才那一句。
          lastFailedText: transportFailed ? _lastUserText : null,
        );

      case TicketIssued(:final ticket, :final startedWork):
        // 票挂上界面：简报卡里会长出「就按这张票办」那颗钮（AgentBriefCard → AgentTicketFace）。
        _ticketPending = ticket.pending && !startedWork;
        state = state.copyWith(
          ticket: ticket,
          phase: ticket.pending && !startedWork
              ? AgentPhase.awaitingConfirm
              : state.phase,
        );
        if (ticket.pending && !startedWork && !state.confirming) {
          _push(AgentEntryRole.notice,
              '这条我先写成了一张票，按上面那颗「就按这张票办」点下去我才开工。');
        }

      case TicketSettled(:final ticketId, :final jobId, :final count, :final sec, :final reply):
        _ticketPending = false;
        if (jobId != null && jobId.isNotEmpty) {
          _workStarted = true;
          _workCount = count;
        }
        // 这条是我们自己的回执（不是服务器的话），所以它**必须**能被后来的真源改口 ——
        // 用固定 id 落，终态到来时 `_upsertReceipt` 才能改这一条而不是再贴一条。
        // 真机上它就是被 `_push` 贴成一去不回的历史，才停在「正在排队」两分钟。
        //
        // 2026-11-29 `.ag7` 真机：这里原来还套着一层 `if (!state.confirming)`，理由是
        // "拍板那一趟收尾时会自己写这句，别写两遍"。它把另一半现场吞了 —— 派单那一跳要是
        // **永远不返回**（网络挂着不动），`confirming` 一直为真，这条就被**整条丢掉**，
        // 而丢掉之后没有任何补救路径：屏上从来没有过这条卡，也就没有任何东西可被改口。
        // 键是 job 编号，重复写 = 改口而不是贴两条，那层"防重复"本来就是多余的防御 ——
        // 于是这里**照写不误**，服务端建出了任务，界面上就该有一条以它为凭据的卡。
        _upsertReceipt(
          jobId != null && jobId.isNotEmpty
              ? agentJobReceiptId(jobId)
              : 'e${_entrySeq++}',
          jobId != null && jobId.isNotEmpty
              ? '已经开始做了：${count == null ? '正在排队' : '$count 条候选正在排队'}，好了我会放在这里等你听。'
              : ((reply?.trim().isNotEmpty ?? false)
                  ? agentHuman(reply!)
                  : '这一步已经按你确认的办好了。'),
        );
        // 服务端真建出了任务 = 从此有人负责把它盯到终态（见 `syncJobsOnce` 的成因）。
        if (jobId != null && jobId.isNotEmpty) _trackJob(jobId, count: count);
        // 票收成"已办成"并留下任务编号 —— 刻意**不带** clearTicket：
        // copyWith 里 `clearTicket ? null : …` 会把手上这份覆盖掉（票面一闪就没的那种 bug）。
        state = state.copyWith(
          ticket: AgentTicketInfo(
            id: ticketId,
            actionLabel: '',
            status: 'succeeded',
            jobId: jobId,
            count: count,
            sec: sec,
          ),
          phase: AgentPhase.idle,
        );

      case BudgetExceeded(:final reason, :final wayOut):
        final r = agentHuman(reason ?? '这一轮想得有点多了');
        final w = agentHuman(wayOut ?? '你可以把要求说短一点，或者让我分两步做');
        _push(AgentEntryRole.notice, '$r · $w');
        state = state.copyWith(
          error: '$r · $w',
          sending: false,
          phase: AgentPhase.idle,
          clearDraft: true,
          clearThinkingClock: true,
          clearActivity: true,
        );
    }
  }

  /// 会话层把澄清题推给界面（**正式入口**）：三题与聊天同屏，
  /// 题量夹到 askBudget（伴创 3、板块小助手 0 —— 封顶形态不问）。
  void applyQuestions(List<dynamic> raw, {String? lead}) {
    if (_askBudget <= 0) {
      state = state.copyWith(
        questions: const [],
        answers: const {},
        skipped: const <int>{},
        clearAskLead: true,
      );
      return;
    }
    final list = <AgentAskQuestion>[];
    for (var i = 0; i < raw.length && list.length < _askBudget; i++) {
      final m = raw[i];
      if (m is! Map) continue;
      final q = AgentAskQuestion.fromMap(m, fallbackIdx: i);
      if (q.options.isEmpty || q.options.length > 4) continue; // 契约 v1：每题 2–4 项
      list.add(q);
    }
    if (list.isEmpty) return;
    state = state.copyWith(
      questions: list,
      askLead: lead == null ? null : agentHuman(lead),
      phase: AgentPhase.awaitingAnswer,
      askLocked: false,
    );
    _rebuildBrief();
  }

  /// 简报 = 选项自带的 set 载荷 + 默认值（不问 BPM/时长/候选数，方案 §6.1）。
  void _rebuildBrief() {
    final mood = <String>{};
    final genre = <String>{};
    final craft = <String>{};
    final who = <String>{};
    int? bpm;
    int? sec;
    int? count;
    String? vocal;

    for (final q in state.questions) {
      final idx = state.answers[q.qIdx];
      if (idx == null) continue;
      final opt = q.optionAt(idx);
      if (opt == null) continue;
      final set = opt.set;
      void addAll(Object? v, void Function(String) to) {
        if (v is List) {
          for (final e in v) {
            final s = '$e'.trim();
            if (s.isNotEmpty) to(s);
          }
        } else if (v is String && v.trim().isNotEmpty) {
          to(v.trim());
        }
      }

      addAll(set['mood_add'] ?? set['mood'], (s) {
        final zh = _zhTag(s);
        if (zh != null) mood.add(zh);
      });
      addAll(set['genre_add'], (s) {
        final zh = _zhTag(s);
        if (zh != null) genre.add(zh);
      });
      addAll(set['tags_add'], (s) {
        final zh = _zhTag(s);
        if (zh == null) return;
        // 性别/唱法类词不进"曲风"，钉死 IA review #1「勾女声出男声」那条路径
        // （cap=3 + a 优先导致的静默丢词，UI 侧也绝不把「女声」当流派显示）。
        final wire = (_catalog.wireFor(s) ?? s).toLowerCase();
        if (wire.contains('vocal') ||
            wire.contains('choir') ||
            wire.contains('child')) {
          who.add(zh);
        } else {
          craft.add(zh);
        }
      });
      final v = set['vocal'];
      if (v is String && v.isNotEmpty) vocal = v;
      bpm = _asInt(set['bpm']) ?? bpm;
      sec = _asInt(set['sec']) ?? sec;
      count = _asInt(set['count']) ?? count;
    }

    // 跳过（用推荐答案）的题也要进简报——"待你确认"的东西必须看得见。
    for (final q in state.questions) {
      if (!state.skipped.contains(q.qIdx)) continue;
      final rec = q.recommended;
      if (rec == null) continue;
      for (final e in <String>['mood_add', 'mood']) {
        final raw = rec.set[e];
        if (raw is List) {
          _addTag(raw, mood.add);
        }
      }
      final g = rec.set['genre_add'];
      if (g is List) {
        _addTag(g, genre.add);
      }
      final t = rec.set['tags_add'];
      if (t is List) {
        _addTag(t, (zh) {
          final wire = (_catalog.wireFor(zh) ?? zh).toLowerCase();
          if (wire.contains('vocal') ||
              wire.contains('choir') ||
              wire.contains('child')) {
            who.add(zh);
          } else {
            craft.add(zh);
          }
        });
      }
      final rv = rec.set['vocal'];
      if (rv is String && rv.isNotEmpty) vocal = rv;
      bpm = _asInt(rec.set['bpm']) ?? bpm;
      sec = _asInt(rec.set['sec']) ?? sec;
      count = _asInt(rec.set['count']) ?? count;
    }

    // 条数以**服务端回带的权威值**为准；没出过票才回落平台默认 3
    // （= 服务端 config.gen.count_default，两边同一个真源）。真机上这里显示 3、
    // 模型草稿说「候选条数：1 条」，就是因为两边各自取了自己的默认值。
    final n = state.ticket?.count ?? count ?? 3;
    final rows = <AgentBriefRow>[
      if (mood.isNotEmpty) AgentBriefRow('情绪基调', mood.join(' / ')),
      if (who.isNotEmpty)
        AgentBriefRow('谁来唱', who.join(' / ')),
      if (vocal != null)
        AgentBriefRow('要不要人声', vocal == 'instrumental' ? '纯音乐，不唱' : '有人唱'),
      if (genre.isNotEmpty) AgentBriefRow('曲风', genre.join(' / ')),
      if (craft.isNotEmpty) AgentBriefRow('质感说法', craft.join(' / ')),
      if (bpm != null) AgentBriefRow('快慢', '$bpm'),
      if (sec != null) AgentBriefRow('时长', '$sec 秒左右'),
      AgentBriefRow('出几首', '$n 首挑着听'),
      ...state.briefRows.where((r) => r.label == '助手补充'),
    ];
    final head = <String>[
      if (mood.isNotEmpty) mood.first,
      if (genre.isNotEmpty) genre.first,
      if (sec != null) '${sec}s',
      '$n 首',
    ].join(' · ');
    state = state.copyWith(
      briefRows: rows,
      briefHeadline: head,
    );
  }

  /// 助手补充说明（例如检索后写回的说明）——集成方可注入，界面上单独一行。
  void setSupplement(String? text) {
    final t = agentHuman(text);
    state = state.copyWith(
      briefRows: <AgentBriefRow>[
        ...state.briefRows.where((r) => r.label != '助手补充'),
        if (t.isNotEmpty) AgentBriefRow('助手补充', t),
      ],
    );
  }

  int? _asInt(Object? v) {
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim());
    return null;
  }

  /// 词 → 中文。**没翻成中文的 tag 一律不上屏**（§6.4「别给英文 tag 裸串」）：
  /// 本地兜底目录只有几百个词，真线上用 `GET /v1/app/config` 的 `style_options`
  /// 全量目录，正常不会丢词。
  String? _zhTag(Object? raw) {
    final s = '${raw ?? ''}'.trim();
    if (s.isEmpty) return null;
    final zh = _catalog.zhFor(s).trim();
    if (zh.isEmpty || RegExp('[A-Za-z]').hasMatch(zh)) return null;
    return zh;
  }

  void _addTag(Iterable<Object?> raw, void Function(String) to) {
    for (final e in raw) {
      final zh = _zhTag(e);
      if (zh != null) to(zh);
    }
  }

  AgentStep? _stepById(String id) {
    for (final s in state.steps) {
      if (s.id == id) return s;
    }
    return null;
  }

  /// 结果行（副标题）= **拿到了什么**，不许复读标题。
  ///
  /// 引擎那条副标题是 `'${activityLabel}，有结果了' / '…，没走通'` 拼出来的
  /// （`engine/agent_runner.dart` 的 AgentToolFinished），于是同一张卡上并排念着
  /// 「我翻出这套做法」+「我翻出这套做法，有结果了」+ 状态字「办好了」—— 三句话同义重复，
  /// 一句都没讲"办的是哪件事、办出了什么"（§四 第 2 条：「有结果了」整类作废）。
  /// 这里只把**纯复读**的那几种收掉；真带了信息的摘要（拿到几条、缺什么）原样留下。
  String? _agentResultDetail(String? summary, String label) {
    final raw = (summary ?? '').trim();
    if (raw.isEmpty) return null;
    final s = agentHuman(raw);
    if (s == label) return null;
    for (final tail in const <String>['，有结果了', '，没走通', '，办完了', '，办好了']) {
      if (s == '$label$tail') return null;
    }
    return s;
  }

  void _push(AgentEntryRole role, String text, {String? id}) {
    final t = text.trim();
    if (t.isEmpty) return;
    state = state.copyWith(
      entries: <AgentChatEntry>[
        ...state.entries,
        AgentChatEntry(id: id ?? 'e${_entrySeq++}', role: role, text: t),
      ],
    );
  }

  /// 写 / 改**我们自己**那一条任务回执（不是服务器的话，也不是模型的话 —— 那两类一个字不改，
  /// 见 `agentLooksLikeSelfIntro` 那份注释与今天的缺陷 B）。
  ///
  /// 为什么必须能改：真机上这条写完就再没人动过 —— 库里那一行 `status=failed` 已经两分钟，
  /// 屏上还挂着「已经交给后台排队，做好我会在这里放出来」。我们自己的句子，
  /// 事实变了就得由我们改成实话；留着进行时才是这次要修的错。
  void _upsertReceipt(String id, String text) {
    final t = text.trim();
    if (t.isEmpty) return;
    final i = state.entries.indexWhere((e) => e.id == id);
    if (i < 0) {
      _push(AgentEntryRole.notice, t, id: id);
      return;
    }
    final next = <AgentChatEntry>[...state.entries];
    next[i] = AgentChatEntry(id: id, role: next[i].role, text: t);
    state = state.copyWith(entries: next);
  }

  void _fail(String msg, {String? keepText}) {
    // 失败态**必须把草稿收掉**：流式说到一半失败时，屏幕上留下的那半截会被读成"这就是答复"。
    // 收掉不是掩饰 —— 同一时刻 error 行与 notice 会照实说"说到一半断了"，那是更准的说法。
    final keep = (keepText ?? '').trim();
    state = state.copyWith(
      error: msg,
      sending: false,
      confirming: false,
      phase: AgentPhase.idle,
      clearDraft: true,
      clearThinkingClock: true,
      clearActivity: true,
      // 这句原话留着 —— 「重试」点下去要重发的就是它，不是让用户重新打一遍。
      lastFailedText: keep.isEmpty ? null : keep,
      clearLastFailedText: keep.isEmpty,
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// 第 4 段 · 接线点（lead 在 root_shell / 创建页第四档里 override 这三个）
// ═══════════════════════════════════════════════════════════════════════════

/// 伴创会话（引擎的 AgentSession 实例）。默认不提供——必须由接线方
/// `agentSessionProvider.overrideWithValue(session)`，这样"关档"和"没接线"
/// 在 UI 上是同一种表现（整页给出路，而不是崩）。
final agentSessionProvider = Provider<AgentSession>((ref) {
  throw UnimplementedError('智能体未接线：请在 root_shell 里 overrideWithValue(AgentSession)');
});

/// 确认票通道（复用统一助手的票面通道即可）。
///
/// 默认从会话自己身上要：宿主装配时若把出票通道接上了，会话就把配套的票面通道一并交出来
/// （`AgentBridgeSession` 实现了 [AgentTicketCapableSession]）。接线方不必再单独 override；
/// 灰度没接上时会话给不出，这里回 null —— 此时那颗钮按下去会**明说**通道没接上，
/// 不会静默什么都不发生（真机上"点完了所有能点的、活却没开始"的另一半成因）。
final agentTicketGatewayProvider = Provider<AgentTicketGateway?>((ref) {
  try {
    final s = ref.watch(agentSessionProvider);
    if (s is AgentTicketCapableSession) return (s as AgentTicketCapableSession).ticketGateway;
  } catch (_) {
    // 智能体整条没接线：与"没有票面通道"是同一种表现（整页给出路，而不是崩）。
  }
  return null;
});
final agentUiProvider =
    StateNotifierProvider<AgentUiController, AgentUiState>((ref) {
  // 连通判据与地址：智能体页原本**根本不读**这两样（离线整改 §一.7）。
  // 判据与顶部那条红横幅同源（root_shell：`netOnline && connectivityProvider`），
  // 两处各判一次就会一个说连不上、另一个照常演"办好了"。
  //
  // 用 `ref.read` 而不是 `ref.watch`：控制器**不该**因为网络抖一下就整份重建
  // （那会把用户已经打出来的聊天流清空）。这颗判据是"每次现取"的，
  // 于是恢复在线之后，那颗「重试」当场就能把原话发出去。
  // 地址读不到（配置那层没接线 / 测试容器）就交空串：离线卡会说「地址还没设」。
  // 这里刻意**不猜**一个地址念给用户 —— 排障时念错地址比念不出地址更坏。
  String serverUrl;
  try {
    serverUrl = ref.read(configProvider).baseUrl;
  } catch (_) {
    serverUrl = '';
  }
  // 冷启动的远程配置**几秒后才落地**（`SessionNotifier.bootstrap()` 里那条 unawaited 的
  // refresh()）。这里以前是 `ref.watch(remoteConfigProvider)` —— 于是配置一落地，
  // Riverpod 把**整个控制器**重建一份，`send()` 刚推上屏的用户气泡连同整片聊天流
  // 一起回到 `const AgentUiState()`：真机小米13 两轮现场都是「第一次发送后整屏回空态、
  // 第二次一切正常」（第二次时配置早已到位，没人再重建控制器）。
  // 判据同 `isOnline` 那条：**控制器不该因为远端回来一份数据就整份重建**。
  // 风格目录按 `ref.read` 起步，晚到的那份用 `ref.listen` **就地换**，聊天流一个字节不动。
  final session = ref.watch(agentSessionProvider);
  // 任务终态这条通道也从会话身上取（与"会话自己带出票面通道"同一套做法，见
  // [agentTicketGatewayProvider]）：装配处挂上了 `GET /v1/jobs/:id`，界面就把派出去的
  // 那一批盯到真终态。挂不上就是 null —— 只留那张卡，绝不拿别的东西凑、也不凭空轮询。
  final jobWatch = session is AgentJobWatchCapableSession
      ? (session as AgentJobWatchCapableSession).jobWatch
      : null;
  final controller = AgentUiController(
    session: session,
    tickets: ref.watch(agentTicketGatewayProvider),
    jobWatch: jobWatch,
    styleCatalog: styleCatalogOfConfig(ref.read(remoteConfigProvider)),
    isOnline: () {
      try {
        return ref.read(sessionProvider).netOnline &&
            ref.read(connectivityProvider);
      } catch (_) {
        // 判据本身没接线（测试容器 / 灰度没装配）：按在线放行，让真请求去撞，
        // 由失败分支说实话 —— 凭空说"连不上"是另一种撒谎。
        return true;
      }
    },
    // 判据说是离线时的当场复核（一次真请求，仍由那颗真源自己翻状态）。
    // 不接这一位，闸口就只认"上一次流量的结果"，服务端活了也出不来（见 `_reachabilityProbe`）。
    reachabilityProbe: () {
      try {
        return ref.read(connectivityProvider.notifier).probeNow();
      } catch (_) {
        return Future<void>.value();
      }
    },
    baseUrl: serverUrl,
  );
  // 真源翻回在线 ⇒ 这张「此刻连不上」的卡当场收掉（它说的是"连不上"，判据已经不说这句话了，
  // 留着就是两处各判一次 —— 顶部横幅下去了、页里还挂着红卡，正是真机那一屏自相矛盾的样子）。
  // 用 `ref.listen` 而不是 `ref.watch`：判据翻转**不许**把控制器整份重建（那会清空聊天流，
  // 2026-11-28 小米13 实锤；`ref.listen` 在 provider 创建期就是干这个的）。
  ref.listen(connectivityProvider, (prev, next) {
    if (prev == false && next) controller.onConnectivityRestored();
  });
  // `ref.listen` 不触发本 provider 重算：只把晚到的风格目录换进控制器手里。
  // 目录只影响出票时的风格词校验（不是屏上呈现），晚几秒到位没有后果；
  // 拿整片聊天流去换一份目录，才是事故本体。
  ref.listen(remoteConfigProvider, (_, next) {
    controller.updateStyleCatalog(styleCatalogOfConfig(next));
  });
  return controller;
});


/// 把 [StateNotifier] 的监听口适配成 Flutter 的 [Listenable]（只此一处，UI 不感知）。
/// `state_notifier` 的 addListener 收的是 `Listener<T>` 并**返回**反注册函数，
/// 所以这里自己记住每个 VoidCallback 对应的反注册句柄。
class _ControllerListenable implements Listenable {
  _ControllerListenable(this._notifier);
  final AgentUiController _notifier;
  final _removers = <VoidCallback, void Function()>{};

  @override
  void addListener(VoidCallback listener) {
    if (_removers.containsKey(listener)) return;
    _removers[listener] =
        _notifier.addListener((_) => listener(), fireImmediately: false);
  }

  @override
  void removeListener(VoidCallback listener) {
    _removers.remove(listener)?.call();
  }
}
