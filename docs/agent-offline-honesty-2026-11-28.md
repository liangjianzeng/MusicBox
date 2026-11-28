# 智能体「离线了还装作在干活」整改记录（2026-11-28）

执行人：offline-honesty。范围：服务端 `src/server/**` + 新建文件。
**没编辑** `ui/agent_view_model.dart` / `ui/agent_step_tile.dart` / `ui/agent_composer.dart`（streaming 在做流式），
端侧改动全部写成下面的**待落地 patch**；没动计费与账本；没动 `agentMarkdownSpans`。

`src/server/api/agent.js` 与 `src/server/prompts/intent.js` 同时被 streaming 改（流式）。分工已对齐并各自落地：
判定层 / 实话表 / `/v1/agent/status` 归我；`llmProxy` / `prepareLlmTurn` / `streamLlmTurn` / `settleLlmUsage` 归他。
他现在用的正是我这侧的 `askUpstream`、`upstreamFrame`、`classifyLlmOutcome`。

---

## 一、那三句话（+第四句）到底是谁产出的

| 屏幕上的句子 | 出处（文件:行） | 端/服 | 触发条件 |
|---|---|---|---|
| 「我翻出常用的做法」 | `src/app/lib/features/agent/ui/agent_view_model.dart:362`（`agentHumanToolLabel` 表里 `'load_skill'` 的兜底标题） | 端侧 | 引擎没带 `activityLabel` 时才走这张表（真机上通常带得到 → 于是同屏出现两个版本的同一句话） |
| 「我翻出这套做法」 | `src/app/lib/features/agent/tools/load_skill_tool.dart:31`（`activityLabel`）→ `engine/agent_runner.dart:613` 发 `AgentToolStarted` → `agent_bootstrap.dart:319` 上屏 | 端侧 | 模型调了 `load_skill` |
| 「我翻出这套做法，有结果了」 | `engine/agent_runner.dart:641`：`userLabel: result.isError ? '${activityLabel}，没走通' : '${activityLabel}，有结果了'` | 端侧 | 同上，成功分支。**同义复读**，且不问这一步有没有真的出过网 |
| 「办好了」 | `ui/agent_step_tile.dart:169`（`_dot`：`done → (CreationPalette.green, '办好了')`） | 端侧 | `done` 由 `ui/agent_view_model.dart:938` `stepState = skipped || !ok ? skipped : done` 决定 —— **完全不看连通性、也不看有没有服务器背书** |
| 「这次我没能给出可用的答复。你把要求再说具体一点，我重新来一次。」 | `engine/agent_runner.dart:383-384` | 端侧 | `AgentStopReason.empty`：模型这一轮 `content.trim().isEmpty && toolCalls.isEmpty`。**服务端/模型的空回被写成用户的表达能力问题** |
| 「你好！我是 MusicBox 的创作助手，可以陪你把脑子里那句模糊的想法…」 | **全仓 0 命中 → 是模型产出的**（基线 system prompt 在 `agent_config.dart:192`，人格可被服务端 `/v1/personas` 压过） | 模型 | 但"拿它当回答"是我们的 bug：`ui/agent_view_model.dart:971-975` 只要 `reply` 非空就上气泡 |
| 「连不上服务器 …，当前可使用本地功能」 | `src/app/lib/root_shell.dart:187` | 端侧 | `core/state.dart` 的 `_enterOffline()`：启动 10s 内 `me` / 游客登录全失败。**智能体页面从不读 `netOnline`** |

同一条卡上"三句话同义重复"的完整链条：
`activityLabel`（标题）+ `activityLabel，有结果了`（副标题，runner:641）+ `办好了`（状态字，tile:169）。
三句说的是同一件事，没有一句讲"办的是哪件事、办出了什么" —— 老板那句「不知所谓」判得准。

## 二、离线这条路的真相：没有真引擎在跑，卡片是端侧自己点绿的

1. **端侧只有一条模型通道**：`engine/agent_transport.dart` 的 `RemoteAgentTransport` → `POST /v1/agent/llm`
   （唯一注入点 `agent_bootstrap.dart:81`）。`grep "implements AgentTransport"` 在 `lib/` 下只有这一个实现，
   假实现只出现在 `test/`。**没有本地/mock transport，没有本地兜底 lane**。
2. **服务端也不造回复**：`api/agent.js` 节点缺失/不可达 → 503；`prompts/intent.js` 的 `chatToolCall` 只转发 vLLM 响应。
   所以断网那一轮 `send()` 在第一个模型步就 `stopReason=transport` 收口 —— **一个活都没干**。
3. **那两张绿卡从哪来（两条独立成因，都真）**
   - (a) `load_skill` 读的是 **APK 内置技能**（`skills/builtin_skills.dart`）：`SkillProvider.skillTextAsync`
     在 `!bodyPending` 时直接返回本地正文，**一个字节都不出网** → `ok=true` → `done` → 绿「办好了」。
     而且 `refreshSkills()`（`agent_config.dart:279`）**全仓没有任何调用方** → 服务端下发技能层（rank 150）
     从未合进来过，这张卡**联网时也是**"本机翻了段文字"。
   - (b) 步骤卡跨回合不清：`TurnStarted`（`ui/agent_view_model.dart:902-915`）把上一轮还 `running` 的卡
     **直接提成 `done`（=办好了）**，旧卡也不清屏。断网那一轮的屏幕 = 旧绿卡 + 一句空收口。
4. **能不能建 job / 出活？不能。** 派单只在服务端 `executeAgentTicket → generateIntentInternal → worksApi.dispatchMusic`；
   离线时连 `/v1/agent/proposals`（出票）都到不了。`src/executor/lanes/mock.js`（`EXECUTOR_MOCK=1`）是**执行器**的
   无 GPU 替身（30s 正弦 wav / 示例意图卡），它跑起来的前提是服务端活着且已派单 —— 与"离线降级"无关，
   也不在智能体这条路上。**结论：离线时没有任何 mock/本地 lane 在替智能体干活，那些卡片是纯 UI 自嗨。**
5. 顺带查实并修掉的另一个真 bug：上游 `fetch` 抛异常（ECONNREFUSED / 超时 aborted）会一路穿成
   `500 INTERNAL` + 英文原文（`connect ECONNREFUSED 127.0.0.1:9`），端侧 `_serverMessage` 把英文原样贴进气泡
   （`agent_bootstrap.dart:396-398` 那句中文兜底只在服务端**没给** message 时生效）——
   「跟卡死了一样」的另一半就是这句英文。
6. 诚实边界：我**没有真机复现那张截图**（`100.73.127.54` / `100.75.247.55` 两台 Tailscale 机现在都不在线）。
   上面结论是从代码路径 + 判据推出的；两条绿卡成因都能独立解释现场，我没有截图时间线分辨那一次具体走了哪条。
   两条都已各自钉住用例，不靠"大概是哪条"下结论。

## 三、我改了什么（已验证）

### 服务端
- **新建 `src/server/core/agent_truth.js`**（纯判定，**一个字的用户文案都不写** —— 文案留在 `agent.js`，
  否则 `verify_agent_ui.mjs` 的禁钱机检扫不到，等于给红线开后门）：
  - `classifyLlmOutcome(got, ctx)` → `null`（有产物）或 `{reason, retryable, thinkingOnly}`：
    `node_missing / tools_unsupported / upstream_error / content_filtered / truncated_empty / empty_reply`。
    **只有 reasoning、正文空、也没调工具** 判成没结果（`thinkingOnly:true`）—— 这条是那句假客套的水源。
  - `classifyUpstreamError(err)`：连不上/超时归名，`timedOut` 单独可查（日志里那一串 aborted 就是它）。
  - `outcomeHttp(reason)`：全部 5xx 且**不许 500**（500 是端侧唯一不给用户出路的一档）。
  - `capabilityBrief({llmReady, webSearchOn})`：**三态** —— `true / false / null(没依据)`，
    "没依据"绝不被折算成"能"。
- **`src/server/api/agent.js`**
  - `AGENT_FAIL` 六句实话（`node_missing / tools_unsupported / upstream_error / content_filtered / truncated_empty / empty_reply`）：
    每条都点名"我们这边没拿到"、都含「重试」、零钱话（被禁钱机检扫着）。
  - `prepareLlmTurn` 节点不可达：`store.log('agent.llm.unavailable')` + `noResultError('node_missing')`。
  - `askUpstream(p)`（新）：上游一跳的异常不许裸穿成英文 500；原文只进 `agent.llm.upstream_error`。
  - `upstreamFrame(e)`（新）：流式 catch 用的同一句实话（与整段通路共用 `AGENT_FAIL`，一句话不许有两个版本）。
  - **新增 `GET /v1/agent/status`**：只回事实位 `{ok, unverified, reason, llm_ready, can[], cannot[], retry_after_ms, llm_status, llm_probed_at, source}`；
    灰度未命中 404、未登录 401；节点从没探过 → `ok:false + unverified:true`（**不冒充能干活**）；
    不可用时 `store.log('agent.status.unavailable')`，让故障能被运营查出来而不是只活在截图里。
    刻意**不回句子**：句子归端侧（离线时端侧根本拿不到服务端写的句子），两边各写一份必然互相打脸。
  - `assertUsableReply` 已统一到判定层（streaming 落的）：端侧再也拿不到「200 + 空 content」，
    那句「你把要求再说具体一点」的上游水源被掐掉。

### 端侧（全部新建，没碰那三个文件）
- `src/app/lib/features/agent/engine/agent_offline_copy.dart`
  - `AgentStepTruth` 六档 + `agentStepTruth({toolName, ok, serverBacked, online})` + `agentMayShowSuccess()`：
    **只有 `serverDone`（服务器真回过话）可以亮成功态**；
    `localOnly` / `failed` / `offline` / `none` / `working` 一律不许。
  - `agentStepTruthLabel()`：`服务器已回话 / 正在办 / 本机自带，没问过服务器 / 没办成 / 没连上，没办`。
  - `agentToolIsServerBacked()` + `kAgentLocalOnlyTools = {load_skill}`：**判据方向是自证，不是默认清白**。
  - `agentOfflineCard({serverUrl, staleCards})`：明说连不上 + 地址原样念出 + `canLines/cannotLines` +
    「重试 / 改地址」两颗钮 + 替用户说破"上面那 N 张卡是上一次连上时办的"。
  - `kAgentNoResultReply`（顶掉甩锅句）、`kAgentOfflineKeptDraft`（离线不吞字）、
    `agentLooksLikeSelfIntro()`（那句客套不许冒充回答）、`agentStatusHeadline()`（三态措辞）。
- `src/app/lib/features/agent/ui/agent_offline_tile.dart`：那张卡的 widget（只用 `CreationPalette`，无裸色值）。
- `src/app/test/agent_offline_honesty_test.dart`：10 条，全绿。含
  **「断网那一轮零张成功卡、零工具事件、历史里只有用户那一句、按 `transport` 收口且 `text` 为空不许上气泡」**。

### 验证（按 lead 给的口径，没跑 `verify.sh --full`）
```
node --check src/server/api/agent.js src/server/core/agent_truth.js      过
node scripts/verify_agent_ui.mjs                                        绿（现扫 30 个 Dart 文件）
node --test test/acceptance/v44_agent_offline_honesty.test.js           20/20
node --test v35_agent_cocreate + agent_llm_request_shape                26/26（确认没被我碰坏）
cd src/app && flutter test test/agent_offline_honesty_test.dart         14/14（19:50 那轮 10/10，20:2x 加了分码 4 条）
flutter analyze 两个新 lib 文件                                          0 issue
```
streaming 侧同刻（20:21 +08:00）全量 `flutter test` 285 passed / 1 skipped。

## 四、工具卡文案新方案（替换表 + 为什么）

三条规矩（治"同义重复三遍 + 不知所谓"）：
1. **标题 = 动词 + 具体对象**（办的是哪件事：曲库 / 任务单 / 镜头 / 偏好 / 哪份做法）。不许写"一下 / 这套 / 一件事"。
2. **副标题 = 结果**（拿到什么、几条、没拿到是因为什么）。**不许复读标题**，「有结果了」整类作废。
3. **状态字 = 一个词的事实**，且只有服务器真回过话才许出现成功态。

| 工具 | 旧标题（activityLabel / 兜底表） | 新标题 | 成功时的结果行 | 失败 / 离线时的结果行 | 状态字 |
|---|---|---|---|---|---|
| `load_skill` | 我翻出这套做法 / 我翻出常用的做法 | 翻出《〈技能名〉》这份做法 | 取到做法 N 行，按它往下做 | 本机自带的做法，没问过服务器 | 本机自带（不亮绿） |
| `knowledge.web_search` | 我去查了一下资料 | 去外面查「〈关键词〉」的说法 | 拿到 N 条可用说法（来源已脱敏） | 一条能用的都没查到 / 没连上，没查 | 服务器已回话 / 没办成 / 没连上，没办 |
| `library.search` | 我在你的曲库里找了一下 | 在曲库里找「〈关键词〉」 | 找到 N 首 | 一首都没找到 | 同上 |
| `job.status` | 我看了一眼进度 | 看这批活的进度 | 排在第 N，已 P% | 没看到进度 | 同上 |
| `catalog.lookup` | 我核对了可用的风格词 | 核对能用的说法（情绪/曲风/唱法） | 可用 N 个说法 | 说法目录没取到 —— 我不会自己编词 | 同上 |
| `intent.read` | 我又看了一眼那张任务单 | 看这张任务单填了什么 | 已填：…；还缺：… | 任务单没读到 | 同上 |
| `memory.write` | 我记下了这个偏好 | 记下你的偏好「〈短句〉」 | 已记进第 N 条 | 没记下 | 同上 |
| `memory.forget` | 我把那条偏好撤掉了 | 撤掉偏好「〈短句〉」 | 已撤掉 | 没撤掉 | 同上 |
| `music.propose_card_patch` | 我把这张任务单整理好了 | 把任务单整理成一张待你确认的票 | 要改：情绪、曲风…（服务端回带的字段人话） | 这张票没写出来 | 等你点头 |
| `music.propose_generate` | 我把这次要做的事列成清单了 | 把这次要做的整理成一张活票 | N 条 / S 秒；点「就按这张票办」我才开工 | 没写出可点的票 | 等你点头 |
| `mv.propose_shot_rework` | 我把这个镜头要改的地方写好了 | 把这个镜头要改的地方写成一张票 | 镜 N：〈短句〉 | 票没写出来 | 等你点头 |
| `agent.ask_user` | 我把要问你的事列成了选项 | 有 N 件事要你选 | （卡片本身就是题 —— 状态字**留空**，出"办好了"就是催命） | — | （无） |

状态字统一由 `agentStepTruthLabel()` 出（我那份新模块里，已钉用例），配色仍留在 `agent_step_tile.dart`：
`serverDone=green '服务器已回话'` · `working=cyan '正在办'` · `localOnly=faint '本机自带，没问过服务器'` ·
`failed=amber '没办成'` · `offline=amber '没连上，没办'` · `awaiting=amber '等你点头'`。
**「办好了 / 有结果了 / 办完了」这一类全部作废** —— 它把"服务端办成了"和"我本地翻了段文字"渲染成同一件事。

## 五、要你（lead）落地的端侧 patch（我不能编辑这三个文件）

> 行号是 18:40–19:50 我读到的那份；streaming 在同时改，按**锚点**找更稳。

### P1 `src/app/lib/features/agent/ui/agent_view_model.dart`
1. 第 7 行后加：`import '../engine/agent_offline_copy.dart';`
2. `AgentStep`（:484）加两字段并进 `copyWith`：
   ```dart
   final AgentStepTruth truth;      // 默认 AgentStepTruth.working
   final String toolName;           // 默认 ''，只用于判 localOnly，绝不上屏（§11.5）
   ```
3. **`TurnStarted`（:902-915）—— 砍掉那四行"提成办好了"**：
   ```dart
   // 旧：s.state == running ? AgentStep(..., state: AgentStepState.done, ...) : s
   // 新：没等到结果就是没等到结果，不许替它宣布办成
   s.state == AgentStepState.running
       ? s.copyWith(state: AgentStepState.skipped,
           truth: AgentStepTruth.failed, detail: '没等到结果')
       : s,
   ```
4. `ToolResultReceived`（:936-966）先算真相再决定 `stepState`；`ToolResultReceived` 事件加一个
   `final bool serverBacked;`（默认 true）由 bridge 填：
   ```dart
   final truth = agentStepTruth(
     toolName: name, ok: ok && !skipped,
     serverBacked: serverBacked, online: _online());
   final stepState = switch (truth) {
     AgentStepTruth.serverDone => AgentStepState.done,
     AgentStepTruth.working    => AgentStepState.running,
     _                         => AgentStepState.skipped,
   };
   ```
   并让 `detail` 为空就**不渲染**（别把标题复读一遍）。
5. `TurnFinished`（:971-990）—— 空收口必须说话，客套不许当回答：
   ```dart
   if (text.isEmpty) { _push(AgentEntryRole.assistant, kAgentNoResultReply); }
   else if (agentLooksLikeSelfIntro(text) &&
            !state.steps.any((s) => s.truth == AgentStepTruth.serverDone) &&
            state.ticket == null) {
     _push(AgentEntryRole.assistant, kAgentNoResultReply);   // 那段自我介绍不算答复
   } else { _push(AgentEntryRole.assistant, agentHuman(text)); }
   ```
6. `send()`（:724）开头加离线闸（**不进引擎**，省一次注定失败的往返和一张假卡，且不吞字）：
   ```dart
   if (!_online()) {
     _push(AgentEntryRole.notice, kAgentOfflineKeptDraft);
     state = state.copyWith(offline: true, offlineServerUrl: _baseUrl,
       lastFailedText: t, sending: false, phase: AgentPhase.idle);
     return;
   }
   ```
   `catch` 里那句 `_fail('没发出去，检查一下网络再试一次')` 同样记 `lastFailedText`。
7. `AgentUiState` 加 `bool offline` / `String? offlineServerUrl` / `String? lastFailedText`，
   控制器加 `void retryLast() { final t = state.lastFailedText; if (t == null || t.isEmpty) return; send(t); }`。

### P2 `src/app/lib/features/agent/ui/agent_step_tile.dart`
`_dot`（:166-177）改成按 truth 取标签（配色留本地）：
```dart
(Color, String) get _dot {
  switch (step.truth) {
    case AgentStepTruth.serverDone: return (CreationPalette.green, agentStepTruthLabel(step.truth));
    case AgentStepTruth.working:    return (CreationPalette.cyan,  agentStepTruthLabel(step.truth));
    case AgentStepTruth.localOnly:  return (CreationPalette.faint, agentStepTruthLabel(step.truth));
    case AgentStepTruth.failed:     return (CreationPalette.amber, agentStepTruthLabel(step.truth));
    case AgentStepTruth.offline:    return (CreationPalette.amber, agentStepTruthLabel(step.truth));
    case AgentStepTruth.none:       return (CreationPalette.faint, '');
  }
}
```
（`awaiting` 那一档是票用的，保留 `amber '等你点头'`。）
Semantics（:185）继续用 `'${step.label}，$stateLabel'`；`step.detail` 为空就不渲染那一行。

### P3 `src/app/lib/features/agent/ui/agent_composer.dart`
`_SendButton`（:148-179）：`state.offline` 时把这颗钮换成「重试」，**不许 disabled**：
```dart
final offline = state.offline;
... label: offline ? kAgentRetryLabel : '发送',
    hint : offline ? '连不上服务器，点这颗把刚才那句原样再发一次' : (enabled ? null : '助手正在说话，等它说完再发'),
    onTap: offline ? controller.retryLast : (enabled ? onTap : null),
```

### P4 连通判据注入（1 个 provider + 1 处 bridge）
- `AgentUiController` 构造加 `bool Function() isOnline`（默认 `() => true`）与 `String baseUrl`，
  在 `agentUiProvider`（本文件末尾）里从 `ref.watch(sessionProvider).netOnline` / `ref.watch(configProvider).baseUrl` 取。
- `agent_bootstrap.dart` 的 `_forward`（`AgentToolFinished` 分支 :323）加：
  `serverBacked: agentToolIsServerBacked(e.toolName, remoteReached: online)`。
- 可选但推荐：进页面 / `AppLifecycleState.resumed` 时打一次 `GET /v1/agent/status`，把 `ok/cannot` 存进 state
  —— 离线卡上就能写清是"连不上"还是"服务器那边理解服务没起来"（两者措辞不同，见 `agentStatusHeadline`）。

### 还差的两件（不在我的权限里，也不该我顺手做）
- **契约**：`GET /v1/agent/status` 要按 append-only 补一条进 `CONTRACTS.md`（我没动别人的文件）。
- **探针自动化**：`model_nodes.status` 只有运营点过探针才会是 `healthy`，种子节点是 `unknown` →
  `/v1/agent/status` 长期 `unverified`。要让它是真值，得把 `core/modelnodes.probeAll()` 挂个定时器（ops 侧 ~10 行）。
- **`refreshSkills()` 全仓无人调用**：服务端下发技能层（rank 150）是死代码，`load_skill` 永远命中内置集 ——
  这是那张绿卡的另一半成因。要么在启动/resume 调它，要么把「最新配方没取到」那句提示真做起来。

## 六、这条降级该不该干脆砍掉：我的判断

**降级留，"演"砍掉。** 分三块看，别一起砍：

1. **横幅 + 「本地功能」这半：留，但要把话说实。** 本地播放 / 本地曲库 / 离线看作品是真能用的
   （`library_page.dart` 有 `_offline` 分支、播放器不依赖服务端）。砍了用户连歌都听不了，那是真损失。
   要改的是措辞：现在那句「当前可使用本地功能」太含糊，得点名（听已做好的歌 / 翻本地曲库），
   并且**不许**让智能体页也算"本地功能"。
2. **「智能体在离线时可操作」这一整条：砍。** 它没有任何本地能力 —— 唯一出口是 `/v1/agent/llm`，
   断网 100% 失败，却给用户一个能打的输入框、一张绿卡、一句客套。负价值，且判据本来就有
   （`sessionProvider.netOnline` + 我新加的 `/v1/agent/status`），不做只是没人接线。
   最小砍法（可回退）：`AgentCocreatePage` 在 `netOnline == false` 时用 `AgentOfflineCardTile` 替掉聊天流，
   composer 只留「重试 / 改地址」，`send()` 不进引擎；`_offlineRetry`（`core/state.dart`）恢复在线后自动放回。
3. **两条与断网无关、但同样在"演"的：一起砍。**
   - `load_skill` 命中内置集**永远**不该亮成功态（它一个字都没出网）→ `truth = localOnly`；
   - `TurnStarted` 把上一轮 `running` 的卡提成 `done`（「办好了」）那 4 行 —— 它是"办好了"泛滥的根，
     也是老板看到"顶部那堆不知所谓"的来路。

判据一句话：**降级 = 如实说能干/不能干 + 给一颗出口；演 = 把没干的事画成干了。**
前者是产品能力，后者是负债 —— 这次的账已经付过一次了。

## 七、20:20–20:40 增量（与 streaming 对齐后）

streaming 落了 `AgentEngineConfig.streamingEnabled`（agent_config.dart:79,160）与
`AgentAssistantDelta`（engine/agent_events.dart:126），并加了**两道我要求的流式诚实闸门**：
`AgentStreamAccumulator.toReply()` 没收到 done 就返回 null → `completeStream` 抛
`STREAM_INCOMPLETE`（半截正文永远进不了 `AgentAssistantText`）；`_fail(clearDraft:true)`
（说到一半的字不许留在屏幕上冒充答复）。同刻他侧全量 `flutter test` 285 passed / 1 skipped。

**他的 `_withLlmErrorMapping`（agent_bootstrap.dart，把 LLM 那一路的 `ApiException` 翻成带
code/status 的 `AgentTransportException`）暴露出一个新 bug，也是本轮唯一还没落地的端侧改动：**

### P5 `engine/agent_runner.dart:347-353`（streaming 的文件，已把 patch 发他）
transport 分支把**端侧猜的原因**拼在**服务端已经说过的原因**前面：
```dart
final prefix = te.serviceUnavailable ? '理解服务这会儿没就绪…' : '我没连上后台，这次没能答上来。';
return mk(text: '$prefix$why', …);
```
以前 `ApiException` 不被映射，这条永远只走 NETWORK，猜一句无害。现在 409/413/502/503 真会进来，
于是自相矛盾：服务端 `content_filtered` 是 **502 / `UPSTREAM_REJECTED`** → `serviceUnavailable=false`
→ 屏幕显示「**我没连上后台，这次没能答上来。**这一轮的内容被我们这边的内容安全要求拦下了…」——
明明连上了，前缀把它说成断网。修法：服务端给过原因就不再猜。
```dart
final why = te.message.trim();
final prefix = why.isEmpty
    ? (te.serviceUnavailable
        ? '理解服务这会儿没就绪，你的话我留着了 —— 稍等一下再发一次就行。'
        : '我没连上后台，这次没能答上来。')
    : '';
return mk(text: '$prefix$why', reason: AgentStopReason.transport, error: why);
```

### 我新增的 4 条端侧用例（共 14 条，20:2x 复跑全绿）
这一组的价值全依赖 streaming 的 mapping —— 那几条分支在真机上是**第一次**真的会走：
- **503 + 服务端那句实话**：`r.text` 含「重试」、`r.transportError` 原样带出服务端句子、
  零张 `AgentToolFinished(ok:true)`。（我在服务端写的实话必须能活着到达用户，不许被端侧泛化成"连不上服务"。）
- **409 护栏不是故障**：`stopReason != transport`、文案里不许出现「连不上」——
  把护栏说成断网，用户会去拔网线而不是找运营放宽上限。
- **403/404 灰度没开**：给出路、零钱话、零成功卡。
- **413 不原样重发**：压缩后重试一次（`transport.calls == 2`），最终 `ok:true` ——
  把红字直接丢给用户 = 又一次"演"。

### 分工确认（避免你我以为对方兜了）
`settleLlmUsage` 先落账再 `assertUsableReply`（模型真花了 token 却没给话，账上必须有）、
`!got` 放在 `classifyLlmOutcome` **之前**直接 `noResultFrame('tools_unsupported')` —— 两条我都认可。
我的 `askUpstream / upstreamFrame / noResultFrame / noResultError / AGENT_FAIL / classifyLlmOutcome`
判定与 `agent.llm.no_result` 留痕（流式那条带 `stream:true`）复查都在。

## 八、20:50 增量：真机同形证据做成可执行测试（lead 不批设备，改用注入）

lead 判：设备不给（K90 归 streaming，并发 `flutter build` 会踩烂 build 目录；K40 的 MIUI「USB 调试安全」
关着 → `input` 注入直接 SecurityException，能装包点不动；两台 Tailscale 机锁屏且无密码）。
**所以本报告继续写"未做真机复现"** —— 改成把老板那张截图的形状钉成断言。

新建 `src/app/test/agent_offline_screen_test.dart`（7 条，20:5x 全绿；我这边端侧累计 **21 条**）。
关键点是**用真的 `RemoteAgentTransport`**，只把它的 `post` 注入成"地址是死的"（`AgentHttpPost` 可注入），
所以传输层的重试、异常归一化、`supportsStreaming` 退化路径全部真走一遍，不是我手写一个假 transport 糊过去。

- **死地址那一轮**：注册表里**故意摆着真的 `load_skill`**（内置正文、零网络、联网时必然成功的那个诱饵）。
  断言：真的打了 `/v1/agent/llm`、用户那句话真进了请求体，但 `AgentToolStarted` / `AgentToolFinished(ok:true)`
  **全空**、`stopReason=transport`、收口文案无甩锅句、无钱字。
- **传输层重试不许把死地址重试成成功**：`maxAttempts=2` 真打两次，最终以 `AgentTransportException` 收口
  （`retryable` 且带一句能读的话），**不许返回一个空 reply 冒充答复**。
- **这一屏的形状**（`AgentOfflineCardTile` widget 测试）：死地址 `http://100.81.83.59:7900` 原样念出、
  「重试」「改地址」两颗钮都真能点（点击计数 == 1）、`canLines/cannotLines` 一条不漏、
  读屏语义标签里也有「重试」；整屏文字里 **零句**「办好了 / 有结果了 / 办完了 / 已完成 / 搞定了」、
  **零个钱字**、不出现「你好！我是」；有 3 张遗留卡就说"那 3 张是上一次连上时办的"，一张都没有时
  不许凭空提"上一次"；地址没设时不许念出 `http://`，但「重试」必须在。
- **诚实文案不许被自己的规则误伤**：`kAgentNoResultReply` 不许被 `agentLooksLikeSelfIntro()` 判成客套话
  —— 否则 P1 里"客套话不许当答复"那条会顺手把我们的收口话也吞掉。

**视图模型那一半（lead 落地 P1 之后取消注释即可）**：`state.offline` / `offlineServerUrl` /
`lastFailedText` / `retryLast()` + 离线卡上屏 + 客套话不许上气泡 + 「重试」真把原话再发一次 ——
断言已整段写好放在该文件末尾注释块里。现在解开编译不过，因为那四个成员还不存在于
`ui/agent_view_model.dart`，而我不动那个文件。
