/// 智能体「干不了活」这一侧的全部文案与判定（2026-11-28 离线降级整改）。
///
/// 现场（真机截图，2026-11-28）：顶部红横幅「连不上服务器 http://…:7900，当前可使用本地…」，
/// 底下却并排挂着两张绿卡「我翻出常用的做法 · 办好了」，再底下一句自我介绍
/// 「你好！我是 MusicBox 的创作助手…」，最后是一句「这次我没能给出可用的答复。
/// 你把要求再说具体一点，我重新来一次。」—— 离线了还装作在干活，而且把我们的故障说成
/// 用户没说清楚。判词：「一没有执行中的反馈跟卡死了一样，二顶部那堆不知所谓，三感觉干不了活。」
///
/// 为什么单独一个文件、而且放在 `engine/`（纯 Dart）：
///  · 这些句子要能被单测钉住（不起 Flutter、不联网），文案散在 widget 里就永远钉不住；
///  · 端侧与 `ui/` 那三个正在改流式的文件（agent_view_model / agent_step_tile / agent_composer）
///    只**引用**这里的常量与判据，不各自再写一份 —— 一句话两个版本是这轮整改要收掉的第二种病。
///
/// 三条硬规矩（每条都有对应用例，见 src/app/test/agent_offline_honesty_test.dart）：
///  1. **没真办成的事不许出现成功态**：只有服务端真的回过东西的步骤才配说"办好了"；
///     本机自带的做法、断网时的一切动作，一律换成"没办成 / 离线 / 本机自带"。
///  2. **一个字都没拿到时才许说"没拿到结果"**：真空收口（trim 后零字）才出 [kAgentNoResultReply]，
///     而且锅在我们这边、必须剩一颗钮。**服务器已经回过的正文一律上屏** —— 端侧不许拿
///     "像不像客套话 / 像不像自我介绍"当判据去砍服务器的话（[agentLooksLikeSelfIntro] 因此
///     已无生产调用点，只被测试钉着，见它自己的注释）。
///  3. **一个字都不提钱**（v5.9.8 红线，scripts/verify_agent_ui.mjs 扫得到本文件）。
library;

import '../skills/agent_skill.dart' show AgentSkillSource;

/// 一张步骤卡此刻的**真相**。配色与状态字由 `ui/agent_step_tile.dart` 按这个枚举取，
/// 不再由 `ok` 一个布尔直接映射成绿色 —— 真机上"办好了"就是那样点亮的。
enum AgentStepTruth {
  /// 还没开始（不该出现在屏幕上：没开始的事别占一张卡）。
  none,

  /// 正在办（有真实进行中的凭据：调用已发出且没结束）。
  working,

  /// 服务端回过东西、且这一轮服务器是连着的 —— **只有这一档**可以说"办好了"。
  serverDone,

  /// 本机自带的东西办成了（例如 APK 内置的做法正文，压根没打网络）。
  /// 它确实"成功返回"了，但它不证明任何活干成了，所以绝不进绿色成功态。
  localOnly,

  /// 试了，没办成。
  failed,

  /// 连不上服务器：这一步压根没机会发生。
  offline,
}

/// 状态字（界面上右侧那几个字）。刻意各不相同，别同义重复：
/// 「办好了 / 有结果了 / 办完了」三句话说的是同一件事，用户读完仍然不知道它干了什么。
String agentStepTruthLabel(AgentStepTruth truth) {
  switch (truth) {
    case AgentStepTruth.none:
      return '';
    case AgentStepTruth.working:
      return '正在办';
    case AgentStepTruth.serverDone:
      return '服务器已回话';
    case AgentStepTruth.localOnly:
      return '本机自带，没问过服务器';
    case AgentStepTruth.failed:
      return '没办成';
    case AgentStepTruth.offline:
      return '没连上，没办';
  }
}

/// 这一步到底算不算"办成了"。
///
/// [serverBacked] = 这一步真的打过一次服务器（查询、出票、检索、取服务端下发的手册正文）。
/// false 就是**本机自己算出来的**：APK 内置的做法、纯本地拼装 —— 它没有服务器背书，
/// 在离线时尤其不能亮绿灯（真机上「我翻出常用的做法 · 办好了」正是内置做法命中本地正文，
/// 一个字都没出网，却和"服务器帮我办了事"长得一模一样）。
/// [online] = 端侧对服务器的连通判据（`sessionProvider.netOnline`，或服务端探针
/// `GET /v1/agent/status` 回来的 `ok`）。
AgentStepTruth agentStepTruth({
  required String toolName,
  required bool ok,
  required bool serverBacked,
  required bool online,
}) {
  if (toolName.trim().isEmpty) return AgentStepTruth.none;
  if (!ok) return AgentStepTruth.failed;
  // 本机自带的东西不看连通性：它确实返回了内容，但那内容从来没经过服务器 ——
  // 于是它既不该被说成失败（撒谎），更不该被说成"办好了"（另一种撒谎）。
  if (!serverBacked) return AgentStepTruth.localOnly;
  // 服务器背书的步骤却在"连不上"的时候报成功 = 判据自相矛盾，按没办处置。
  if (!online) return AgentStepTruth.offline;
  return AgentStepTruth.serverDone;
}

/// 只有真办成的才许被渲染成成功态（`ui/agent_step_tile.dart` 的配色判据）。
bool agentMayShowSuccess(AgentStepTruth truth) => truth == AgentStepTruth.serverDone;

/// 只读本机的步骤（内置做法、纯本地换算）。服务端下发的手册正文要走网络，**不在**这一列。
///
/// ⚠️ 这一份名单是**按工具名**判的兜底口径，只在"没有逐次凭据"时说话（例如 `ToolResultReceived`
/// 那条还在半路、界面上那张卡还没等到点名）。`load_skill` 这条**整体**算本机本来就偏粗：
/// 它命中服务端下发那一层时，正文是 `GET /v1/agent/skills/:name` 取回来的。
/// 所以那张卡右侧的状态字**不**走这一列，走下面的 [agentManualStepTruth]（逐次凭据）。
/// 这里今天不动它 —— 它是 `agentToolIsServerBacked` 的输入，被 `test/agent_offline_*` 那几组
/// 判词钉着；要收紧得连那些判词一起改。
const Set<String> kAgentLocalOnlyTools = <String>{'load_skill'};

/// 这一步有没有服务器背书。默认"有"——**缺省必须是"要自证"**的方向：
/// 拿不准就按真办成算，是这次要修的错；这里反过来，拿不准就按没背书算。
bool agentToolIsServerBacked(String toolName, {bool remoteReached = true}) {
  if (!remoteReached) return false;
  return !kAgentLocalOnlyTools.contains(toolName.trim());
}

/// 「翻出一份做法」那张卡**右侧那几个字**该点哪一档（2026-12-02，lead 拍板）。
///
/// 现场（真机 K40 帧 `tmp/evidence/k40-labels/crops/AO0-1.png`）：卡念「翻出一份**服务端给**的
/// 做法」，右侧却念「**本机自带，没问过服务器**」—— 一张卡上两句话互相打脸。病根是
/// `ui/agent_view_model.dart` 的 `StepManualLoaded` 那一档把状态字**硬写**成
/// [AgentStepTruth.localOnly]，而 `load_skill` 命中服务端那一层时正文是
/// `GET /v1/agent/skills/:name` 取回来的（本文件 93-100 行的注释早就写着"下发正文要走网络，
/// 不在 [kAgentLocalOnlyTools] 这一列"）。
///
/// 判据只认**一件事实**：这一趟到底为这份手册打过网络没有（[remoteFetched]）。
/// 它的源头是 `SkillProvider.skillTextOutcome` 那三个分支里唯一真出网的那一支，经
/// `ToolResult.data['remote']` → `AgentSkillLoaded.remote` → `StepManualLoaded.remote` 走到这里。
/// **刻意不按名字判**："名字在内置表里就算本机"在"下发那份按 rank 顶掉同名内置那份"（150 > 100）
/// 这种真会发生的场合就会念出谎话 —— 内置点名表（`ui/agent_view_model.dart:_kAgentBuiltinManuals`）
/// 管的是"卡上念哪个中文名"，那是另一个展示位的另一件事。判词见
/// `test/agent_manual_card_status_truth_test.dart`（含那条同名顶掉的证伪）。
///
/// 三档全部落在 [agentStepTruthLabel] 的**既有六档**里，一个新字都不造：
///  · 这一趟真出过网 ⇒ [AgentStepTruth.serverDone]（「服务器已回话」，也是唯一配亮成功态的一档）；
///  · 没出网、正文是 APK 里带着的那一层（内置三份）⇒ [AgentStepTruth.localOnly]
///    （「本机自带，没问过服务器」—— 被 `test/agent_offline_screen_test.dart:425-428` 钉着，
///    为了"统一"把它改掉就是把真话改成了谎话）；
///  · 没出网、正文却是下发/用户层（缓存命中、装配没给正文取用器）⇒ [AgentStepTruth.none]，
///    也就是**不给状态字**：`ui/agent_step_tile.dart:281-283` 那句「宁可不给状态字，也不编一个
///    「办好了」出来」就是这一档今天已有的语义。既不许演「服务器已回话」（这一趟没问过服务器），
///    也不许说「本机自带」（下发正文不是本机自带的）—— 这一趟真知道的事实只有"没再取"这一条，
///    卡片那侧由 `_kAgentManualDedupDetail`「这一趟没取新东西，照上文那份做」说出口。
///
/// [source] 为 `null`（防腐层在技能层里没查到这份手册的来路）时按内置那一档处理：
/// 同一情形卡片文案念的是不带来路的含糊句，不会出现"服务端给的 + 本机自带"同屏。
AgentStepTruth agentManualStepTruth({
  required bool remoteFetched,
  AgentSkillSource? source,
}) {
  if (remoteFetched) return AgentStepTruth.serverDone;
  if (source == null || source == AgentSkillSource.builtin) return AgentStepTruth.localOnly;
  return AgentStepTruth.none;
}

/// 离线时说的那张卡。
///
/// 三条都得有：**明说连不上**（把在连的地址念出来，现场排障第一个问题永远是"它连的哪儿"）、
/// **能干什么 / 不能干什么**各一列（"当前可使用本地功能"那种含糊话等于没说）、
/// **一颗还能点的钮**（`重试`；顺带给「改地址」，别逼人去清数据）。
class AgentOfflineCard {
  const AgentOfflineCard({
    required this.headline,
    required this.body,
    required this.canLines,
    required this.cannotLines,
    required this.retryLabel,
    required this.addressLabel,
  });

  final String headline;
  final String body;
  final List<String> canLines;
  final List<String> cannotLines;
  final String retryLabel;
  final String addressLabel;

  bool get hasRetry => retryLabel.trim().isNotEmpty;
}

/// 离线卡文案。[serverUrl] 就是 `configProvider.baseUrl` 那个值，必须原样念出来。
///
/// 最后一句刻意承认"刚才那几步是上一轮留下的"：真机上旧步骤一直挂在新回合底下，
/// 用户据此以为"它这一轮也办了事" —— 这是"演"里最伤的一条，得由我们自己说出来。
/// 措辞（2026-11-29 对版）：新版面上是**一条步骤卡 + 一行「刚才 N 步 · 看」**，
/// 不再是"几张卡"，所以这里按「步」说，并补一句"这一轮还没办成任何事"，
/// 免得用户把旧账读成这一轮的动静。`staleCards == 0` 时一个字都不提"上一次"。
AgentOfflineCard agentOfflineCard({required String serverUrl, int staleCards = 0}) {
  final url = serverUrl.trim();
  return AgentOfflineCard(
    headline: '连不上服务器，智能体这会儿干不了活',
    body: '我要连的是 ${url.isEmpty ? '（地址还没设）' : url}，此刻连不上。'
        '没有服务器我做不出歌，硬回你一句客套话只是浪费你时间 —— 所以我不装。'
        '${staleCards > 0 ? '刚才那 $staleCards 步是上一次连上时办的，这一轮还没办成任何事。' : ''}',
    canLines: const <String>[
      '已经做好的歌照样能听',
      '本地曲库里的作品照样能翻',
      '你打的字我先留在输入框里，连上一键再发',
    ],
    cannotLines: const <String>[
      '做歌、出候选 —— 要服务器才办得成',
      '改任务单、查进度 —— 同上',
      '问创作套路只能给你本机自带的几份做法，那不算结果',
    ],
    retryLabel: '重试',
    addressLabel: '改地址',
  );
}

/// 一句话：连不上时别把用户的字吞掉（真机上按了发送，字没了，什么都没发生）。
const String kAgentOfflineKeptDraft = '这句我没发出去，字给你留着 —— 连上再点一次「重试」。';

/// 我们没拿到结果时说的话（替换端侧那句「这次我没能给出可用的答复。你把要求再说具体一点，
/// 我重新来一次。」）。锅在我们这边，并且必须剩一颗钮。
const String kAgentNoResultReply =
    '这次没拿到结果 —— 是我们这边没问出东西来，不是你没说清楚。点「重试」，我再要一次。';

/// 一颗钮的名字。界面上必须真的有这么一颗，点它 = 重发同一句，不是重开一页。
const String kAgentRetryLabel = '重试';

/// **连上了、响应也拿到了，可它一个字都没回**时念给用户的那句（2026-11-28 真机第二轮）。
///
/// 现场：App 指着一台**不认识 `stream` 的旧服务端** —— 它按老契约 HTTP 200 用 JSON 整段回，
/// 而我们按 `text/event-stream` 去拆，一帧 `data:` 都解不出来 → 没 `done`、也没吐过字。
/// 上一版这里抛的是 `NETWORK`（"连上了却没收到一个字，再发一次就行"）且**判可重试**，
/// 于是 `completeStream` 按 `maxAttempts` 把整轮**原样重发**：同一份请求两遍、
/// 服务端真生成两遍、`agent_usage` 真记两笔（两条 `prompt_tokens` 都是 2914、`turn_index` 都是 0），
/// 端侧依旧一个字没进屏。服务器活着，重发只会让它再花一次算力、多记一笔账。
///
/// 所以这句必须同时做到三件事：
///  1. **锅写在我们这边**：响应到手了却没听懂，是端侧的判据问题，不是用户没说清楚；
///  2. **不许自动重发**：它是 `STREAM_SILENT`（端侧自伤码）的文案，见
///     `AgentTransportException.retryable` 里那份 `_selfInflicted`；
///  3. **留一颗用户能自己按的钮**：主动点可以（那一趟是用户要的），我们偷偷再发不行。
const String kAgentStreamSilentReply = '连上了，可它一个字都没回 —— 是我们这边没听懂它的话，'
    '不是你没说清楚。点「重试」，我再要一次：这一下得你来按，我不会自己偷偷发第二遍。';

/// **端侧自伤码**的唯一名单（2026-11-29，lead 指定放这里）。
///
/// 共同形状：**服务器活着、响应也到手了，是我们没接住/没听懂**——
///  · `STREAM_MISSING`   宿主压根没把响应体交出来（封装层把 `Response` 拆成了 `r.data`）；
///  · `STREAM_INCOMPLETE` 吐过字之后半路断了，重发 = 同一句话在屏幕上打印两遍；
///  · `STREAM_SILENT`     响应体到手了却一个字都没解出来（对面那台不认识 `stream`）。
/// 这一档**不许点亮离线卡**：屏上写着「连不上服务器」而实际 200 都拿到了，
/// 与今天刚拆掉的"超时被当断网"是同一类谎报（`ui/agent_view_model.dart` 的 TurnFinished
/// 分支按这份名单分档）。`engine/agent_transport.dart` 的重试闸门也引用**这同一份**，
/// 两处判据不许各抄一份 —— 名单漂了，重试与文案就会互相打架。
const Set<String> kAgentSelfInflictedCodes = <String>{
  'STREAM_MISSING',
  'STREAM_INCOMPLETE',
  'STREAM_SILENT',
};

/// 这句"像一句自我介绍"（真机那句「你好！我是 MusicBox 的创作助手…」）。
///
/// ⚠️ **这个函数现在没有生产调用点**（2026-11-28 更正，别再照着旧注释去砍服务器回的话）。
/// 上面那段"命中之后按没答处置：出离线卡或出 [kAgentNoResultReply]"的判据**已经被拆掉了**：
/// `ui/agent_view_model.dart` 的 TurnFinished 分支原先拿它当"这段正文不算回答"的理由，
/// 而那条判据方向是反的 —— **这一步没有工具卡 ≠ 没有服务器背书，这段正文本身就是服务器回的**
/// （`done` 已收到、逐字打完）。真机现场（小米13 2026-11-28 22:36）：留痕
/// `ok deltas=40 chars=141` + `turn stop=AgentStopReason.completed text_chars=141`，
/// 屏幕上出现的却是那句"没拿到结果" —— 那一支的实际效果是审查掉模型的开场白。
/// 现在生产代码里非空正文一律上屏，真空收口（trim 后零字）才是唯一出 [kAgentNoResultReply] 的一支。
///
/// 函数本体留着，因为有两组钉子还指着它，删了那些回归用例就失去证据：
///  · `test/agent_offline_honesty_test.dart`（它认得那句自我介绍，也**不误伤**正经干活的一句话）；
///  · `test/agent_offline_screen_test.dart`（我们自己的那句诚实文案不许被它判成自我介绍；
///    以及那 141 字**确实命中它** —— 这条正是"旧判据会把真回话砍掉"的反证）。
/// 谁要再拿它当"这段不许上屏"的判据，请先想清楚上面那 141 字那一轮是谁在说话。
bool agentLooksLikeSelfIntro(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty || s.length > 160) return false; // 长了就不是一句自我介绍，是正经回答
  final greets = s.contains('你好') || s.startsWith('嗨') || s.startsWith('欢迎');
  final introduces = s.contains('我是') && (s.contains('助手') || s.contains('MusicBox'));
  final offers = s.contains('可以陪') || s.contains('你可以直接') || s.contains('跟我说一句');
  return (greets && (introduces || offers)) || (introduces && offers);
}

/// 服务端探针 `GET /v1/agent/status` 的**三态**读法（与服务端 core/agent_truth 同一口径）：
/// `ok:false` 有两种含义 —— "有依据说不能" 与 "没依据"，端侧措辞必须分开。
String agentStatusHeadline({required bool ok, required bool unverified, required String serverUrl}) {
  final url = serverUrl.trim();
  if (ok) return '服务器已连上，可以开始干活';
  if (unverified) return '还没探到服务器的状态（${url.isEmpty ? '地址没设' : url}），我不能替它说"能"。';
  return '连不上服务器（${url.isEmpty ? '地址没设' : url}），这一轮办不成事。';
}

// ── 一条后台任务的回执（2026-11-29 小米13 `98fc9410` 真机）─────────────────────
//
// 现场：执行器把同一个 job 连报 3 次失败，库里那一行已经是
// `status=failed / attempts=3 / error_code=MOCK_FAIL`、`audit` 里也有 `job.failed`，
// 屏上却还挂着「已经按你确认的这份交给后台排队，出 3 条候选，做好我会在这里放出来」，
// 状态字停在「正在办」，2 分钟一个字没变（证据 `tmp/evidence/mi13-cv16/64-accounts-failure.txt`
// + `65-r3-failed.png` 的 1:1 裁条）。病根不是"没说失败"，是**这句话一次都没被更新过**。
//
// 三条规矩：
//  1. 状态字**只许**走 [agentStepTruthLabel] 那六档，这里给的是标签与回执正文，
//     不许在这里另造一个"办好了 / 出结果了"；
//  2. 等待态只能说"在等回话"，**不许**出现任何时长、百分比、"马上就好"（无依据的预估，
//     与今天砍掉的"呼吸转圈里的假预计时长"同一类，见缺陷 B）；
//  3. 失败回执必须把服务端回的 `error_code` 原样念出来（用户报障时能直接念给我们听），
//     并明说这是**后台回的**失败，不是我们猜的。
// 一个字不提钱（v5.9.8 红线，`scripts/verify_agent_ui.mjs` 扫得到本文件）。

/// 这条回执这一步的内部名。**不上屏**，只用来判"有没有服务器背书"。
const String kAgentJobToolName = 'job';

/// 派单之后、终态之前的那一张卡。它说的是一件真的事：服务端手里有这个任务，我们还没拿到结果。
const String kAgentJobWaitingLabel = '这一批交给了后台，我在等它回话';

/// 后台真把这一批做完了（`jobs.status=done`）才配用这一句。
const String kAgentJobDoneLabel = '后台回了话，这一批出完了';

/// 后台回了失败（`jobs.status=failed/canceled`）。状态字由真相带出来（`没办成`），
/// 这里只负责那张卡的标题 —— 两处不许各写一份判据。
const String kAgentJobFailedLabel = '这一批没办成';

/// 失败回执正文。[errorCode] 是服务端 `jobs.error_code` 的**原文**，一个字不改。
String agentJobFailedReceipt(String? errorCode) {
  final c = (errorCode ?? '').trim();
  return '这一批没办成${c.isEmpty ? '' : '（后台回的是 $c）'} —— 后台说没做成，'
      '我不替它说"还在办"。你再点一次「重试」，或者回「创建」那一页单独发起。';
}

/// 成功回执正文。[count] 用服务端回带的那个条数，不用模型草稿里的。
/// 条数是服务端给的读数（"出了几条"），不是预估也不是进度 —— 这里永远不许出现"还要多久"。
String agentJobDoneReceipt({int? count}) {
  final n = count == null ? '' : '$count 条';
  return '后台回了话：这一批$n出完了，去作品那一侧能听到。';
}

// ── 派单那一跳本身失败（2026-11-29 小米13 `.ag7` 真机：按下「开始做」之后屏上什么都不留）──

/// 「派单 / 出票」这一类**只发生在服务端**的动作在界面上的身份。
///
/// 它与 [kAgentJobToolName] 同族：都是**我们这一侧**的卡（不是模型的话，也不是服务器回的话），
/// 所以要能被后来的真源改口、也要能在收起态常驻。引擎里没有这个工具名，它不上屏（§11.5）。
const String kAgentDispatchToolName = 'dispatch';

/// 按下主 CTA 之后那一跳没成时，那张卡的标题。状态字照旧由 [agentStepTruthLabel] 带。
const String kAgentBriefDispatchLabel = '你确认的这份没交上去';

/// 「这一步压根没机会发生」该点哪一档 —— **六档之内**，一个字不造。
///
/// 为什么不直接调 [agentStepTruth]：它的判序是 `!ok → failed` 在前，而"连不上"在六档里
/// 有自己的那一档（[AgentStepTruth.offline]，念出来是「没连上，没办」）。把连不上硬塞进
/// [AgentStepTruth.failed] 就是把"我们没把话递出去"说成"后台说没做成"—— 主语错位，
/// 正是这一轮在修的那类谎。[online] 必须是端侧那套真在线判据（`sessionProvider.netOnline`
/// + 常驻连通性），不许拿"抛了个异常"当断网的证据（今天刚拆掉"超时被当断网"那一类）。
AgentStepTruth agentStepTruthNeverReached({required bool online}) =>
    online ? AgentStepTruth.failed : AgentStepTruth.offline;

/// 派单那一跳失败时那条回执（配合常驻的那张卡；它是**我们自己的句子**，按固定 id 落，
/// 后来真源到了可以由 `_upsertReceipt` 改口，不会贴出第二条）。
String agentBriefDispatchReceipt({required bool online}) => online
    ? '这份没交上去：我按下「开始做」之后没把话递到后台，后台没接到活，也就没有任务在跑。'
        '你再点一次那颗钮，或者点「重试」—— 这一下得你来按，我不会自己偷偷发第二遍。'
    : '这会儿连不上服务器，你确认的这份没交出去：后台压根没接到它，没有任务在跑。'
        '连上之后再点一次那颗钮就行。';
