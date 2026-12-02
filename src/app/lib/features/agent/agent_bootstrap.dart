/// 伴创装配层（集成方，方案 §3 / §7 v5.5）。
///
/// **为什么单独一个文件**：引擎（`engine/`，agent-engine）与界面（`ui/`，agent-ui）是两个人
/// 并行按同一份契约写的，界面侧把契约声明成了"第 0 段占位"，明确要求集成时只改一处。
/// 那"一处"就是这里 —— 引擎改类名只崩这个文件，不会把界面测试带崩。
///
/// 三条纪律在这个文件里守住：
/// 1. **引擎不认识 Dio、也不认识 token**（§3.4）：所有出口都用 `ApiClient.send`，
///    沿用 App 既有的 Bearer + 401 单飞刷新，不在这里另起一套鉴权。
/// 2. **`reasoning` 永不上屏**（V35-㉟）：引擎的 `AgentReasoningRecorded` 在这里**直接丢弃**，
///    不映射成任何 UI 事件 —— 界面拿不到想法，就不可能被想法污染回复。
/// 3. **没有的通道不许假装有**：答题通道未注入时如实报错，不静默吞掉用户的作答。
///
/// 第四条（2026-11-28 产品拍板）：**问用户必须走可点选的提问卡**。模型喊出
/// `agent.ask_user` 时由本文件把题面挂成 `NeedsUserAnswer`，用户的点选也在这里攒成
/// **一条用户消息**送回同一会话 —— 引擎不认识界面，界面也不认识引擎，翻译只在这一处。
library;

import 'dart:async';
import 'dart:convert' show Utf8Decoder;
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api_client.dart';
import 'agent_config.dart';
import 'agent_web_search.dart';
import 'engine/agent_events.dart' as eng;
import 'engine/agent_memory.dart';
import 'engine/agent_messages.dart';
import 'engine/agent_offline_copy.dart'
    show agentToolIsServerBacked, kAgentSelfInflictedCodes;
import 'engine/agent_registry.dart';
import 'engine/agent_runner.dart' show AgentRunner;
import 'engine/agent_tool.dart' show AgentTool;
import 'engine/agent_transport.dart';
import 'skills/agent_skills_refresh.dart';
import 'skills/remote_skill_source.dart';
import 'tools/ask_tools.dart';
import 'tools/knowledge_web_search_tool.dart';
import 'tools/proposal_tools.dart';
import 'ui/agent_view_model.dart';

// ———— 宿主 HTTP 出口：全部走 ApiClient，让 token 机制只有一份 ————

AgentHttpPost _httpPost(ApiClient api) => (path, body) async =>
    Map<String, dynamic>.from(await api.send(() => api.http.post(path, data: body)) as Map);

AgentHttpGet _httpGet(ApiClient api) => (path) async =>
    Map<String, dynamic>.from(await api.send(() => api.http.get(path)) as Map);

AgentHttpPut _httpPut(ApiClient api) => (path, body) async =>
    Map<String, dynamic>.from(await api.send(() => api.http.put(path, data: body)) as Map);

AgentHttpDelete _httpDelete(ApiClient api) => (path) async =>
    Map<String, dynamic>.from(await api.send(() => api.http.delete(path)) as Map);

/// 流式出口（2026-11-28 真流式）：把 `POST /v1/agent/llm` 的响应体按到达顺序吐成文本片。
///
/// 只到"给我一段段原始文本"为止，**SSE 拆帧在引擎里**（`AgentSseStream`）——
/// 引擎不认识 Dio，也不该认识。`ResponseType.stream` + 关掉 receiveTimeout：
/// 空闲判定交给引擎那个**逐帧**的空闲计时器，整段超时在这里会把还在正常吐字的连接掐死。
AgentHttpStreamPost _httpStreamPost(ApiClient api) => (path, body) async {
      final r = await api.send(() => api.http.post<ResponseBody>(
            path,
            data: body,
            options: Options(
              responseType: ResponseType.stream,
              headers: const {'accept': 'text/event-stream'},
              receiveTimeout: Duration.zero,
            ),
          ));
      // ⚠️ **`api.send` 给回来的不是 `Response`，是已经被拆开的 `ResponseBody`**
      // （`ApiClient.send` → `_do()` → `return r.data`）。旧写法 `r is Response ? r.data : null`
      // 于是**恒为 null**：每一轮流式都在读出第一个字节之前抛 `STREAM_MISSING`。
      // 真机现象正是"服务端真答了、token 账也记了，端侧把答好的话整份扔掉还报传输失败"
      // （2026-11-28 21:01 K90：一次点击 → agent_usage 落 4 条 completion 40–93、端侧一句没进屏）。
      // 两种形状都认，是为了哪天封装层改回返回 `Response` 时，这条路不会被同一个坑静默打断第二次。
      final responseBody = r is ResponseBody
          ? r
          : (r is Response ? r.data : null);
      final stream = responseBody is ResponseBody ? responseBody.stream : null;
      if (stream == null) {
        // 连接开出来了却没有正文可读：这条**必须**报错，不许回一个空流
        // （空流在引擎那边等于"模型一个字没说"，又是一次把故障演成沉默）。
        // 留痕带上实际拿到的类型：真机上这次故障就是"封装层返回了什么"没人知道，
        // 只能靠猜；把这一下打出来，下次这类形状问题一行 logcat 就定性。
        // （用 print 不用 developer.log：裸跑 APK 不挂 observatory 时后者一行都进不了 logcat。）
        print('[MB-STREAM] STREAM_MISSING path=$path got=${r.runtimeType}');
        throw const AgentTransportException(
            'STREAM_MISSING', '这条路没把话送回来，再发一次就行。');
      }
      // **必须用流式解码器**，不许 `utf8.decode(每块, allowMalformed: true)`。
      // 汉字 3 字节、emoji 4 字节，而 TCP 分块的边界落在哪儿由网络决定：一块在半个字中间被劈开时，
      // 逐块 decode 会把那半个字**永久**变成 U+FFFD（实测 `你好啊` → `你��啊`），
      // 后面再来半个字也拼不回去。`Utf8Decoder` 把半个字节序列跨块攒住，这才是对的。
      // allowMalformed 保留：真遇到坏字节是替换继续，而不是抛异常掀翻整条流。
      return const Utf8Decoder(allowMalformed: true).bind(stream);
    };

/// 测试接缝：把真实的流式出口暴露给回归测试（2026-11-28 P0 之后补的）。
///
/// 这条路以前**零覆盖**，所以"`ApiClient.send` 已经把 `Response` 拆成 `r.data`"这个坑
/// 一路活到了老板真机上。上一个做这功能的人原话就是「真机上如果 Dio 的流式解码有坑
/// （压缩、分块、charset），我这层测不出来」—— 现在测得出：单测直接拿真的这一个去打
/// 一个本地 HTTP 服务，压缩、分块、半帧、心跳、charset 全在里面钉死。
@visibleForTesting
AgentHttpStreamPost httpStreamPostForTest(ApiClient api) => _httpStreamPost(api);

/// 把 [ApiClient] 的失败换成引擎认识的 [AgentTransportException]，**带着服务端的码**。
///
/// 为什么非要这一层：引擎按 409 护栏 / 413 太长 / 429 忙 / 503 没就绪分码处置（各有一句实话），
/// 而 ApiClient 抛出来的是 `ApiException` —— 以前这里不做转换，`RemoteAgentTransport` 只能把它
/// 归成"连不上服务，请稍后再试"，于是那些分码分支**在真机上一次都没生效过**，
/// 预算护栏被念成网络故障。转换只给 LLM 这一路用；出票/检索/偏好那几路照旧抛 ApiException
/// （它们的失败文案走 [_serverMessage]，那条认的是 DioException）。
AgentHttpPost _withLlmErrorMapping(AgentHttpPost inner) => (path, body) async {
      try {
        return await inner(path, body);
      } on ApiException catch (e) {
        throw AgentTransportException(e.code, e.zh, status: e.status);
      }
    };

AgentHttpStreamPost _withLlmStreamErrorMapping(AgentHttpStreamPost inner) =>
    (path, body) async {
      try {
        return await inner(path, body);
      } on ApiException catch (e) {
        throw AgentTransportException(e.code, e.zh, status: e.status);
      }
    };

/// 装配一个伴创会话（灰度命中时由 `main.dart` 注入 `agentSessionProvider`）。
///
/// `onAnswer` 是 P3 的答题通道（服务端 `POST /v1/intent/:id/answer`）。它不在引擎里，
/// 也不该在 —— 澄清题是意图卡的状态，不是模型循环的状态。**未注入时会话会如实告诉用户
/// "作答通道没接上"**，而不是把点击吞掉：静默失败比明确失败更难被发现。
/// 只有 debug 包为 true：`assert` 在 release 编译期就被裁掉，整段落盘逻辑随之消失。
/// 没直接用 `kDebugMode` 是为了不多 import 一次 foundation（这条依赖路上它不可见，
/// 补一条 import 会白添一个 `unnecessary_import` 告警 —— analyze 的告警池是有人在看数的）。
bool get _debugMode {
  var d = false;
  assert(d = true);
  return d;
}

/// 引擎流式留痕那份盘的**文件名**（唯一真源：落盘那一行、下面注释里的取值命令、以及
/// `test/agent_stream_trace_sink_test.dart` 那条路径判词都从这里取 —— 判词当场比对，
/// 改了哪一头都会红，别再让注释与代码各说一套）。
const String kMbStreamTraceLogFileName = 'mb_stream.log';

/// 这份盘在应用私有目录里的**相对路径**（`run-as` 取它就是写这个相对路径）。
///
/// ⚠️ **别按 `Directory.systemTemp` 的字面去猜 `cache/`**：Flutter 引擎把 `TMPDIR` 指到了应用的
/// `code_cache/`，所以下面那行 `Directory.systemTemp.path` 在 Android 上落的是
/// `/data/user/0/<包名>/code_cache`。2026-12-02 在 K40（`8b1e8747`）实测：
/// `run-as <包名> cat cache/mb_stream.log` 得到 `No such file or directory`，
/// `cat code_cache/mb_stream.log` 才读得出来 —— 旧注释写的正是前者，照它执行就得到一次
/// **假阴性**（"端上什么都没留"），差点把一条真缺陷判成端侧无责。
const String kMbStreamTraceLogAndroidRelPath = 'code_cache/$kMbStreamTraceLogFileName';

/// 把引擎的流式留痕**额外**落一份盘（只在 debug + Android 生效）。
///
/// 为什么要有这个：这次真机 P0 最难的地方不是 bug 本身，是**端上什么话都留不下**。
/// 老板这两台小米都把 MIUI 的「启用日志」关着 —— 2026-12-02 在 K40 实测过两档，两句不是一回事，
/// 别再混着写（旧注释把第一句写成了"什么都读不到"，害得排障的人以为端上没留痕）：
///  · 按 tag 取 —— `adb logcat -d -s flutter` 是 **0 条**：`I/flutter` 那一整路被 MIUI 掐了，
///    `print` 与 `developer.log` 都进不了这个 tag；
///  · 全 buffer 捞 —— `adb logcat -d -b all | grep MB-STREAM` 当时捞到 **4 条**：它不是走
///    `I/flutter` 那个 tag 的，能救急，但 buffer 会被冲掉，**不保靠**，别当唯一取法。
///
/// 于是稳定取法只有这份盘（路径就是上面那个常量，两边由判词钉死，不许各说一套）：
/// `adb -s <目标> exec-out run-as <包名> cat code_cache/mb_stream.log`
///
/// release 包里这一整段被编译期裁掉（`kDebugMode` 是常量），线上不落盘、不新增 IO。
void _installStreamTraceSink() {
  if (!_debugMode || !Platform.isAndroid) return;
  if (_traceSinkInstalled) return;
  _traceSinkInstalled = true;
  try {
    final file = File('${Directory.systemTemp.path}/$kMbStreamTraceLogFileName');
    final outer = agentStreamTrace;
    agentStreamTrace = (msg) {
      outer(msg);
      try {
        file.writeAsStringSync(
            '${DateTime.now().toIso8601String()} $msg\n', mode: FileMode.append);
      } catch (_) {
        // 落盘只是排障辅助，写失败（只读、没空间）绝不能把这一轮带崩。
      }
    };
  } catch (_) {}
}

bool _traceSinkInstalled = false;

AgentSession buildCocreateSession(
  ApiClient api, {
  Future<void> Function(int qIdx, int? optionIdx)? onAnswer,
  AgentEngineConfig config = const AgentEngineConfig(),

  /// 端侧联网检索（`knowledge.web_search`）的授权闸。
  ///
  /// 省略 = 从 [ApiClient] 现取（用户开关 `Prefs.agentWebSearchEnabled` ∧ 服务端运营位
  /// `features.agentWebSearch`，判据唯一：`agentWebSearchAllowed`）。**两个缺省都是关**，
  /// 所以"没配 = 不挂工具"，不是"没配 = 照挂"。要钉这条判词就从这里传
  /// [AgentWebSearchAccess.denied]，或直接准备一份没写过这个偏好的 SharedPreferences。
  AgentWebSearchAccess? webSearchAccess,
}) {
  _installStreamTraceSink();
  final post = _httpPost(api);
  final get = _httpGet(api);

  // ———— 端侧搜索的授权闸（2026-11-30，补那条缺失的把手）————
  // 装配期算一次决定"挂不挂"，会话每回合开头再按同一判据重估一次（见 AgentWebSearchMount）：
  // 会话是启动时装配一次的，而 `/v1/app/config` 可能后到、用户也可能刚在「我的」里拧过开关。
  final webAccess = webSearchAccess ?? AgentWebSearchAccess.ofApi(api);
  final webOn = webAccess.allowed;
  // 检索：服务端唯一通道，App 不直连外部引擎（v5.5.4）。挂上去的这份是**带闸**的网关 ——
  // 闸关着时连 `post` 都不会被调（不是"发出去再被服务端 404 打回"那种假开关）。
  final webGateway =
      gatedWebSearchGateway(post: post, allowed: () => webAccess.allowed);
  final webTool = buildKnowledgeWebSearchTool(gateway: webGateway);
  final webMount =
      AgentWebSearchMount(tool: webTool, access: webAccess);
  // **sync: true** —— 引擎事件经这里转出去，而提问卡那条是会话自己 add 的（同步）。
  // 异步投递会让「提问卡」排在真正的工具事件前面：真机上抓到的
  // `TurnFinished` 早于 `ToolCallRequested`、同一条回复出现两遍，就是这么来的。
  final ctl = StreamController<eng.AgentEvent>.broadcast(sync: true);

  // 出票 / 验票那条通道（v5.9.9.5）。真机上整条断头路就断在这儿：这条从来没建过，
  // 于是模型调完 `music.propose_generate` 回一句「等服务端出确认票」，而那张票永远不来。
  final tickets = AgentProposalClient(
    issue: (body) => post('/v1/agent/proposals', body),
    confirm: (id, ver, hash) =>
        post('/v1/agent/tickets/$id/confirm', {'ver': ver, 'hash': hash}),
    deny: (id) async {
      await post('/v1/agent/tickets/$id/deny', const <String, dynamic>{});
    },
  );

  late final AgentBridgeSession bridge;
  // 任务读数（2026-11-29 小米13 真机之后补的这条通道）。
  //
  // `GET /v1/jobs/:id` 的响应体**就是那一行 job 本身**（契约 §任务：
  // `{id,type,status,progress,note,error:{code,message}}`），没有 `job` 这一层包裹。
  // 原来这里按 `r['job']` 解 —— 于是模型自己调 `job.status` 也**永远**拿到 null，
  // 那条"模型自己看一眼进度"的通道从接上那天起就没通过一次。两种形状都吃得下，
  // 是把这条坑一次填平，而不是再等谁去踩第二遍。
  Future<Map<String, dynamic>?> rawJob(String jobId) async {
    final r = await get('/v1/jobs/${Uri.encodeQueryComponent(jobId)}');
    final inner = r['job'];
    return inner is Map ? Map<String, dynamic>.from(inner) : r;
  }

  // 技能投递层（rank 150）。**提到外面**是因为它有两个消费者：
  //  · 装配（`skillSource:` → 只管**正文**按需取，`load_skill` 命中才打网络）；
  //  · 会话回合开头的**目录**拉取（`AgentSkillsRefresher`，2026-12-01 补的那条断链 ——
  //    以前这里只递正文出口，目录那一半全仓没人拉过，模型于是永远只见 APK 内置那几条）。
  final skillSource = RemoteSkillSource(get: get);
  final engine = buildAgentEngine(
    // LLM 这一路：整段出口 + 流式出口都给，失败换成带码的引擎异常（见 _withLlmErrorMapping）。
    transport: buildAgentTransport(
      post: _withLlmErrorMapping(post),
      streamPost: _withLlmStreamErrorMapping(_httpStreamPost(api)),
    ),
    config: config.withWebSearch(webOn),
    // 技能：目录 + 正文都走服务端投递层（rank 150，改正文不必发版，§4.7 / v5.5.12）
    skillSource: skillSource,
    // 检索：服务端唯一通道，App 不直连外部引擎（v5.5.4）。
    // **按开关注入**（2026-11-30）：关着时连网关都不递进去，`buildAgentEngine` 那道
    // `if (config.webSearchEnabled && webSearch != null)` 于是两道都不成立，还会把别人
    // 预注册进来的那一份注销掉 —— 关着就是注册表层面不存在，schema 一个字节不进 prompt。
    webSearch: webOn ? webGateway : null,
    // 偏好：只存"属于这个用户的口味"，且必须能删（v5.5.16）
    memoryStore: RemoteAgentMemory(
      get: _httpGet(api),
      put: _httpPut(api),
      delete: _httpDelete(api),
    ),
    // ———— 三条**只读**查询通道：装配处过去一个都没挂 ————
    // 条件注册（`if (jobStatus != null) tools.replace(...)`）于是从来没成立过：
    // 模型在真机上只看得见 6 个工具，而内置技能正文又硬性要求它「用 catalog.lookup
    // 返回的词出候选」——技能在要求一件装配上没给它的能力，它只能自己编词。
    // 能挂的先挂上；`catalog.lookup` 服务端**没有**对应路由，不在这里凭空造一条，
    // 那件事归词条目录那条线（已写进汇报）。
    librarySearch: (keyword, limit) async {
      final r = await get('/v1/works?q=${Uri.encodeQueryComponent(keyword)}&limit=$limit');
      return _rows(r['works']).map(_workBrief).toList();
    },
    jobStatus: (jobId) async {
      final j = await rawJob(jobId);
      return j == null ? null : _jobBrief(j);
    },
    intentRead: (intentId) async {
      final r = await get('/v1/intent/${Uri.encodeQueryComponent(intentId)}');
      final c = r['intent'] ?? r['card'] ?? r;
      return c is Map ? Map<String, dynamic>.from(c) : null;
    },
    // 草稿 → 确认票 → 开工。**没有这一个参数，三个 propose 工具就是三个空转的把手。**
    onProposal: (proposal) => bridge._handleProposal(proposal),
    onEvent: (e) {
      if (!ctl.isClosed) ctl.add(e);
    },
  );
  bridge = AgentBridgeSession(
    engine: engine,
    events: ctl.stream,
    onAnswer: onAnswer,
    tickets: tickets,
    // 联网检索的挂载器：会话每回合开头按「用户开关 ∧ 服务端运营位」**现取重估**。
    webSearch: webMount,
    // 技能目录的拉取器：会话每回合开头幂等拉一次（封顶形态压根不注入目录 ⇒ 不给，
    // 省掉一次没有任何人会用到的网络请求）。
    skills: engine.config.skillsEnabled
        ? AgentSkillsRefresher(engine: engine, source: skillSource)
        : null,
    // 交给界面把派出去的每一批盯到真终态（判据与文案全在 `ui/agent_view_model.dart`，
    // 这里只提供读数 —— 屏幕不许自己判 ok，也不许自己拼进度）。
    jobWatch: (jobId) async {
      final j = await rawJob(jobId);
      return j == null ? null : AgentJobSnapshot.fromBody(j);
    },
  );
  return bridge;
}

/// 会话侧的「联网检索」挂载器（2026-11-30，补那条缺失的把手）。
///
/// 为什么装配之外还要有一个它：会话是启动时装配一次的（`main.dart` override
/// `agentSessionProvider`，那一行不归本文件改），而两个条件都是会变的 ——
/// `/v1/app/config` 可能在装配之后才回来，用户也可能在「我的 → 端侧搜索」里刚把开关拧掉。
/// 只按装配期快照挂，就会出现「屏幕上明明写着关，模型那边 schema 里还挂着这把能力」——
/// 那比压根没有开关更糟（老板要的正是"用户能控制"，不是"有个看着像开关的东西"）。
///
/// 于是每回合开头现取现挂一次，与装配期那次是**同一个判据**（`agentWebSearchAllowed`），
/// 不各写一份规则；网关那一层还有第二道闸（`gatedWebSearchGateway`）兜住"快照还挂着、
/// 但此刻闸已关"这种窗口：那时它一个字节都不发出去，并照实回"这次没有真的去搜"。
class AgentWebSearchMount {
  const AgentWebSearchMount({required this.tool, required this.access});

  /// 装配期就构造好的那一份工具（闸在它的网关里，不另造一份没有闸的）。
  final AgentTool tool;

  /// 授权闸（活读，不缓存结果）。
  final AgentWebSearchAccess access;

  /// 按**此刻**的开关把工具挂上/摘掉。幂等：状态没变就什么都不做。
  ///
  /// [capped] = 封顶形态（板块小助手）。它的契约是"不联网"，闸即使在也绝不为它挂上，
  /// 否则一条契约（v5.8.3 单轮 0 题那套）会被用户的一个开关悄悄放宽。
  void sync(AgentToolRegistry registry, {required bool capped}) {
    final want = !capped && access.allowed;
    final present = registry.lookup(kWebSearchToolName) != null;
    if (want && !present) registry.replace(tool);
    if (!want && present) registry.unregister(kWebSearchToolName);
  }
}

/// `/v1/works` 的返回里只挑给模型看的几项（刻意**不带**任何账本字段）。
Map<String, dynamic> _workBrief(Map<String, dynamic> w) => {
      'id': w['id'],
      'title': w['title'],
      if (w['mood'] != null) 'mood': w['mood'],
      if (w['genres'] != null) 'genres': w['genres'],
      if (w['status'] != null) 'status': w['status'],
    };

/// `/v1/jobs/:id` 里只挑进度那几项：进度之外的一律不给模型。
Map<String, dynamic> _jobBrief(Map<String, dynamic> j) => {
      'id': j['id'],
      'status': j['status'],
      if (j['progress'] != null) 'progress': j['progress'],
      if (j['note'] != null) 'note': j['note'],
    };

List<Map<String, dynamic>> _rows(Object? v) => v is List
    ? v.whereType<Map>().map(Map<String, dynamic>.from).toList()
    : const [];

/// 从 HTTP 失败里取**服务端给的那句人话**（服务端文案已过禁词表）。
/// 取不到就换一句不撒谎的兜底：绝不能把 Dio 的英文堆栈念给用户。
String _serverMessage(Object e) {
  if (e is DioException) {
    final d = e.response?.data;
    if (d is Map) {
      final m = d['message'] ?? d['error'];
      if (m is String && m.trim().isNotEmpty) return agentHuman(m);
    }
  }
  return '这一步没交上去，可以再让我提一次。';
}

int? _asInt(Object? v) {
  if (v is int) return v;
  if (v is num) return v.round();
  if (v is String) return int.tryParse(v.trim());
  return null;
}

/// 出票 / 验票的宿主出口（**注入用**：测试塞个假的，就能把「草稿→票→开工」整条跑通，
/// 不必真起服务端）。三个方法各自对应 [agent.js] 里的一条路由。
class AgentProposalClient {
  const AgentProposalClient({required this.issue, required this.confirm, required this.deny});

  /// POST /v1/agent/proposals —— 草稿换确认票（带 auto_confirm 时顺带开工）。
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> body) issue;

  /// POST /v1/agent/tickets/:id/confirm —— 五连校验要票面上的 ver/hash，故一并带上。
  final Future<Map<String, dynamic>> Function(String id, String ver, String hash) confirm;

  /// POST /v1/agent/tickets/:id/deny
  final Future<void> Function(String id) deny;
}

/// 引擎 → 界面的防腐层。引擎事件在这里翻译完，`ui/` 下其余文件只认 UI 自己那套事件。
class AgentBridgeSession
    implements AgentSession, AgentBriefApproval, AgentTicketCapableSession, AgentJobWatchCapableSession {
  AgentBridgeSession({
    required this.engine,
    required Stream<eng.AgentEvent> events,
    this.onAnswer,
    this.tickets,
    this.jobWatch,
    this.webSearch,
    this.skills,
  }) {
    // 订阅只开一次：重复订阅会让同一步在界面上出现两遍（重复出卡那一类 bug 的根）。
    _sub = events.listen(_forward);
    _attachAskTool();
    // 构造时先按**此刻**的开关对齐一次（装配期那次是几毫秒前的读数，用户可能刚好在拧开关）。
    _syncWebSearchTool();
  }

  final AgentEngine engine;
  final Future<void> Function(int qIdx, int? optionIdx)? onAnswer;

  /// 联网检索挂载器（null = 这个会话根本不提供这把能力，永远不挂）。
  final AgentWebSearchMount? webSearch;

  /// 服务端技能目录的拉取器（null = 这个会话不注入技能目录，压根不该打那条路）。
  ///
  /// 为什么挂在这儿而不是装配函数里 fire-and-forget：装配那一刻（`main.dart` 起 App）
  /// 往往还没有 token，目录请求要么 401 要么白打；而**用户开口说的第一句话**才是这条会话
  /// 真正开始的地方。与 [_syncWebSearchTool] 同一个位置、同一个理由 —— 能力清单必须在
  /// 模型第一次看见它之前对齐，差一回合就是"服务端明明下发了，模型却说要什么没有"。
  final AgentSkillsRefresher? skills;

  /// 出票通道。null = 这个会话**没有**开工的能力（灰度未接线，或测试里只看对话）。
  /// 缺它时工具如实回「没有交上去」，界面上也不会出现一颗点了没反应的票面按钮。
  final AgentProposalClient? tickets;

  /// 任务读数通道（`GET /v1/jobs/:id`）。界面拿它把派出去的那一批盯到真终态 ——
  /// 真机上服务端已经写了 `jobs.status=failed`，屏上还挂着「正在办」，就是因为**没人去问**
  /// （WSS 的 `job.done` 这条线智能体没订阅，`job.status` 那个工具又指望模型自己想起来）。
  /// null = 装配没挂这条通道，界面就只留那张回执卡、一次都不许凭空轮询。
  @override
  final AgentJobWatch? jobWatch;

  StreamSubscription<eng.AgentEvent>? _sub;
  /// **sync: true** —— 这条流上的事件顺序就是用户看到的顺序。
  ///
  /// 异步投递会把顺序打乱两回：① 提问卡是会话自己 `add` 的（同步），会插到引擎事件前面；
  /// ② 出票那条 `TicketSettled` 也是在工具执行里 add 的，异步投递会让它落在
  /// `send()` 返回**之后** —— 于是"拍板收尾那句话"先按"还没开工"念了出来，
  /// 半秒后才补一条"已经开始做了"，屏幕上并排两句自相矛盾。
  final _out = StreamController<AgentEvent>.broadcast(sync: true);
  final List<AgentChatMessage> _history = <AgentChatMessage>[];
  String? _sessionId;
  int _turn = 0;
  List<String> handedOff = const [];

  /// 当前挂在界面上的提问卡（qIdx → 题面与候选原文）。留**原文**是为了把点选照字拼回
  /// 一句话给模型：让模型看「我选：1」这种答案，等于让它回头猜自己刚才问了什么。
  final Map<int, _AskCard> _askCards = <int, _AskCard>{};

  /// 用户的点选（qIdx → 候选下标；null = 这题跳过）。齐了才发，见 [_answerAsk]。
  final Map<int, int?> _askPicks = <int, int?>{};

  /// 已经拼好发出去的那批题号：发过之后再收到点击只当没发生，绝不重发第二条。
  Set<int> _askFlushed = <int>{};

  // ── 拍板授权与票面（v5.9.9.5）────────────────────────────────────────────
  /// 用户按过主 CTA 的那一**回合号**（一次性，用完即销）。只有它和当前回合对得上，
  /// 草稿才被允许直接开工 —— 模型没有任何途径把它写成 true：它是界面→会话的一次方法调用，
  /// 不在工具入参里，也不进消息历史。
  int? _grantedTurn;

  /// 引擎自己那条 `AgentTurnFinished` 是否已经转出去过（用来挡住重复的助手气泡）。
  bool _turnFinishedEmitted = false;

  /// 本轮**是否真的跟服务器通过话**（模型回过话、或模型点名要过工具）。
  ///
  /// 它是步骤卡"有没有服务器背书"的依据：`load_skill` 读 APK 内置手册，内容是真返回了，
  /// 但一个字节没出网 —— 把它算成"服务器办成了"就是真机上那排绿卡「办好了」的成因。
  /// 每次 [send] 开头清零，**跨回合不许复用**（上一轮连上过，不代表这一轮连得上）。
  bool _remoteReached = false;

  /// 最近一次 `AgentToolFinished` 的 (callId, toolName)。
  /// 引擎的 `AgentSkillLoaded` 不带 callId，界面那张手册卡要靠这一个才对得上号。
  String? _lastToolCallId;
  String? _lastToolName;

  /// 已发票的 ver/hash（票面按钮点下去时要带；服务端五连校验认的就是这两个值）。
  final Map<String, _TicketCreds> _creds = <String, _TicketCreds>{};

  /// 用户在本会话里说的**第一句**话。草稿里没带灵感描述时拿它兜底 —— 那是用户亲口说的，
  /// 比让模型复述更可信，也让服务端能就地建出一张有内容的任务单（而不是回一句"还不知道做什么"）。
  String? _firstUserText;

  @override
  void grantBriefApproval() => _grantedTurn = _turn;

  @override
  AgentTicketGateway get ticketGateway => _BridgeTicketGateway(this);

  void _emit(AgentEvent e) {
    if (!_out.isClosed) _out.add(e);
  }

  @override
  Stream<AgentEvent> get events => _out.stream;

  /// 把「问用户」这条路挂到引擎上 —— **只在全功能形态**。
  ///
  /// 为什么挂在这儿、而不是在 `buildAgentEngine` 里注册：提问工具恰好是 readOnly，
  /// 而封顶形态（板块小助手）装配时那句 `restrictUser(allow: readOnlyNames())`
  /// 会把**当时在册的**只读工具全数放行进白名单 —— 早注册一步，单轮 0 题的契约
  /// v5.8.3 就被自己人的白名单**误放行**了。这里用 `isCapped` 判据挡在注册之前；
  /// 万一以后有人绕过这条，注册发生在白名单快照之后，它也只是 `isRegisteredButHidden`，
  /// 模型侧一个字节都看不到（两道闸，不靠单点自觉）。
  void _attachAskTool() {
    if (engine.config.isCapped) return;
    engine.registry.replace(buildAskUserTool(onAsk: _onAsk));
  }

  /// 每回合开头把「联网检索」这一项对齐到**此刻**的开关（判据与装配期同一个，见
  /// [AgentWebSearchMount]）。关着时在注册表里就不存在 —— 模型这一轮拿到的能力清单里
  /// 根本没有它，于是既不会调它，也不会出现"调了才发现没开"。
  void _syncWebSearchTool() {
    webSearch?.sync(engine.registry, capped: engine.config.isCapped);
  }

  /// 每回合开头把「服务端技能目录」这一层对齐一次（幂等：拉成功过就一次都不再打）。
  ///
  /// 只在**首回合**等它（[AgentSkillsRefresher.firstTurnBudget] 之内），其余回合放后台跑：
  /// 用户那句话比目录重要，但第一句话值得为它等一小会儿 —— 那是模型第一次看见能力清单的地方。
  /// 拉不到不许吵用户：目录自己会写明「最新配方此刻没取到，以下是设备里已有的版本」。
  Future<void> _syncSkillsCatalog() async {
    final s = skills;
    if (s == null) return;
    await s.ensureLoaded(wait: _turn == 0 ? s.firstTurnBudget : null);
  }

  /// 引擎问的题 → 界面的可点选题卡。
  ///
  /// 只做两件映射：① 按出现顺序补 `q_idx`（0..n-1 连续，作答回填靠它对上）；
  /// ② 每题候选裁到界面装得下的数量 —— `applyQuestions` 会把**整题丢掉**超过 4 项的题
  /// （ui/agent_view_model.dart 里那条「契约 v1：每题 2–4 项」的夹条），
  /// 整题凭空消失比少两个候选更糟：用户会以为助手少问了一件事。
  /// 代价：模型给的第 5 个之后的候选用户看不到（工具侧上限 6，最多裁掉 2 个）。
  Future<void> _onAsk(AgentAskRequest req) async {
    _askCards.clear();
    _askPicks.clear();
    _askFlushed = <int>{};
    final cards = <Map<String, dynamic>>[];
    for (var i = 0; i < req.questions.length; i++) {
      final draft = req.questions[i];
      final options = draft.options.length <= _kUiMaxOptions
          ? List<String>.from(draft.options)
          : draft.options.sublist(0, _kUiMaxOptions);
      final title = _AskCard.titleOf(draft.q, i);
      cards.add({
        'q_idx': i,
        'q': title,
        // 不给 `recommended_idx`：模型没标推荐，硬指一个就是把猜测说成用户该照办的默认值
        // （跳过的语义在会话侧是「都行」，见 [_answerAsk]）。
        // 也不给 `set` 载荷：候选只是词，简报卡的参数仍由模型后续整理，不从卡片字面猜。
        'options': [
          for (var k = 0; k < options.length; k++) {'idx': k, 'label': options[k]},
        ],
      });
      _askCards[i] = _AskCard(title: title, options: options);
    }
    if (_out.isClosed) return;
    // draft.multi 刻意不进卡片：界面一题只落一个选择（answers 是 Map<int,int>），
    // 长成"能多选"的样子却只记一个，比明说一题一个更容易被当成 bug。
    _out.add(NeedsUserAnswer(cards, lead: req.lead));
  }

  /// 界面装得下的候选数（与 `applyQuestions` 那条 `> 4` 的夹条同一个数）。
  static const int _kUiMaxOptions = 4;

  /// 引擎事件 → 界面事件。刻意**不**转发 `AgentReasoningRecorded`（想法永不上屏）。
  void _forward(eng.AgentEvent e) {
    if (_out.isClosed) return;
    if (e is eng.AgentTurnStarted) return _out.add(TurnStarted(turnId: e.turnIndex));
    // 正文两条腿（2026-11-28 真流式）：过程里逐字追加，收尾用整段**覆盖**定稿。
    // 两者必须走不同事件，否则收尾那条会把整段话打印两遍（见 AssistantTextFinal 的成因）。
    if (e is eng.AgentAssistantDelta) {
      // 模型开口了 = 这一轮服务器确实回了话（正文只可能来自上游）。
      _remoteReached = true;
      return _out.add(AssistantTextDelta(e.text));
    }
    if (e is eng.AgentAssistantText) {
      _remoteReached = true;
      return _out.add(AssistantTextFinal(e.text));
    }
    // 「现在在办什么」原样搬引擎写死的那句人话（'正在整理下一步'…），界面不自己编句子。
    if (e is eng.AgentStepStarted) return _out.add(AssistantActivity(e.userLabel));
    if (e is eng.AgentToolStarted) {
      // 走到这一步 = 模型这一轮真的回过话了（工具是它点名要的）。这就是"本轮与服务器通过话"
      // 的依据，步骤卡据此判有没有服务器背书（见 [_remoteReached]）。
      _remoteReached = true;
      // 步骤文案用引擎给的人话 userLabel，绝不把 toolName 递到界面上（§11.5）。
      // `label` 也要带：真机上引擎给「我把这次要做的事列成清单了」，界面上却是一片
      // 「助手正在办一件事」—— 名字在半路被丢了，用户看不出这张卡到底在办什么。
      return _out.add(ToolCallRequested(AgentToolCall(
          id: e.callId, name: e.toolName, label: e.userLabel)));
    }
    if (e is eng.AgentToolFinished) {
      // 记住这一步：紧跟其后的 `AgentSkillLoaded` 是引擎在同一次 `load_skill` 里发的，
      // 它自己不带 callId，界面要靠这一个把"翻出哪一份做法"对到那张卡上。
      _lastToolCallId = e.callId;
      _lastToolName = e.toolName;
      return _out.add(ToolResultReceived(
        toolCallId: e.callId,
        ok: e.ok,
        summary: e.userLabel,
        label: e.userLabel,
        // —— 2026-11-28 离线诚实化：这三行是防腐层欠的 ——
        // `toolName` 让界面能自证（它不信 serverBacked，只信名字）；`serverBacked` 把
        // "本机翻出一段文字"和"服务器真办成了"分开：`load_skill` 读的是 APK 内置手册，
        // 一个字节没出网，它**不是**失败，但也绝不许亮绿灯说「办好了」。
        toolName: e.toolName,
        serverBacked:
            agentToolIsServerBacked(e.toolName, remoteReached: _remoteReached),
      ));
    }
    if (e is eng.AgentSkillLoaded) {
      // 手册卡必须点得出**是哪一份**：这张卡要是永远停在通用那句「我翻出这套做法」上
      // （= 一直没拿到真名，比如正文没取到），就是老板那句「不知所谓」—— 通用句只归
      // "还不知道是哪一份"的那一段，见 `tools/load_skill_tool.dart` 的 kLoadSkillActivityLabel。
      // 只对紧跟着 `load_skill` 的那一条发；其余情况宁可不发，也不给一张对不上号的卡。
      final callId = _lastToolCallId;
      if (callId == null || _lastToolName != AgentRunner.loadSkillToolName) return;
      // 卡要说出"是哪一份"，而内部名一个字符都不许上屏（§11.5，真机 K40 帧
      // `tmp/evidence/k40-labels/crops/AO0-1.png`：屏上念的是《create-pipeline》）。
      // 于是这一跳必须把**两件独立的事实**一并带下来，界面自己一样都不许猜：
      //  · `source`：这份手册来自哪一层（服务端下发 150 / APK 内置 100 / 用户 200）—— 现问真技能层，
      //    别在这儿自己抄一份名单；台账里查不到（会话中途技能被摘掉 / 装配没给技能层）就递 null，
      //    宁可含糊，不许替它认领来路。
      //  · `remote`：**这一趟**到底为这份手册打过 `GET /v1/agent/skills/:name` 没有 ——
      //    由工具在 `ToolResult.data['remote']` 里带上来（源头 `SkillProvider.skillTextOutcome`
      //    那三个分支里唯一出网的那一支），右侧状态字只认它（`agentManualStepTruth`）。
      //    两个字段刻意分开：卡面念哪个中文名归 `source`，右侧念哪一档归 `remote`，
      //    拿"名字在内置表里"去点状态字，就会在"下发那份顶掉同名内置那份"那天念出谎话。
      return _out.add(StepManualLoaded(
        toolCallId: callId,
        skillName: e.skillName,
        deduped: e.deduped,
        source: engine.skills.byName(e.skillName)?.source,
        remote: e.remote,
      ));
    }
    if (e is eng.AgentToolSkipped) {
      // 注意 id 用的是**工具名**（引擎这条没有 callId）：它多半对不上任何已开的步骤，
      // 所以界面侧必须能"没有开头也补一条步骤"，否则这条就被整条丢掉。
      return _out.add(ToolResultReceived(
          toolCallId: e.toolName, ok: false, skipped: true,
          summary: e.userLabel, label: e.userLabel));
    }
    if (e is eng.AgentToolDeprecated) {
      // 模型喊了一个不存在 / 这条路已关的工具：以前这条**根本没转发**，于是模型明明试过、
      // 屏幕上却连一张卡都没有（真机现象之一）。只在首次时转，免得同一句刷屏。
      if (!e.firstTime) return;
      return _out.add(ToolResultReceived(
          toolCallId: 'gone:${e.toolName}', ok: false, skipped: true,
          summary: e.userLabel, label: '这条路现在走不通'));
    }
    if (e is eng.AgentBudgetBlocked) {
      // 出路必须写实：额度按账号累计，新开会话不会清零（v5.5.7 的诚实性口径）
      return _out.add(BudgetExceeded(
        reason: e.userLabel,
        wayOut: '这是护栏不是故障，它按账号算，新开一对话也不会绕过去；可以少出几版，或切回标准创作流程。',
      ));
    }
    if (e is eng.AgentTurnFinished) {
      // awaitingUser 也算办成：题已经挂到用户眼前了，这一轮的沉默是在等人不是在等模型。
      // 报成 ok=false 会让界面把提问那一回合演成"没办成"，用户就找不到刚才是谁在问他。
      final done = e.stopReason == eng.AgentStopReason.completed ||
          e.stopReason == eng.AgentStopReason.awaitingUser;
      // 留痕：真机上遇到过"transport 明明 ok、界面却说没拿到结果"，责任层说不清。
      // 引擎怎么收口、投影判成 ok 没有，就在这里钉死一行。
      agentStreamTrace('turn stop=${e.stopReason} projected_ok=$done '
          'steps=${e.steps} text_chars=${e.text.length}');
      _turnFinishedEmitted = true;
      return _out.add(TurnFinished(
        ok: done,
        reply: e.text,
        usedTool: e.steps > 0,
        mode: e.steps > 0 ? 'llm+rule' : 'rule',
        // 引擎按 transport 收口的那一轮必须让界面认出来：只有这一条能把聊天流换成
        // **离线卡**（而不是挂着一排旧绿卡、底下补一句「没拿到结果」）。
        // 以前这个参数没人填，离线屏在真机上永远出不来。
        transportFailed: e.stopReason == eng.AgentStopReason.transport,
        // 收口的传输码一并带上：界面据此分「真没连上」与「连上了但我们没接住」
        // （后者名单在 `kAgentSelfInflictedCodes`，那一档不亮离线卡 —— 念「连不上」是谎报）。
        transportCode: e.errorCode,
      ));
    }
    // 其余（step/start、skill/loaded、context/compact、circuit_open…）是过程性事件：
    // 界面自己有步骤流呈现策略，这里不硬塞成 UI 事件，免得为"看得见"而编造语义。
  }

  @override
  Future<void> send(String text) async {
    final t = text.trim();
    if (t.isEmpty) return;
    // 用户亲口的第一句话留着兜底：草稿没带灵感描述时用它替模型复述（服务端据此建任务单）。
    _firstUserText ??= t;
    _turnFinishedEmitted = false;
    // **出网之前**先把联网检索这一项按开关对齐（用户开关 ∧ 服务端运营位，现取）。
    // 放在这一行而不是别处：这是本轮模型第一次看见能力清单的地方，清单必须与屏幕上
    // 那颗开关此刻的位置一致 —— 差一回合就是"关了还查"，那一回合的锅没人担得起。
    _syncWebSearchTool();
    // 同一时刻对齐的第二样：服务端下发的技能目录（rank 150 下发层）。
    // 与联网检索并排放在出网之前，是因为两者都是"模型这一轮看见的能力清单"的一部分 ——
    // 清单在请求发出之后才对齐，等于让模型带着过期的能力清单答一句话（那条下发通道
    // 哑了一整天，就是因为它既没人拉、拉了也进不了已经冻结的目录字符串）。
    await _syncSkillsCatalog();
    // 连通性证据**逐轮重估**：上一轮连上过不能替这一轮背书，否则断网之后旧绿卡会一直绿着。
    _remoteReached = false;
    _lastToolCallId = null;
    _lastToolName = null;
    final turn = _turn;
    try {
      final r = await engine.ask(
        sessionId: _sessionId,
        userText: t,
        history: _history,
        turnIndex: _turn,
      );
      // 服务端回传的 session_id 必须带回去（token 用量按会话归因，v5.5.3）
      _sessionId = r.sessionId ?? _sessionId;
      _history.addAll(r.newMessages);
      _turn++;
      // 这一回合的拍板授权到此作废：**一次性**，跨回合不再复用（否则下一轮模型自己
      // 提一句草稿就能顶着"用户已经点过"的名义开工）。
      if (_grantedTurn == turn) _grantedTurn = null;
      if (r.transportError != null || r.budget != null || r.warnings.isNotEmpty) {
        // 降级必须让用户看见：装了却装作一切正常，比降级本身更糟。
        // 但**不许把同一句回复念两遍**：引擎收尾那条 TurnFinished 已经带过 r.text，
        // 这里再带一次，屏幕上就并排出现两条一模一样的人工回复（真机现象之一）。
        //
        // 端侧自伤码那一档（`kAgentSelfInflictedCodes`：连上了、200 也拿到了，我们没接住）
        // 不配挂「理解服务暂时没接上」这句 —— 与点亮离线卡是同一类谎报；引擎自己那条
        // 真空收口（「这次没拿到结果…点重试」）已经把实话和出路都给完了，这里若无新话可说
        // 就**不要再补一条空 TurnFinished**（第二遍空收口 = 同一句「没拿到结果」并排两遍）。
        final selfHit = r.transportCode != null &&
            kAgentSelfInflictedCodes.contains(r.transportCode);
        // **审计那份**原样落痕（`工具名：原因`，带被操作的 id）。2026-12-02 之前这一份被直接
        // 拼进了屏上那行，于是真机上念出来的是「load_skill：正文取用失败：create-pipeline（…）」——
        // 内部名与技能 id 给了用户（§11.5）。今天分叉成两条数据：屏上走下面那份，
        // 这一份留在日志里 —— 它一个字都不许少，`load_skill_tool.dart:107` 的可归因性
        // 全靠这些字（查事故时"是哪一份手册的正文没送达"就得靠它）。
        for (final w in r.warnings) {
          agentStreamTrace('degrade 审计那份（不上屏）· $w');
        }
        final degradedNotice = <String>[
          if (r.transportError != null && !selfHit) '理解服务暂时没接上，你的输入已保留，可稍后重试。',
          if (r.budget != null) '这一轮被预算护栏拦住了。',
          // **屏幕那份**：由工具自己在产生处写好人话（`AgentToolResult.degradationNotice`
          // → `AgentRunResult.degradationNotices`），零内部名、零 raw id、零钱字。
          // 这里**不许**搬 `r.warnings`（那是审计那份），也不许在本文件写正则去删字 ——
          // 老板定过死规矩：端侧不许上屏前用正则删模型/上游的话；"先写脏再洗"是同一类错。
          ...r.degradationNotices,
        ].join(' ');
        final carriesNothingNew = selfHit &&
            _turnFinishedEmitted &&
            r.budget == null &&
            r.warnings.isEmpty &&
            r.degradationNotices.isEmpty;
        if (!carriesNothingNew && !_out.isClosed) {
          _out.add(TurnFinished(
            ok: false,
            // 引擎自己那条 TurnFinished 已经念过 r.text 了（真机上并排两条一模一样的
            // 人工回复就是这么来的）；只有它没发出来时这里才补念一次。
            reply: _turnFinishedEmitted ? null : r.text,
            usedTool: r.steps > 0,
            notice: degradedNotice,
          ));
        }
      }
    } catch (err) {
      if (!_out.isClosed) {
        _out.add(TurnFinished(
            ok: false, notice: '这一轮没跑成：$err。可以直接重试，或切回标准创作流程。'));
      }
    }
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) => _answerAsk(qIdx, optionIdx);

  /// 跳过 = 不给倾向（会话侧写成「都行」）。
  ///
  /// 与 P3 意图卡的「按 recommended_idx 填」刻意不同：提问卡上的推荐是**模型自己**标的，
  /// 跳过还替它选一个，等于把它的猜测包装成用户的决定再喂回它自己。
  @override
  Future<void> skipQuestion(int qIdx) => _answerAsk(qIdx, null);

  /// 攒点选 → 齐了才发一条用户消息。
  ///
  /// 三条规矩，每条都对应一种真会发生的坏味道：
  /// 1. **部分作答绝不抢发**：只答了两题就发出去，模型会照着那两题做，第三题它自己编；
  /// 2. 发出去的是**一条用户消息**（走现有 [send]），不是一条工具回填：
  ///    模型必须看见「用户答了」，才知道这是它上一轮提问的答复；
  /// 3. 发过之后再收到点击只当没发生 —— 最后一题被连点两下不该吐出第二条「我选：…」，
  ///    更不该因为卡片已清空就退回 P3 通道去报"提交通道没接上"（那是用户没做错的错）。
  Future<void> _answerAsk(int qIdx, int? optionIdx) async {
    if (!_askCards.containsKey(qIdx)) {
      if (_askFlushed.contains(qIdx)) return;
      return _legacyAnswer(qIdx, optionIdx); // P3 意图卡的澄清题：那条路一字不变
    }
    _askPicks[qIdx] = optionIdx; // 改主意就覆盖，齐了之前一条都不发
    if (_askPicks.length < _askCards.length) return;
    final text = _composeAskAnswer();
    _askFlushed = _askPicks.keys.toSet();
    _askCards.clear();
    _askPicks.clear();
    if (text.isEmpty) return;
    await send(text);
  }

  /// 把点选拼成一句话。确切形状：`我选：情绪基调＝安静专注；谁来唱＝纯音乐；曲风＝氛围电子`
  /// —— 题面与候选都用**卡片上的原文**，跳过的题写「都行」。
  String _composeAskAnswer() {
    final parts = <String>[];
    for (final entry in _askCards.entries) {
      if (!_askPicks.containsKey(entry.key)) return ''; // 保险：没齐不发（调用处已判一次）
      final pick = _askPicks[entry.key];
      parts.add('${entry.value.title}＝${entry.value.labelOf(pick)}');
    }
    return '我选：${parts.join('；')}';
  }

  /// P3 的答题通道（澄清题属于意图卡的状态，不是模型循环的状态）—— 原有行为一字不变。
  Future<void> _legacyAnswer(int qIdx, int? optionIdx) async {
    if (onAnswer == null) {
      if (!_out.isClosed) {
        _out.add(const TurnFinished(ok: false,
            notice: '澄清题的提交通道还没接上，请在创作页里作答或直接打字告诉我。'));
      }
      return;
    }
    await onAnswer!(qIdx, optionIdx);
  }

  /// 宿主收到草稿的唯一入口（装配处把它接到 `buildAgentEngine(onProposal:)` 上）。
  ///
  /// 生产里 `agent_config` 只认那个回调，测试要从外面把同一条路径走一遍，故开这个口 ——
  /// 刻意只给测试用：**别**在界面侧调它，界面永远只通过"用户点了哪颗钮"参与。
  @visibleForTesting
  Future<AgentProposalReceipt?> handleProposal(AgentProposal p) => _handleProposal(p);

  // ── 草稿 → 确认票 → 开工（v5.9.9.5）──────────────────────────────────────
  ///
  /// 这是那条断头路的接头处：`music.propose_*` 工具把结构化草稿交到这里，这里送去服务端
  /// 换一张真票，并把票**推到界面上**。三种结果各回各的实话（见 `_proposalNote`）：
  ///  · 通道没接上（`tickets == null`）→ 回 null，工具说「没有交上去」；
  ///  · 用户已拍过板（本回合按过主 CTA）→ 带 `auto_confirm` 让服务端验票开工；
  ///  · 没拍过板 → 只发票，界面上长出「就按这张票办」那颗钮。
  ///
  /// **绝不**在这里替用户宣布"已开始做"：`executed` 只认服务端回的那个字段，
  /// 而界面上「已经开始做了」那句话只认 [TicketSettled] 里的 job 编号。
  Future<AgentProposalReceipt?> _handleProposal(AgentProposal p) async {
    final client = tickets;
    if (client == null) return null;
    final payload = <String, dynamic>{...p.payload};
    final idea = '${payload['scene_desc'] ?? ''}'.trim();
    if (idea.isEmpty && _firstUserText != null) {
      // 草稿没带灵感就用用户亲口那句：服务端要靠它建任务单，也比让模型复述更可信。
      payload['scene_desc'] = _firstUserText;
    }
    final auto = _grantedTurn != null && _grantedTurn == p.turnIndex;
    try {
      final r = await client.issue({
        'action': p.action,
        'payload': payload,
        if (p.sessionId != null && p.sessionId!.trim().isNotEmpty) 'session_id': p.sessionId,
        if (p.reason.trim().isNotEmpty) 'reason': p.reason,
        if (auto) 'auto_confirm': true,
      });
      final t = r['ticket'] is Map ? Map<String, dynamic>.from(r['ticket'] as Map) : const <String, dynamic>{};
      final id = '${t['ticket_id'] ?? ''}'.trim();
      if (id.isEmpty) {
        return const AgentProposalReceipt(
          status: AgentProposalStatus.failed,
          error: '服务端没给回确认票，这一步没有交上去。',
        );
      }
      final params = t['params'] is Map
          ? Map<String, dynamic>.from(t['params'] as Map)
          : const <String, dynamic>{};
      final count = _asInt(params['count']);
      final sec = _asInt(params['sec']);
      final executed = r['executed'] == true;
      final jobId = ('${r['job_id'] ?? t['job_id'] ?? ''}').trim();
      final intentId = ('${r['intent_id'] ?? t['intent_id'] ?? ''}').trim();
      final reply = '${r['reply'] ?? ''}'.trim();
      _creds[id] = _TicketCreds(
        ver: '${t['ver'] ?? ''}',
        hash: '${t['hash'] ?? ''}',
        action: p.action,
      );
      _emit(TicketIssued(
        AgentTicketInfo(
          id: id,
          actionLabel: _ticketActionLabel(p.action),
          diff: '${t['diff'] ?? ''}',
          minutes: _asInt(t['minutes']),
          status: executed ? 'succeeded' : 'pending',
          count: count,
          sec: sec,
          jobId: jobId.isEmpty ? null : jobId,
        ),
        startedWork: executed,
      ));
      if (executed) {
        _emit(TicketSettled(
          ticketId: id,
          jobId: jobId.isEmpty ? null : jobId,
          intentId: intentId.isEmpty ? null : intentId,
          count: count,
          sec: sec,
          reply: reply.isEmpty ? null : reply,
        ));
      }
      return AgentProposalReceipt(
        status: executed ? AgentProposalStatus.executed : AgentProposalStatus.pending,
        ticketId: id,
        jobId: jobId.isEmpty ? null : jobId,
        intentId: intentId.isEmpty ? null : intentId,
        count: count,
        sec: sec,
        diff: '${t['diff'] ?? ''}',
        minutes: _asInt(t['minutes']),
      );
    } catch (e) {
      // 服务端退回（参数不合格 / 还没定下要做什么 / 这条路不归智能体管）：
      // 把它那句话原样带回给模型转告用户，不演成"在等你确认"。
      return AgentProposalReceipt(status: AgentProposalStatus.failed, error: _serverMessage(e));
    }
  }

  static String _ticketActionLabel(String action) {
    switch (action) {
      case 'music.propose_generate':
        return '开始做这首歌';
      case 'music.propose_card_patch':
        return '改这张任务单';
      default:
        return '按这张票办一件事';
    }
  }

  /// 票面通道给界面用（`agentTicketGatewayProvider` 默认从会话身上取到这个）。
  Future<void> _confirmTicket(String id) async {
    final client = tickets;
    final creds = _creds[id];
    if (client == null || creds == null) {
      throw StateError('这张票的凭据不在了，请让助手再提一次');
    }
    final r = await client.confirm(id, creds.ver, creds.hash);
    final jobId = ('${r['job_id'] ?? ''}').trim();
    final params = r['params'] is Map
        ? Map<String, dynamic>.from(r['params'] as Map)
        : const <String, dynamic>{};
    _emit(TicketSettled(
      ticketId: id,
      jobId: jobId.isEmpty ? null : jobId,
      intentId: ('${r['intent_id'] ?? ''}').trim().isEmpty ? null : '${r['intent_id']}'.trim(),
      count: _asInt(params['count']),
      sec: _asInt(params['sec']),
      reply: '${r['reply'] ?? ''}'.trim().isEmpty ? null : '${r['reply']}'.trim(),
    ));
  }

  Future<void> _denyTicket(String id) async {
    final client = tickets;
    if (client == null) throw StateError('确认通道没接上');
    await client.deny(id);
    _creds.remove(id);
  }

  Future<void> dispose() async {
    await _sub?.cancel();
    _askCards.clear();
    _askPicks.clear();
    _askFlushed = <int>{};
    await _out.close();
  }
}

/// 一张挂在界面上的题：留题面与候选**原文**，是为了把点选照字拼回一句话给模型。
/// 一张已发票在端上留下的凭据（点「就按这张票办」时要带 ver/hash 去验）。
class _TicketCreds {
  const _TicketCreds({required this.ver, required this.hash, required this.action});
  final String ver;
  final String hash;
  final String action;
}

/// 界面 ↔ 票面的窄通道（`AgentUiController.confirmTicket/denyTicket` 走这里）。
class _BridgeTicketGateway implements AgentTicketGateway {
  _BridgeTicketGateway(this._s);
  final AgentBridgeSession _s;

  @override
  Future<void> confirm(String ticketId) => _s._confirmTicket(ticketId);

  @override
  Future<void> deny(String ticketId) => _s._denyTicket(ticketId);
}

class _AskCard {
  const _AskCard({required this.title, required this.options});

  final String title;
  final List<String> options;

  /// 点选 → 用户那句话里的值。null（跳过）写「都行」：
  /// 它是"我不挑"的意思，不是"按推荐的来"，模型据此知道这里得它自己按常规定。
  String labelOf(int? idx) {
    if (idx == null) return '都行';
    if (idx < 0 || idx >= options.length) return '都行';
    return options[idx];
  }

  /// 题面进用户消息前去掉模型爱手写在前面的「1. / 2、/ 3）」和结尾的问号冒号：
  /// 拼出来是「我选：情绪基调＝安静专注」，不是「我选：1. 情绪基调？＝安静专注」。
  static String titleOf(String raw, int fallbackIdx) {
    var s = raw.trim();
    s = s.replaceFirst(RegExp(r'^\s*[（(\[【]?\s*\d+\s*[.、．:：)）\]]\s*'), '');
    s = s.replaceFirst(RegExp(r'[？?。！!：:；;，,\s]+$'), '');
    s = s.trim();
    return s.isEmpty ? '第 ${fallbackIdx + 1} 件事' : s;
  }
}

// ———— 业务页「助手」入口：灰度命中直达智能体（老大），未命中回现网弹层 ————

/// 「去伴创」的请求位。root_shell 监听它把底部 tab 切到第 4 槽位。
///
/// 为什么是"请求位"而不是直接暴露 `setTab(i)`：跳转是**产品决定**，不该让各板块
/// 想跳哪就跳哪（那会退化成人人可写的导航栈）。这里只提供"去伴创"这一个动作。
final cocreateJumpRequestProvider = StateProvider<int>((ref) => 0);

/// 板块小助手入口（灰度分流）。
///
/// 灰度未命中 → **原样**打开现网那个 sheet，一行行为都不变（红线：规则模式永远可用）；
/// 命中 → 打开封顶形态的小助手：单轮、不问三题、答不了必须显式上交并给去向。
/// 上交后由本函数负责"收起弹层 + 请求跳伴创"，界面层不偷偷跳 tab（agent-ui 的约定）。
Future<void> openPanelAssistant(
  BuildContext context, {
  required String panelId,
  required bool cocreateEnabled,
  required Future<void> Function() legacy,
}) async {
  if (!cocreateEnabled) return legacy();
  // 灰度命中：直接进智能体（老大）。层级只有一个方向 —— 用户搞不清楚时点到的是能干活的
  // 那个，而不是只能接待的那个小助理。小助理不当下沉的垃圾桶，也不当门面。
  // 去之前先把「你在问哪一页」带过去，智能体开场就知道上下文，不用用户重述一遍。
  final ref = ProviderScope.containerOf(context, listen: false);
  ref.read(agentPanelContextProvider.notifier).state = panelId;
  ref.read(cocreateJumpRequestProvider.notifier).state++;
}

/// 从业务页带过来的「我在问哪一页」。智能体开场读它，用户不必重述位置。
final agentPanelContextProvider = StateProvider<String?>((ref) => null);
