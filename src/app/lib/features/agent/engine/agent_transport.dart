/// 端侧智能体的 LLM 传输层（纯 Dart，禁止 import material —— 方案 §11.1）。
///
/// 契约（方案 §3.2 / v5.5.3）：App **只跟自己 server 说话**。
/// 唯一出口是服务端代理 `POST /v1/agent/llm`，请求体
/// ```json
/// { "session_id": String?, "turn_index": int,
///   "messages": [{"role","content"}],
///   "tools": [{"type":"function","function":{"name","description","parameters"}}],
///   "tool_choice": "auto", "max_tokens": int }
/// ```
/// 响应是 OpenAI 形状：
/// ```json
/// {"choices":[{"message":{"content","reasoning","tool_calls":[...]},
///              "finish_reason":"tool_calls"|"stop"}],
///  "usage":{"prompt_tokens","completion_tokens",
///           "completion_tokens_details":{"reasoning_tokens"}}}
/// ```
///
/// ⚠️ **思考模型的关键陷阱（本项目已实测确认，方案附录 A）**：
/// 模型决定调用工具时 `content` 为 `null`，想法整体落在 `reasoning`。
/// 因此 [AgentLlmReply.content] **只**取 `message.content`，
/// [AgentLlmReply.reasoning] **只**作可折叠的过程留痕 ——
/// 绝不允许 `content ?? reasoning` 这类兜底（那是 `prompts/intent.js:39`
/// 那句临时补丁的成因，会把独白当回复呈现给用户）。
library;

import 'dart:async';
import 'dart:convert';

import 'agent_messages.dart';
import 'agent_offline_copy.dart';

/// 流式通路的结构化留痕（2026-11-28 真机 P0 之后补的）。
///
/// 那次故障的荒谬之处：真机上转圈、报"理解服务没接上"，而**没有任何一处留下它到底为什么断**
/// —— 异常被翻成一句人话给用户看，端上日志里一个字没有，于是只能靠猜。这条留痕只写事实：
/// 首字耗时、收到几帧、断在哪、什么码。上游英文原文不进这里（那是服务端日志的活）。
///
/// 为什么是 `print` 而不是 `dart:developer` 的 `log()`：后者要挂着 observatory 才出得来，
/// 而验收就是在真机上裸跑 APK + `adb logcat`（真机实测：`log()` 一行都捞不到）。
/// `print` 会进 logcat 的 `flutter` tag，`adb logcat -s flutter | grep MB-STREAM` 直接能读。
/// 留痕的去向。**默认 `print`**（`adb logcat -s flutter` 能读到）。
///
/// 为什么做成可换的：真机上撞到一个更坑的事 —— 老板这台小米把 MIUI 的「启用日志」关着，
/// `adb logcat -d -b all` 里**一行 `I/flutter` 都没有**（实测 grep = 0）。于是端上哪怕把
/// 原因打在屏幕上给用户看了，日志里依旧什么也没有，只能靠猜。宿主层（bootstrap）在 debug 包
/// 里会把同一个 sink 再接一份到应用自己的缓存目录，`run-as` 直接 cat 得出来。
///
/// 引擎这边只认一个函数指针，不 import `dart:io`：纯度不破，测试里换个 sink 就能断言留痕内容。
void Function(String) agentStreamTrace = _defaultTrace;

void _defaultTrace(String msg) => print('[MB-STREAM] $msg');

void _trace(String msg) => agentStreamTrace(msg);

/// 一次回合的 token 计量（成本闸门的输入，方案 §3.6）。
class AgentUsage {
  const AgentUsage({
    this.promptTokens = 0,
    this.completionTokens = 0,
    this.reasoningTokens = 0,
  });

  final int promptTokens;
  final int completionTokens;

  /// `completion_tokens_details.reasoning_tokens`：思考模型的真实思考开销。
  final int reasoningTokens;

  int get totalTokens => promptTokens + completionTokens;

  static const AgentUsage zero = AgentUsage();

  factory AgentUsage.fromJson(Map<String, dynamic>? json) {
    if (json == null) return zero;
    final details = json['completion_tokens_details'];
    return AgentUsage(
      promptTokens: _asInt(json['prompt_tokens']),
      completionTokens: _asInt(json['completion_tokens']),
      reasoningTokens: details is Map
          ? _asInt(details['reasoning_tokens'])
          : _asInt(json['reasoning_tokens']),
    );
  }

  AgentUsage operator +(AgentUsage other) => AgentUsage(
        promptTokens: promptTokens + other.promptTokens,
        completionTokens: completionTokens + other.completionTokens,
        reasoningTokens: reasoningTokens + other.reasoningTokens,
      );

  Map<String, dynamic> toJson() => {
        'prompt_tokens': promptTokens,
        'completion_tokens': completionTokens,
        'reasoning_tokens': reasoningTokens,
        'total_tokens': totalTokens,
      };

  @override
  String toString() =>
      'prompt=$promptTokens completion=$completionTokens reasoning=$reasoningTokens';
}

/// `choices[0].finish_reason`。
enum AgentFinishReason { stop, toolCalls, length, contentFilter, error, unknown }

/// 一次回合的模型返回。
class AgentLlmReply {
  /// ⚠️ [content] 与 [reasoning] 分道：构造时**不得**互相兜底。
  /// 用 [AgentLlmReply.fromOpenAi] 解析真实响应即自动守住这条。
  const AgentLlmReply({
    this.content = '',
    this.reasoning = '',
    this.toolCalls = const [],
    this.finishReason = AgentFinishReason.stop,
    this.usage = AgentUsage.zero,
    this.hasContentField = true,
    this.sessionId,
  });

  /// 服务端创建/复用的智能体会话 id（`session_id`）。
  ///
  /// 端侧**必须带它回传**：token 用量按会话归因，预算护栏也按会话累计。
  final String? sessionId;

  /// 模型给的正经回复（`message.content`）。思考模型调工具时为空串 —— 这是正常，不是缺数据。
  final String content;

  /// 模型的思考留痕（`message.reasoning`）。**只能折叠展示，不得当回复、不得回填模型**。
  final String reasoning;

  final List<AgentToolCallDto> toolCalls;
  final AgentFinishReason finishReason;
  final AgentUsage usage;

  /// 响应里 `content` 键是否存在过（null 与 "" 的区分留给诊断用）。
  final bool hasContentField;

  bool get wantsTools => toolCalls.isNotEmpty;
  bool get hasContent => content.trim().isNotEmpty;
  bool get hasReasoning => reasoning.trim().isNotEmpty;
  bool get truncated => finishReason == AgentFinishReason.length;

  /// 从服务端代理的 OpenAI 形状解析。容错：`choices` 缺失/为空一律按空回复 + error。
  factory AgentLlmReply.fromOpenAi(Map<String, dynamic> json) {
    final choices = json['choices'];
    if (choices is! List || choices.isEmpty) {
      return const AgentLlmReply(finishReason: AgentFinishReason.error);
    }
    final first = choices.first;
    final Map<String, dynamic> choice =
        first is Map ? Map<String, dynamic>.from(first) : const {};
    final messageRaw = choice['message'];
    final Map<String, dynamic> message = messageRaw is Map
        ? Map<String, dynamic>.from(messageRaw)
        : const {};

    // —— 唯一取值口：content 只来自 content，reasoning 只来自 reasoning ——
    final contentRaw = message['content'];
    final reasoningRaw = message['reasoning'] ?? message['reasoning_content'];

    final calls = <AgentToolCallDto>[];
    final rawCalls = message['tool_calls'];
    if (rawCalls is List) {
      for (var i = 0; i < rawCalls.length; i++) {
        final c = rawCalls[i];
        if (c is! Map) continue;
        final dto =
            AgentToolCallDto.fromJson(Map<String, dynamic>.from(c), index: i);
        if (dto.name.isNotEmpty) calls.add(dto);
      }
    }

    return AgentLlmReply(
      sessionId: json['session_id'] == null ? null : '${json['session_id']}',
      content: contentRaw == null ? '' : '$contentRaw',
      reasoning: reasoningRaw == null ? '' : '$reasoningRaw',
      toolCalls: calls,
      finishReason: finishReasonFromWire(choice['finish_reason']),
      usage: AgentUsage.fromJson(
          json['usage'] is Map ? Map<String, dynamic>.from(json['usage'] as Map) : null),
      hasContentField: message.containsKey('content'),
    );
  }

  static AgentFinishReason finishReasonFromWire(Object? raw) =>
      switch ('${raw ?? ''}') {
        'stop' => AgentFinishReason.stop,
        'tool_calls' => AgentFinishReason.toolCalls,
        'length' => AgentFinishReason.length,
        'content_filter' => AgentFinishReason.contentFilter,
        'error' => AgentFinishReason.error,
        _ => AgentFinishReason.unknown,
      };
}

/// 一次模型请求（与 §3.2 请求体逐字对齐）。
class AgentLlmRequest {
  const AgentLlmRequest({
    this.sessionId,
    required this.turnIndex,
    required this.messages,
    this.tools = const [],
    this.toolChoice = 'auto',
    this.maxTokens = 1024,
    this.thinkingEnabled = false,
    this.streaming = false,
  });

  final String? sessionId;
  final int turnIndex;
  final List<AgentChatMessage> messages;

  /// 机械导出的工具 schema：`[{"type":"function","function":{name,description,parameters}}]`。
  /// 执行体永不进这里（方案 §3.3 白名单纪律）。
  final List<Map<String, dynamic>> tools;
  final String toolChoice;
  final int maxTokens;

  /// 是否让模型先思考再答（默认【关】）。
  /// 关的理由是实测：这条线一发思考 47–48 秒，而用户在等的只是一句回话；服务端又把超时
  /// 写死成 30s，于是【会思考的模型 + 30s 超时】必然被掐成一轮空话。真要动脑的动作再显式打开。
  final bool thinkingEnabled;

  /// 是否要真流式（服务端带 `stream:true` 时走 `text/event-stream`）。
  /// 默认关：不带这个键 = 服务端今天那条整段通路，老行为一字不变（向后兼容靠这一条）。
  final bool streaming;

  Map<String, dynamic> toJson() => {
        'session_id': sessionId,
        'turn_index': turnIndex,
        'messages': messages.map((m) => m.toJson()).toList(),
        // **空工具集不要发 `tools: []`**（2026-11-28 实测：vLLM 对 `tools: []` 直接 400
        // 「must not be an empty array」）。服务端也会把空数组丢掉，但那是第二道闸 ——
        // 端侧本来就不该把"这一轮没有能力可用"发成"有一个空能力"。
        if (tools.isNotEmpty) 'tools': tools,
        if (tools.isNotEmpty) 'tool_choice': toolChoice,
        'max_tokens': maxTokens,
        'thinking': thinkingEnabled,
        if (streaming) 'stream': true,
      };
}

/// 传输层接缝：单测在此塞假实现喂响应形状（对齐 V35-㉟ 的做法）。
abstract class AgentTransport {
  Future<AgentLlmReply> complete(AgentLlmRequest request);
}

/// **可选能力**：能真流式的传输才实现它。
///
/// 为什么不直接往 [AgentTransport] 上加一个 `completeStream`：那是 `implements` 的接口面，
/// 加一个方法就把所有既有假实现（`_ScriptedTransport` 等）一起编不过 —— 那等于用一次改造
/// 绑架别人的测试。能力接口 + 运行时判型，让"支持流式"是一个**加分项**而不是准入门槛：
/// 不支持的传输照旧走 [AgentTransport.complete]，引擎不因此少一个字。
abstract class AgentStreamingCapable {
  /// [onDelta] 每来一帧正文增量就调一次（**只含正文**，思考增量绝不进这里）。
  /// 返回值与整段通路**逐字同形**（[AgentLlmReply]），调用方可以在两条路之间自由切换。
  Future<AgentLlmReply> completeStream(AgentLlmRequest request, AgentDeltaSink? onDelta);
}

/// 正文增量回调。刻意用 typedef 而不是 `void Function(String)` 裸写：这条线一旦签名变了，
/// 编译期就要在**所有**接线点报错，而不是等运行时"半个字没显示"。
typedef AgentDeltaSink = void Function(String delta);


/// 真实 HTTP 出口由宿主注入 —— 引擎不认识 Dio，也不认识 token。
///
/// UI 层的接线只有一行（沿用 App 现有 token 机制：`ApiClient.http` 的
/// Bearer 拦截器 + 401 单飞刷新，见 `core/api_client.dart`，本文件不改它）：
/// ```dart
/// RemoteAgentTransport(
///   post: (path, body) async =>
///       Map<String, dynamic>.from(await api.send(() => api.http.post(path, data: body)) as Map),
/// );
/// ```
typedef AgentHttpPost = Future<Map<String, dynamic>> Function(
    String path, Map<String, dynamic> body);

/// GET 出口（技能目录 / 偏好读取）。宿主沿用现有 token 机制注入。
typedef AgentHttpGet = Future<Map<String, dynamic>> Function(String path);

/// PUT 出口（偏好写入）。
typedef AgentHttpPut = Future<Map<String, dynamic>> Function(
    String path, Map<String, dynamic> body);

/// DELETE 出口（偏好删除 —— 用户能抹掉自己被记下的口味）。
typedef AgentHttpDelete = Future<Map<String, dynamic>> Function(String path);

/// 流式出口：宿主只负责"把这个 POST 的响应体按到达顺序吐成一段段文本"，
/// **SSE 帧的拆解在引擎里**（[AgentSseStream]）。
///
/// 为什么切在这儿：引擎不认识 Dio（方案 §3.4），而宿主给一条 `Stream<String>` 就够了
/// （Dio 那边是 `Response<ResponseBody>.stream` 过一遍 utf8 decode）。好处是单测可以直接喂
/// 一串 `data: {...}\n\n` 字符串，把"分片能不能拼成整段"这件事钉在纯 Dart 层，不必起服务端。
typedef AgentHttpStreamPost = Future<Stream<String>> Function(
    String path, Map<String, dynamic> body);

/// 服务端 `/v1/agent/llm` 流式通路的一帧（每帧一行 `data: {json}`）。
///
/// 协议（与服务端 `api/agent.js` 的 `streamLlmTurn` 逐字对齐）：
///  · `{"t":"session","session_id"}` —— 建立连接后第一帧，端侧据此尽早认下会话；
///  · `{"t":"delta","text"}`          —— **只有正文**增量；思考留在服务端，永不进这条流；
///  · `{"t":"done","session_id","message":{content,reasoning,tool_calls?},
///     "finish_reason","usage"}`      —— 收尾定稿：全文 / 工具调用 / 读数都以它为准；
///  · `{"t":"error","code","message","status?"}` —— 失败照实说。
///
/// 为什么 `done` 要再带一遍全文而不只带"收完了"：分片可能因为代理重试/日志截断而少一帧，
/// 定稿必须能从服务端那一份重铺，而不是把缺的那截永远留在用户的屏幕上。
class AgentStreamFrame {
  const AgentStreamFrame(this.type, this.json);

  final String type;
  final Map<String, dynamic> json;

  static const String session = 'session';
  static const String delta = 'delta';
  static const String done = 'done';
  static const String error = 'error';
}

/// SSE 拆帧器（`data:` 行 → JSON；注释行/心跳/坏帧忽略）。
///
/// 刻意**不**在坏帧上抛：一行坏 JSON 掀翻整轮对话，比丢掉那一帧糟糕得多（服务端同样这么判）。
class AgentSseStream {
  final _buf = StringBuffer();

  /// 喂一段原始文本，吐出**完整**帧（不完整的留在缓冲里等下一段）。
  List<AgentStreamFrame> feed(String chunk) {
    final out = <AgentStreamFrame>[];
    _buf.write(chunk);
    final s = _buf.toString();
    var start = 0;
    while (true) {
      final nl = s.indexOf('\n', start);
      if (nl < 0) break;
      final line = s.substring(start, nl).replaceFirst('\r', '').trim();
      start = nl + 1;
      if (line.isEmpty || !line.startsWith('data:')) continue; // 心跳 `: ping` 与 event: 行
      final payload = line.substring(5).trim();
      if (payload.isEmpty || payload == '[DONE]') continue;
      final decoded = _json(payload);
      if (decoded == null) continue;
      final t = decoded['t'];
      if (t is String && t.isNotEmpty) out.add(AgentStreamFrame(t, decoded));
    }
    _buf.clear();
    if (start < s.length) _buf.write(s.substring(start));
    return out;
  }

  Map<String, dynamic>? _json(String raw) {
    try {
      final v = jsonDecode(raw);
      return v is Map ? Map<String, dynamic>.from(v) : null;
    } catch (_) {
      return null;
    }
  }
}

/// 流式回包的累积器：把分片拼成与整段通路**逐字同形**的 [AgentLlmReply]。
///
/// 两件事分开管，是这次最容易做错的两处：
///  ① **正文**是增量：`delta.text` 边到边拼、边到边上屏；`done.message.content` 若带了全文，
///     以它为准覆盖（定稿），二者必须可比对（单测就钉这一条）。
///  ② **工具调用**是整份：服务端在收尾帧一次性带回，绝不允许"因为流式就把工具弄丢"。
///     判定"这一轮有没有工具"只看 `done` 里的这一份 + `finish_reason`，不看正文长没长出来。
class AgentStreamAccumulator {
  AgentStreamAccumulator();

  final _content = StringBuffer();
  final _reasoning = StringBuffer();
  String? sessionId;
  AgentFinishReason finishReason = AgentFinishReason.unknown;
  AgentUsage usage = AgentUsage.zero;
  List<AgentToolCallDto> toolCalls = const [];
  int deltaCount = 0;
  bool sawDone = false;
  bool sawError = false;
  String? errorCode;
  String? errorMessage;
  int? errorStatus;

  bool get hasAnything => _content.isNotEmpty || toolCalls.isNotEmpty;

  /// 应用一帧。返回本帧新增的正文（只有 delta 帧非空），供调用方直接上屏。
  String apply(AgentStreamFrame f) {
    switch (f.type) {
      case AgentStreamFrame.session:
        sessionId = _str(f.json['session_id']) ?? sessionId;
        return '';
      case AgentStreamFrame.delta:
        final t = _str(f.json['text']) ?? '';
        if (t.isEmpty) return '';
        _content.write(t);
        deltaCount++;
        return t;
      case AgentStreamFrame.done:
        sawDone = true;
        sessionId = _str(f.json['session_id']) ?? sessionId;
        finishReason = AgentLlmReply.finishReasonFromWire(f.json['finish_reason']);
        usage = AgentUsage.fromJson(f.json['usage'] is Map
            ? Map<String, dynamic>.from(f.json['usage'] as Map)
            : null);
        final m = f.json['message'];
        if (m is Map) {
          // 定稿以服务端那份为准：分片少一帧也不该把缺口留在屏幕上。
          final full = m['content'];
          if (full is String && full.isNotEmpty) {
            _content
              ..clear()
              ..write(full);
          }
          final r = m['reasoning'] ?? m['reasoning_content'];
          if (r is String && r.isNotEmpty) {
            _reasoning
              ..clear()
              ..write(r);
          }
          final calls = m['tool_calls'];
          if (calls is List) {
            toolCalls = <AgentToolCallDto>[
              for (var i = 0; i < calls.length; i++)
                if (calls[i] is Map)
                  ...[
                    AgentToolCallDto.fromJson(Map<String, dynamic>.from(calls[i] as Map), index: i)
                  ],
            ].where((c) => c.name.isNotEmpty).toList(growable: false);
          }
        }
        return '';
      case AgentStreamFrame.error:
        sawError = true;
        errorCode = _str(f.json['code']) ?? 'INTERNAL';
        errorMessage = _str(f.json['message']) ?? '这一轮没跑成';
        final st = f.json['status'];
        errorStatus = st is int ? st : int.tryParse('$st');
        return '';
      default:
        return ''; // 未知帧型：忽略但**不吞**——收尾的 done/error 判据会替我们兜住
    }
  }

  /// 收尾成整段通路同形的回包。`done` 与 `error` 都没见过 = 连接半路断了，
  /// **不许**把"说到一半"演成"说完了"：调用方据此报错，别在这里装成功。
  AgentLlmReply? toReply() {
    if (!sawDone) return null;
    final content = _content.toString();
    final calls = toolCalls;
    return AgentLlmReply(
      sessionId: sessionId,
      content: content,
      reasoning: _reasoning.toString(),
      toolCalls: calls,
      finishReason: calls.isNotEmpty && finishReason != AgentFinishReason.toolCalls
          ? AgentFinishReason.toolCalls
          : finishReason,
      usage: usage,
      hasContentField: content.isNotEmpty,
    );
  }

  static String? _str(Object? v) => v == null ? null : '$v';
}

/// 走服务端代理 `POST /v1/agent/llm` 的传输实现。
class RemoteAgentTransport implements AgentTransport, AgentStreamingCapable {
  RemoteAgentTransport({
    required AgentHttpPost post,
    this.path = '/v1/agent/llm',
    this.timeout = const Duration(seconds: 60),
    this.maxAttempts = 2,
    AgentHttpStreamPost? streamPost,
    this.idleTimeout = const Duration(seconds: 30),
    AgentLlmReply Function(Map<String, dynamic>)? parse,
  })  : _post = post,
        _streamPost = streamPost,
        _parse = parse ?? AgentLlmReply.fromOpenAi;

  /// 契约 v5.5.3 的端点；`assistant_core` 关 → 服务端 404。
  final String path;
  final Duration timeout;

  /// 瞬时失败（超时/连接错）的额外重试次数。策略在传输层，闸门在循环层。
  final int maxAttempts;

  /// 流式出口。null = 这个宿主**没有**流式能力 → [completeStream] 退化成整段一次给完
  /// （行为与今天一致，绝不是"半个字都不给"）。
  final AgentHttpStreamPost? _streamPost;

  /// 两帧之间的最长静默。服务端每 10s 发一枚 `: ping`，所以 30s 静默 = 真断了。
  /// 为什么不是整段超时：整段超时会让"连上了但一个字没来"这种死连接一直挂着，
  /// 用户看到的就是转圈转到天荒地老 —— 那正是「跟卡死了一样」。
  final Duration idleTimeout;

  final AgentHttpPost _post;
  final AgentLlmReply Function(Map<String, dynamic>) _parse;

  /// 这个宿主到底有没有流式出口（装配层与单测用它断言"我接上了没有"）。
  bool get supportsStreaming => _streamPost != null;

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest request) async {
    Object? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      try {
        final body = await _post(path, request.toJson()).timeout(timeout);
        return _parse(body);
      } on TimeoutException catch (e) {
        lastError = e;
      } on AgentTransportException catch (e) {
        if (!e.retryable) rethrow;
        lastError = e;
      } catch (e) {
        lastError = e;
      }
    }
    if (lastError is AgentTransportException) throw lastError;
    throw const AgentTransportException('NETWORK', '连不上服务，请稍后再试');
  }

  /// 真流式：边收边把正文交给 [onDelta]，收尾返回与整段同形的 [AgentLlmReply]。
  ///
  /// 四条不许：
  ///  ① **不许把失败演成空正文**：`error` 帧、静默超时、连接半路断，一律抛
  ///     [AgentTransportException]（带 code/status），让引擎走既有的"看得见的错误"通路；
  ///  ② **不许重复吐字**：已经吐出过正文之后**不再重试**（重试会把我已经给用户看过的字再来一遍），
  ///     只有"一个字都还没露出来"的失败才允许按 [maxAttempts] 重来；
  ///  ③ 宿主没接流式出口时**不许沉默**：退化成整段一次给完，用户照样看到全部内容；
  ///  ④ **拿到 HTTP 响应之后不许原样重发**（2026-11-28 真机第二轮的教训，判据就是循环里那个
  ///     `responded`）：
  ///     响应一旦到手，服务端就已经为这一轮生成过一遍、`settleLlmUsage` 也记过一笔账 ——
  ///     重发只会让它**再**花一次算力、**再**记一笔账，而端侧照旧一个字收不到。
  ///     能原样重来的只剩一件：**压根没连上**（`streamPost` 在交出响应之前就抛 = 连接层抖动）。
  @override
  Future<AgentLlmReply> completeStream(AgentLlmRequest request, AgentDeltaSink? onDelta) async {
    final streamPost = _streamPost;
    final req = request.streaming ? request : _asStreaming(request);
    if (streamPost == null) {
      // 没有流式出口：整段一次给完，并把整段当成**一枚**增量交出去 ——
      // 界面拿到的顺序与真流式一致（先增量后定稿），只是没有"逐字长出来"那一段动画。
      final reply = await complete(_asNonStreaming(request));
      if (reply.content.isNotEmpty) onDelta?.call(reply.content);
      return reply;
    }
    Object? lastError;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final acc = AgentStreamAccumulator();
      var emitted = false;
      // 「**这一发已经拿到 HTTP 响应了**」的判据：宿主的 [AgentHttpStreamPost] 把响应体
      // （一段段文本）交到我们手上 = 它 `await` 的那个 POST 已经 resolved。
      // 宿主那边 `ResponseType.stream` 只在**收到响应头之后**才 resolve，连接被拒 / 域名死了
      // 是在这一行之前抛（`_withLlmStreamErrorMapping` 抛带 status 的、或直接抛底层连接错），
      // 所以 `responded == false` 精确地等于"压根没连上"，也就是唯一还允许原样重发的那一档。
      // 一旦它是 true，后面无论怎么断（没 done、一帧没解出来、静默超时、半路 connectionError），
      // 都不许再原样发第二遍 —— 那已经是服务端为同一句话生成的第二遍了。
      var responded = false;
      // 从"按下发送"起算的秒表：第一个字进屏要多少毫秒，是真机验收的硬数字，
      // 不能只靠截图连拍去猜 —— 这里就地记一行，logcat 里直接能读到。
      final askedAt = DateTime.now();
      try {
        final stream = await streamPost(path, req.toJson()).timeout(timeout);
        responded = true;
        final parser = AgentSseStream();
        await for (final chunk in stream.timeout(
          idleTimeout,
          onTimeout: (sink) => sink.addError(
            const AgentTransportException('TIMEOUT', '连接上了一会儿没回话，再发一次就行'),
          ),
        )) {
          for (final f in parser.feed(chunk)) {
            final added = acc.apply(f);
            if (added.isNotEmpty) {
              final first = !emitted;
              emitted = true;
              if (first) {
                _trace('ttfb_ms=${DateTime.now().difference(askedAt).inMilliseconds} '
                    'attempt=$attempt session=${acc.sessionId ?? '-'}');
              }
              onDelta?.call(added);
            }
          }
          if (acc.sawError) break;
        }
        if (acc.sawError) {
          _trace('FAIL frame_error code=${acc.errorCode} status=${acc.errorStatus} '
              'emitted=$emitted attempt=$attempt');
          throw AgentTransportException(acc.errorCode ?? 'INTERNAL',
              acc.errorMessage ?? '这一轮没跑成', status: acc.errorStatus);
        }
        final reply = acc.toReply();
        if (reply == null) {
          // 没收到 done：连接半路断了 / 服务端崩了 / **它压根没按 SSE 说话**（2026-11-28 那台
          // 旧服务端：HTTP 200 用 JSON 整段回，`AgentSseStream` 一帧 `data:` 都解不出来）。
          // **说到一半 ≠ 说完**，如实报错，别在这里装成功。
          //
          // 分成两个码，因为**处置不同**：
          //  · 吐过字 = `STREAM_INCOMPLETE`：已经给用户看过一半了，端侧自伤，不重试；
          //  · 一个字没吐、而响应体确实到手（`responded` 到这里必然为 true）= `STREAM_SILENT`：
          //    这是**我们没听懂它的话**，也是端侧自伤 —— 两个码都在 `_selfInflicted` 里，
          //    都不可自动重试。以前这一支写成 `NETWORK` + `status=null`，被旧判据当成"网络抖了
          //    一下"原样重发一遍：一次点击 → 服务端两遍生成 + 两条 `agent_usage`，端侧照旧空白。
          final code = emitted ? 'STREAM_INCOMPLETE' : 'STREAM_SILENT';
          _trace('FAIL no_done deltas=${acc.deltaCount} emitted=$emitted responded=$responded '
              'code=$code attempt=$attempt '
              'elapsed_ms=${DateTime.now().difference(askedAt).inMilliseconds}');
          throw AgentTransportException(
            code,
            emitted
                ? '话说到一半断了，没说完的那段我不敢替它编 —— 再发一次就行。'
                : kAgentStreamSilentReply,
          );
        }
        _trace('ok deltas=${acc.deltaCount} chars=${reply.content.length} '
            'tools=${reply.toolCalls.length} reasoning_tokens=${reply.usage.reasoningTokens} '
            'completion_tokens=${reply.usage.completionTokens} '
            'total_ms=${DateTime.now().difference(askedAt).inMilliseconds} attempt=$attempt');
        if (reply.sessionId == null && acc.sessionId != null) {
          return AgentLlmReply(
            sessionId: acc.sessionId,
            content: reply.content,
            reasoning: reply.reasoning,
            toolCalls: reply.toolCalls,
            finishReason: reply.finishReason,
            usage: reply.usage,
            hasContentField: reply.hasContentField,
          );
        }
        return reply;
      } on TimeoutException catch (e) {
        _trace('FAIL timeout emitted=$emitted responded=$responded attempt=$attempt '
            'err=${e.runtimeType}');
        // ④：响应已经到手，静默/超时也不原样重发；只有还没连上的那一发才允许重来。
        if (emitted || responded) rethrow;
        lastError = e;
      } on AgentTransportException catch (e) {
        _trace('FAIL transport code=${e.code} status=${e.status} '
            'emitted=$emitted responded=$responded attempt=$attempt retryable=${e.retryable} '
            'msg=${e.message}');
        // ②：已经给用户看过字了就不重试。④：拿到过响应也不重试（服务器已经生成过一遍）。
        if (emitted || responded || !e.retryable) rethrow;
        lastError = e;
      } catch (e) {
        _trace('FAIL unknown emitted=$emitted responded=$responded attempt=$attempt '
            '${e.runtimeType}: $e');
        if (emitted || responded) rethrow;
        lastError = e;
      }
    }
    if (lastError is AgentTransportException) throw lastError;
    throw const AgentTransportException('NETWORK', '连不上服务，请稍后再试');
  }

  AgentLlmRequest _asStreaming(AgentLlmRequest r) => AgentLlmRequest(
        sessionId: r.sessionId,
        turnIndex: r.turnIndex,
        messages: r.messages,
        tools: r.tools,
        toolChoice: r.toolChoice,
        maxTokens: r.maxTokens,
        thinkingEnabled: r.thinkingEnabled,
        streaming: true,
      );

  AgentLlmRequest _asNonStreaming(AgentLlmRequest r) => AgentLlmRequest(
        sessionId: r.sessionId,
        turnIndex: r.turnIndex,
        messages: r.messages,
        tools: r.tools,
        toolChoice: r.toolChoice,
        maxTokens: r.maxTokens,
        thinkingEnabled: r.thinkingEnabled,
      );
}

/// 传输失败（含服务端 404「灰度关」/ 409 会话护栏 / 413 单回合过大 / 503 未就绪）。
///
/// 状态码语义是契约的一部分（服务端 `api/agent.js`），端侧必须**分码处置**，
/// 不能一律「重试一次」了事：
///
/// | 码 | 含义 | 端侧处置 |
/// |---|---|---|
/// | 403 / 404 | 灰度未开（没开放的能力不该被探到） | 不重试；提示切回标准创作流程 |
/// | 409 `SESSION_BROKEN` | 预算护栏已把这个会话暂停 | 不重试；按**护栏**收口，文案须说额度按账号累计、新开会话不清零 |
/// | 413 | 单回合过大 | 不原样重试；**先压缩上下文**再试一次 |
/// | 503 | 理解服务未就绪 / 模型不支持工具调用 | 允许重试一次并如实告知 |
class AgentTransportException implements Exception {
  const AgentTransportException(this.code, this.message, {this.status});

  /// 由 HTTP 状态 + 业务 code 构造（宿主接线层用它把 `ApiException` 翻成本异常，
  /// 引擎因此不必认识 core 的错误类型）。
  factory AgentTransportException.fromStatus(int? status, String code, String message) =>
      AgentTransportException(code, message, status: status);

  final String code;
  final String message;
  final int? status;

  /// 灰度没开：这条路此刻不存在。
  bool get grayedOff => status == 403 || status == 404 || code == 'NOT_FOUND';

  /// 会话被预算护栏暂停（服务端 fuseCheck）。
  bool get sessionBroken => status == 409 || code == 'SESSION_BROKEN';

  /// 单回合过大：该压缩，不该原样重发。
  bool get tooLarge => status == 413;

  /// 理解服务未就绪。
  bool get serviceUnavailable => status == 503 || code == 'SERVICE_UNAVAILABLE';

  /// 是否可原样重试（网络抖动/超时/503 算；护栏与灰度关**不算**）。
  ///
  /// ⚠️ **没有 status ≠ 可以再来一次**（2026-11-28 真机 P0，比那个 bug 本身更该记住的一条）。
  /// 旧判据 `status == null || 408 || 429 || 503` 把"这条响应**根本没有** HTTP 状态码"——
  /// 也就是**端侧自己把响应接错了**——当成了"网络抖了一下"。于是 `STREAM_MISSING` 判可重试，
  /// `completeStream` 按 `maxAttempts` 把整轮**原样重发**，而每一次重发服务端都老老实实
  /// 生成一遍、`settleLlmUsage` 记一笔账：老板那一次「你好啊」落了 4 条 `agent_usage`、
  /// 端侧一个字没进屏。故障没被修好，还被放大成了双倍成本，顺带把"我们到底有没有把话
  /// 送出去"这个唯一的信号也一起淹掉了。
  /// 规矩：端侧自伤类（没接住响应、话说到一半、连上了却没听懂）一律不重试；
  /// 只有真的连接层抖动才原样重来。
  ///
  /// 这一条是**第二道闸**。第一道在 `completeStream` 的循环里（那个 `responded` 闸门）：
  /// 只要宿主的响应体已经交到手，无论什么码都不再原样发第二遍。这里管的是"码本身就不该被重试"，
  /// 两道闸各自独立生效 —— 就算哪天有人新加一条通路忘了 `responded`，自伤码也重发不出去。
  bool get retryable =>
      !_selfInflicted.contains(code) &&
      (status == null || status == 408 || status == 429 || serviceUnavailable);

  /// 端侧自己把响应接错/接断的码：重试不会改变结局，只会让上游白生成一遍。
  ///
  /// 三个码对应的其实是同一件事的三种"我们没接住"：
  ///  · `STREAM_MISSING`   宿主压根没把响应体交出来（封装层把 `Response` 拆成了 `r.data`）；
  ///  · `STREAM_INCOMPLETE` 吐过字之后半路断了，重发 = 同一句话在屏幕上打印两遍；
  ///  · `STREAM_SILENT`     响应体到手了却一个字都没解出来（对面那台不认识 `stream`，
  ///                        HTTP 200 用 JSON 整段回）。这条是 2026-11-28 第二轮补的 ——
  ///                        它以前被写成 `NETWORK`，于是"我们没听懂"被当成"网抖了"，
  ///                        一次点击 = 服务端两遍生成 + 两条 `agent_usage` 记账。
  /// 判据方向：**服务器活着的时候，重发是我们的成本，不是用户的出路**；
  /// 真需要再来一次，由用户自己点那颗「重试」（文案见 [kAgentStreamSilentReply]）。
  // 名单的**唯一真源**在 `agent_offline_copy.dart`（离线卡分档用的是同一份，见
  // [kAgentSelfInflictedCodes]）。这里只做引用 —— 两处各抄一份，漂一次就打一次架。
  static const Set<String> _selfInflicted = kAgentSelfInflictedCodes;

  @override
  String toString() => 'AgentTransportException($code/$status): $message';
}

int _asInt(Object? v) =>
    v is int ? v : (v is num ? v.toInt() : int.tryParse('$v') ?? 0);
