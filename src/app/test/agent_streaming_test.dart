/// 真流式（逐字上屏）的回归用例（2026-11-28）。
///
/// 钉死这几条，每条都对着老板提的那件事：
///  ① **流式分片必须拼出与整段一致的结果** —— 增量与定稿是同一句话，不是两句话；
///  ② **上游失败必须是看得见的错误**，不许变成空回复（真机上那句「这次我没能给出可用的答复」
///     就是把 4xx 演成"模型没话说"的产物）；说到一半断线也不许把半截当答复；
///  ③ **空 tools 不许发给上游**（vLLM 对 `tools: []` 直接 400，纯聊天回合会被整轮误杀）；
///  ④ **工具调用在流式下不许丢**（正文是增量、工具是整份，判定只看整份）；
///  ⑦/⑧ **重试闸门**：拿到了 HTTP 响应就不许原样重发 —— 服务器活着的时候，重发是我们的成本，
///     不是用户的出路（真机：一次点击 → 服务端两遍生成 + 两条 `agent_usage`，端侧一个字没收到）。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart';
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_registry.dart';
import 'package:musicbox/features/agent/engine/agent_runner.dart';
import 'package:musicbox/features/agent/engine/agent_tool.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// ─────────────────────── 假上游：按回合吐 SSE 分片 ───────────────────────

/// 每一次 `/v1/agent/llm` 调用吐一组帧（用完重复最后一组，免得用例被脚本长度绑死）。
class _FakeUpstream {
  _FakeUpstream(this.turns, {this.throwOnCall});

  final List<List<String>> turns;
  final Object? throwOnCall;

  final bodies = <Map<String, dynamic>>[];
  int get calls => bodies.length;

  AgentHttpStreamPost get post => (path, body) async {
        bodies.add(body);
        if (throwOnCall != null && calls == 1) throw throwOnCall!;
        expect(path, '/v1/agent/llm');
        final frames = turns[calls - 1 < turns.length ? calls - 1 : turns.length - 1];
        return Stream<String>.fromIterable(frames);
      };
}

String _frame(Map<String, dynamic> m) => 'data: ${jsonEncode(m)}\n\n';

/// 一串正文分片 → 完整的 SSE 序列（session + N 枚 delta + 一枚定稿 done）。
List<String> sseText(String sessionId, List<String> parts, {String finish = 'stop', String? full}) {
  return [
    _frame({'t': 'session', 'session_id': sessionId}),
    for (final p in parts) _frame({'t': 'delta', 'text': p}),
    _frame({
      't': 'done',
      'session_id': sessionId,
      'finish_reason': finish,
      'message': {'content': full ?? parts.join(), 'reasoning': null, 'tool_calls': null},
      'usage': {
        'prompt_tokens': 30,
        'completion_tokens': 12,
        'completion_tokens_details': {'reasoning_tokens': 0},
      },
    }),
  ];
}

List<String> sseToolCall(String sessionId, String? content, List<Map<String, dynamic>> calls,
        {List<String> streamedParts = const []}) =>
    [
      _frame({'t': 'session', 'session_id': sessionId}),
      for (final p in streamedParts) _frame({'t': 'delta', 'text': p}),
      _frame({
        't': 'done',
        'session_id': sessionId,
        'finish_reason': 'tool_calls',
        'message': {'content': content, 'reasoning': null, 'tool_calls': calls},
        'usage': {'prompt_tokens': 10, 'completion_tokens': 6},
      }),
    ];

RemoteAgentTransport _transportFor(_FakeUpstream up) => RemoteAgentTransport(
      post: (path, body) async => throw UnimplementedError('这条用例只走流式出口'),
      streamPost: up.post,
    );

List<AgentChatMessage> _hi() => [AgentChatMessage.user('推荐一首')];

void main() {
  group('① 流式分片拼出的结果与整段一致', () {
    test('增量按序到达，且与定稿全文逐字相等；读数与会话 id 也不许掉', () async {
      final parts = ['坂本', '龙一的', '《Merry ', 'Christmas', ' Mr. Lawrence》', '，钢琴声清冷。'];
      final up = _FakeUpstream([sseText('as_1', parts)]);
      final seen = <String>[];

      final reply = await _transportFor(up).completeStream(
        AgentLlmRequest(turnIndex: 1, messages: _hi()),
        (d) => seen.add(d),
      );

      expect(up.calls, 1);
      expect(seen, parts, reason: '每一枚增量原样、按序交给界面');
      expect(reply.content, parts.join());
      expect(reply.content, seen.join(), reason: '定稿与增量必须等价 —— 这是流式与整段等价的硬判据');
      expect(reply.finishReason, AgentFinishReason.stop);
      expect(reply.wantsTools, isFalse);
      expect(reply.hasContentField, isTrue);
      expect(reply.usage.promptTokens, 30, reason: '账本要有数：流式不许把 token 读数丢掉');
      expect(reply.usage.completionTokens, 12);
      expect(reply.sessionId, 'as_1');
    });

    test('分片被网络切成半帧也拼得回来（SSE 不许因为切包丢字）', () async {
      final whole = sseText('as_2', ['今天', '天气', '不错']);
      final chopped = <String>[];
      for (final f in whole) {
        for (var i = 0; i < f.length; i += 7) {
          chopped.add(f.substring(i, (i + 7) > f.length ? f.length : i + 7));
        }
      }
      final seen = <String>[];
      final reply = await RemoteAgentTransport(
        post: (p, b) async => throw UnimplementedError(),
        streamPost: (p, b) async => Stream<String>.fromIterable(chopped),
      ).completeStream(AgentLlmRequest(turnIndex: 1, messages: _hi()), (d) => seen.add(d));
      expect(seen.join(), '今天天气不错');
      expect(reply.content, '今天天气不错');
    });

    test('心跳与坏帧不许掀翻整轮，也不许吞掉后面的好帧', () async {
      final seen = <String>[];
      final reply = await RemoteAgentTransport(
        post: (p, b) async => throw UnimplementedError(),
        streamPost: (p, b) async => Stream<String>.fromIterable([
          _frame({'t': 'session', 'session_id': 'as_3'}),
          ': ping\n\n',
          'data: {这行不是合法 json\n\n',
          _frame({'t': 'delta', 'text': '前半'}),
          '\n',
          _frame({'t': 'delta', 'text': '后半'}),
          _frame({
            't': 'done',
            'session_id': 'as_3',
            'finish_reason': 'stop',
            'message': {'content': '前半后半'},
            'usage': {'prompt_tokens': 5, 'completion_tokens': 2},
          }),
        ]),
      ).completeStream(AgentLlmRequest(turnIndex: 1, messages: _hi()), (d) => seen.add(d));
      expect(seen, ['前半', '后半']);
      expect(reply.content, '前半后半');
    });

    test('宿主没有流式出口时退化成整段，内容一个字都不许少', () async {
      const full = '没有流式也要把话说完。';
      final seen = <String>[];
      final reply = await RemoteAgentTransport(
        post: (p, b) async => {
          'choices': [
            {
              'message': {'content': full},
              'finish_reason': 'stop',
            }
          ],
          'usage': {'prompt_tokens': 3, 'completion_tokens': 4},
        },
      ).completeStream(AgentLlmRequest(turnIndex: 1, messages: _hi()), (d) => seen.add(d));
      expect(seen, [full], reason: '退化路径也要给一枚完整增量，界面走同一套渲染');
      expect(reply.content, full);
    });
  });

  group('② 上游失败要看得见', () {
    test('上游 400：端侧拿到的是带原因的错，不是空回复', () async {
      final up = _FakeUpstream([const []],
          throwOnCall: const AgentTransportException(
              'BAD_GATEWAY', '理解服务这轮没答上来（HTTP 400：tools must not be an empty array）',
              status: 400));
      Object? caught;
      try {
        await _transportFor(up).completeStream(
            AgentLlmRequest(turnIndex: 1, messages: _hi()), (_) {});
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<AgentTransportException>());
      final te = caught! as AgentTransportException;
      expect(te.status, 400);
      expect(te.message, contains('HTTP 400'), reason: '原因要带回来，不许糊成"连不上服务"');
      expect(te.retryable, isFalse, reason: '400 重试也白重试，不许偷偷再来一次');
    });

    test('上游以 error 帧报错：抛错，已经流出的字留在屏幕上但不算答复', () async {
      final seen = <String>[];
      final up = _FakeUpstream([
        [
        _frame({'t': 'session', 'session_id': 'as_4'}),
          _frame({'t': 'delta', 'text': '说到一半'}),
          _frame({
            't': 'error',
            'code': 'SERVICE_UNAVAILABLE',
            'message': '理解服务这一轮自己断了，我们这边没拿到可用的答复。',
            'status': 503
          }),
        ],
      ]);
      Object? caught;
      try {
        await _transportFor(up).completeStream(
            AgentLlmRequest(turnIndex: 1, messages: _hi()), (d) => seen.add(d));
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<AgentTransportException>());
      expect((caught! as AgentTransportException).message, contains('自己断了'));
      expect(seen, ['说到一半']);
    });

    test('没收到 done 就断线 = 报错，不许把半截正文当定稿', () async {
      final up = _FakeUpstream([
        [
        _frame({'t': 'session', 'session_id': 'as_5'}),
          _frame({'t': 'delta', 'text': '只说了一半'}),
        ],
      ]);
      Object? caught;
      try {
        await _transportFor(up).completeStream(
            AgentLlmRequest(turnIndex: 1, messages: _hi()), (_) {});
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<AgentTransportException>());
      expect((caught! as AgentTransportException).code,
          anyOf('STREAM_INCOMPLETE', 'NETWORK'));
    });

    test('吐过字之后不许重试上游（否则同一句会被看两遍）', () async {
      final up = _FakeUpstream([
        [
        _frame({'t': 'session', 'session_id': 'as_6'}),
          _frame({'t': 'delta', 'text': '第一遍'}),
        ],
      ]);
      final t = RemoteAgentTransport(
          post: (p, b) async => throw UnimplementedError(),
          streamPost: up.post,
          maxAttempts: 3);
      await expectLater(
        t.completeStream(AgentLlmRequest(turnIndex: 1, messages: _hi()), (_) {}),
        throwsA(isA<AgentTransportException>()),
      );
      expect(up.calls, 1, reason: '已经给用户看过字了就不许再打一次上游');
    });

    test('引擎：上游报错 → transport 收口，屏幕上要有那句实话而不是假客套', () async {
      final events = <AgentEvent>[];
      final up = _FakeUpstream([const []],
          throwOnCall: const AgentTransportException('BAD_GATEWAY', '理解服务这轮没答上来（HTTP 400）',
              status: 400));
      final runner = AgentRunner(
        transport: _transportFor(up),
        registry: AgentToolRegistry(),
        config: const AgentEngineConfig(),
        onEvent: events.add,
      );
      final r = await runner.run(userText: '帮我出首歌');
      expect(r.ok, isFalse);
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.text.trim(), isNotEmpty, reason: '必须有一句看得见的话');
      expect(r.text, contains('HTTP 400'));
      expect(r.transportError, isNotNull);
      // 关键：不许是那句把服务端故障说成"你没说清楚"的假客套
      expect(r.text, isNot(contains('没能给出可用的答复')));
      expect(events.any((e) => e is AgentTurnFinished), isTrue);
    });

    test('上游一个字都没说时，才由端侧补那句我们能负责的话（两条不许同时出现）', () async {
      final events = <AgentEvent>[];
      final up = _FakeUpstream([const []],
          throwOnCall: const AgentTransportException('NETWORK', '', status: 0));
      final runner = AgentRunner(
        transport: _transportFor(up),
        registry: AgentToolRegistry(),
        config: const AgentEngineConfig(),
        onEvent: events.add,
      );
      final r = await runner.run(userText: '帮我出首歌');
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.text.trim(), isNotEmpty, reason: '上游没说，端侧必须替用户把话说明白');
      expect(r.text, contains('没连上'), reason: '纯网络断开时念端侧那句诚实的兜底');
      expect(r.transportError, anyOf(isNull, isEmpty), reason: '上游没给原因就不许伪造一条');
    });

    test('端侧只说一次话：上游给过原因时，端侧那句猜测不许再盖在前面', () async {
      final up = _FakeUpstream([const []],
          throwOnCall: const AgentTransportException('UPSTREAM_REJECTED',
              '这一轮的内容被我们这边的内容安全要求拦下了，我没拿到能给你的答复。', status: 502));
      final r = await AgentRunner(
        transport: _transportFor(up),
        registry: AgentToolRegistry(),
        config: const AgentEngineConfig(),
      ).run(userText: '帮我出首歌');
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.text, contains('内容安全'));
      expect(r.text, isNot(contains('我没连上后台')),
          reason: '明明连上了、内容是被拦的 —— 盖一句"断网"会把人往错方向带（offline-honesty 撞出来的真 bug）');
    });

    test('界面：失败时半截正文不许留在屏幕上冒充答复', () async {
      final ctl = ui.AgentUiController(session: _HalfBrokenSession());
      await ctl.send('随便说点什么');
      await pumpEventQueue();
      expect(ctl.snapshot.hasDraftText, isFalse, reason: '失败态下草稿必须收掉');
      final honest = (ctl.snapshot.error ?? '').isNotEmpty ||
          ctl.snapshot.entries.any((e) => e.role == ui.AgentEntryRole.notice);
      expect(honest, isTrue, reason: '草稿收掉了，就得有另一处说实话的地方');
      expect(ctl.snapshot.awaitingFirstCharacter, isFalse, reason: '失败了就别再转圈装还在干活');
      ctl.dispose();
    });
  });

  group('③ 空 tools 不发给上游', () {
    test('请求体里 tools / tool_choice 一个字节都不出现', () async {
      final up = _FakeUpstream([sseText('as_7', ['好'])]);
      await _transportFor(up).completeStream(
        AgentLlmRequest(turnIndex: 1, messages: _hi(), tools: []),
        (_) {},
      );
      expect(up.bodies.single.containsKey('tools'), isFalse,
          reason: 'vLLM 对 tools: [] 直接 400 —— 空能力集不该被发成一个能力');
      expect(up.bodies.single.containsKey('tool_choice'), isFalse);
      expect(up.bodies.single['stream'], true, reason: '要了流式就得真带上 stream');
    });

    test('有工具时才带上 tools 与 tool_choice', () async {
      final up = _FakeUpstream([sseText('as_8', ['好'])]);
      await _transportFor(up).completeStream(
        AgentLlmRequest(turnIndex: 1, messages: _hi(), tools: [
          {
            'type': 'function',
            'function': {'name': 'a.b', 'description': 'd', 'parameters': {}},
          }
        ]),
        (_) {},
      );
      expect(up.bodies.single['tools'], isA<List>());
      expect((up.bodies.single['tools'] as List).length, 1);
      expect(up.bodies.single['tool_choice'], 'auto');
    });

    test('整段通路不带 stream 键 —— 老包/老行为一字不变（向后兼容）', () async {
      Map<String, dynamic>? sent;
      await RemoteAgentTransport(
        post: (p, b) async {
          sent = b;
          return {
            'choices': [
              {
                'message': {'content': 'ok'},
                'finish_reason': 'stop'
              }
            ],
          };
        },
        streamPost: (p, b) async => Stream<String>.fromIterable(const <String>[]),
      ).complete(AgentLlmRequest(turnIndex: 3, messages: _hi()));
      expect(sent!.containsKey('stream'), isFalse, reason: '不带 stream = 服务端今天那条整段通路');
      expect(sent!['turn_index'], 3);
      expect(sent!['thinking'], false);
    });
  });

  group('④ 流式下工具调用不许丢', () {
    test('正文零增量、只回工具分片时，reply 仍如实带着 tool_calls', () async {
      final up = _FakeUpstream([
        sseToolCall('as_9', null, [
          {'id': 'c1', 'name': 'music.propose_generate', 'arguments': '{"count":3}'}
        ]),
      ]);
      final reply = await _transportFor(up).completeStream(
          AgentLlmRequest(turnIndex: 1, messages: _hi()), (_) {});
      expect(reply.content, isEmpty, reason: '工具轮 content 本来就是空，这不是缺数据');
      expect(reply.wantsTools, isTrue);
      expect(reply.toolCalls.single.name, 'music.propose_generate');
      expect(reply.toolCalls.single.argumentsJson, '{"count":3}');
      expect(reply.finishReason, AgentFinishReason.toolCalls);
    });

    test('引擎：流式正文 + 收尾工具调用 → 两类事件都发得出，工具真的跑起来', () async {
      final events = <AgentEvent>[];
      var ran = 0;
      final up = _FakeUpstream([
        sseToolCall('as_a', '我先去查一下', [
          {'id': 'c2', 'name': 'knowledge.web_search', 'arguments': '{"query":"深夜 纯音乐"}'}
        ], streamedParts: const ['我先去查一下']),
        sseText('as_a', ['查到了，推荐这首安静的。']),
      ]);
      final runner = AgentRunner(
        transport: _transportFor(up),
        registry: AgentToolRegistry(tools: [
          AgentTool(
            name: 'knowledge.web_search',
            description: '查资料',
            parameters: const {'type': 'object', 'properties': {}},
            activityLabel: '我去查了一下资料',
            execute: (ctx) async {
              ran++;
              return const AgentToolResult(content: '查到三条');
            },
          ),
        ]),
        config: const AgentEngineConfig(maxStepsPerTurn: 4, maxWrapups: 0),
        onEvent: events.add,
      );
      final r = await runner.run(userText: '推荐几首深夜听的');

      final deltas = events.whereType<AgentAssistantDelta>().toList();
      expect(deltas.map((e) => e.text).toList(), ['我先去查一下', '查到了，推荐这首安静的。']);
      expect(deltas.first.first, isTrue, reason: '每步第一个分片要打标记，界面据此收起计时条');
      expect(events.any((e) => e is AgentToolStarted && e.toolName == 'knowledge.web_search'),
          isTrue,
          reason: '流式改造之后工具仍然要跑起来 —— 这就是"别把工具弄丢"的硬判据');
      expect(ran, 1);
      final finals = events.whereType<AgentAssistantText>().map((e) => e.text).toList();
      expect(finals, contains('查到了，推荐这首安静的。'),
          reason: '增量之外，收尾仍要有整段定稿 —— UI 靠它把草稿覆盖成权威全文');
      expect(r.ok, isTrue);
    });
  });

  group('⑤ 进行中态：第一个字之前也要有东西在动', () {
    test('发送后立刻有秒表与进行中文案，第一个字回来时换成"正在说"', () async {
      final session = _HeldSession();
      final ctl = ui.AgentUiController(session: session);
      expect(ctl.snapshot.awaitingFirstCharacter, isFalse);

      final pending = ctl.send('随便说点什么');
      await pumpEventQueue();
      expect(ctl.snapshot.sending, isTrue);
      expect(ctl.snapshot.awaitingFirstCharacter, isTrue,
          reason: '这段时间屏幕上必须有在动的东西，静止三点就是"像卡死"的成因');
      expect(ctl.snapshot.thinkingClock, isNotNull);
      expect(ctl.snapshot.thinkingClock!.isRunning, isTrue);
      expect((ctl.snapshot.activityLabel ?? '').isNotEmpty, isTrue);

      session.emit(const ui.AssistantTextDelta('第一'));
      await pumpEventQueue();
      expect(ctl.snapshot.hasDraftText, isTrue);
      expect(ctl.snapshot.awaitingFirstCharacter, isFalse);
      expect(ctl.snapshot.activityLabel, '助手正在说…');
      session.finish();
      await pending;
      ctl.dispose();
    });

    test('定稿是覆盖语义：正文不许被打印两遍', () async {
      final session = _HeldSession();
      final ctl = ui.AgentUiController(session: session);
      final pending = ctl.send('说点什么');
      await pumpEventQueue();
      session.emit(const ui.AssistantTextDelta('同一句话'));
      session.emit(const ui.AssistantTextFinal('同一句话'));
      await pumpEventQueue();
      expect(ctl.snapshot.draft?.content, '同一句话');
      session.finish();
      await pending;
      ctl.dispose();
    });

    test('步骤区会跟着换"现在在办什么"', () async {
      final session = _HeldSession();
      final ctl = ui.AgentUiController(session: session);
      final pending = ctl.send('说点什么');
      await pumpEventQueue();
      session.emit(const ui.AssistantActivity('我去查了一下资料'));
      await pumpEventQueue();
      expect(ctl.snapshot.activityLabel, '我去查了一下资料');
      session.finish();
      await pending;
      ctl.dispose();
    });

    test('引擎事件 AgentAssistantDelta 的形状：带回合号、带本次新增文本、不是整段', () {
      const e = AgentAssistantDelta(step: 2, turnIndex: 7, text: '半句', first: true, elapsedMs: 320);
      expect(e.kind, 'assistant/delta');
      expect(e.turnIndex, 7);
      expect(e.text, '半句');
      expect(e.ignorable, isFalse, reason: '正文是 surface 事件，不许被当审计留痕丢掉');
    });

    test('进行中那句人话里不许出现任何钱相关的字', () {
      const banned = ['钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣'];
      for (final s in const ['助手在想…', '助手正在说…', '我去查了一下资料']) {
        for (final w in banned) {
          expect(s.contains(w), isFalse, reason: '「$s」里出现了「$w」');
        }
      }
    });
  });

  // ────────────────────────────────────────────────────────────────────────────
  // ⑥ **宿主层**（真 ApiClient + 真 Dio + 真 socket）。
  //
  // 这一组是 2026-11-28 真机 P0 之后补的，补的就是"①–⑤ 全部用假 streamPost，
  // 所以真通路一条都没测到"这个洞：上面五组把 ①②③④ 钉得很死，可它们喂的是
  // `Stream<String>.fromIterable(...)` —— **早就 decode 好的字符串**。
  // 真机上翻车的那两处（`Response` 被封装层拆开、半个汉字被 TCP 分块劈开）
  // 全都发生在"字节 → 字符串"这一步之前，假流永远碰不到。
  // 所以这里起一个真的 `HttpServer`，走真的 `Dio`，把 ①–⑤ 之外的东西钉住：
  // 拆包边界、gzip、分块传输、charset、心跳、`[DONE]`。
  // ────────────────────────────────────────────────────────────────────────────
  group('⑥ 宿主流式出口：真 Dio + 真 socket（2026-11-28 真机 P0 的补丁）', () {
    test('真通路能读出帧并收好尾 —— 不许在第一个字节之前就把响应丢掉', () async {
      // 钉的就是那个必现 P0：`ApiClient.send` 走 `_do()`，返回的是**已拆开的** `ResponseBody`，
      // 而宿主按 `r is Response ? r.data : null` 取流 → 恒 null → 一字节没读就抛 STREAM_MISSING。
      // 假流（`Stream<String>`）永远测不到这一层，所以这条必须起真 HTTP + 真 Dio。
      final r = await _hostRound([
        'data: {"t":"session","session_id":"as_x1"}\n\n',
        'data: {"t":"delta","text":"你好"}\n\n',
        'data: {"t":"delta","text":"！👋"}\n\n',
        'data: {"t":"done","session_id":"as_x1","finish_reason":"stop",'
            '"message":{"content":"你好！👋"},"usage":{"completion_tokens":7,'
            '"completion_tokens_details":{"reasoning_tokens":0}}}\n\n',
      ]);
      expect(r.hits, 1);
      expect(r.chunkCount, greaterThan(1), reason: '只收到 1 块 = 没真的逐块吐，测了个寂寞');
      expect(r.reply, isNotNull, reason: '没收到 done —— 通路又断了');
      expect(r.reply!.content, '你好！👋');
      expect(r.reply!.sessionId, 'as_x1');
      expect(r.reply!.usage.completionTokens, 7);
      expect(r.reply!.usage.reasoningTokens, 0, reason: '思考模型这一路 reasoning 必须记实数');
    });

    test('TCP 在半个汉字中间切一刀也不许出乱码：1/2/3/5/7 字节一块全跑一遍', () async {
      // 逐块 `utf8.decode(bytes, allowMalformed: true)` 的坑：汉字 3 字节、emoji 4 字节，
      // 分块边界落在哪儿由网络决定，被劈开的半个字会被**永久**变成 U+FFFD，
      // 后半截再来到也拼不回去。真机上必现，而以前的单测喂的是 decode 好的字符串。
      const full = '你好啊！👋 今天想听点什么？';
      final wire = utf8.encode('data: ${jsonEncode({
            't': 'done',
            'finish_reason': 'stop',
            'message': {'content': full},
          })}\n\n');
      for (final size in const [1, 2, 3, 5, 7]) {
        final pieces = <List<int>>[];
        for (var i = 0; i < wire.length; i += size) {
          pieces.add(wire.sublist(i, i + size > wire.length ? wire.length : i + size));
        }
        final r = await _hostRoundBytes(pieces);
        expect(r.chunkCount, greaterThan(1), reason: '分块=$size 时没真的逐块到达');
        expect(r.reply, isNotNull, reason: '分块=$size 时没收到 done');
        expect(r.reply!.content.contains('\uFFFD'), isFalse,
            reason: '分块=$size：正文里出现了 U+FFFD —— 解码器没有跨块攒住半个字节序列');
        expect(r.reply!.content, full, reason: '分块=$size 时正文被解码坏了');
      }
    });

    test('心跳 `: ping`、`[DONE]`、跨块半帧、坏帧：全吞住且不掀翻整轮', () async {
      final r = await _hostRound([
        ': ping\n\n', // 服务端每 10s 一枚心跳：不是帧，也不许当坏帧
        'data: {"t":"session","session_id":"as', // ← 半帧，故意断在 JSON 中间
        'x2"}\n\n', //                          ← 剩下的半个 JSON 下一块才到
        'data: {"t":"delta","text":"一"}\n\n',
        'data: [DONE]\n\n', // 老式收尾标记：忽略，但不许抛
        'data: {坏帧不是JSON}\n\n', // 坏帧：丢这一帧，不许掀翻整轮对话
        'data: {"t":"delta","text":"句"}\n\n',
        'data: {"t":"done","session_id":"as_x2","finish_reason":"stop",'
            '"message":{"content":"一句"}}\n\n',
      ]);
      expect(r.reply, isNotNull);
      expect(r.reply!.sessionId, 'as_x2', reason: '跨块拼回来的 session 帧必须认下');
      expect(r.reply!.content, '一句');
    });

    test('服务端 gzip 压缩的 SSE 也能解（端侧不许拿压缩字节去 decode）', () async {
      final r = await _hostRound(
        [
          'data: {"t":"delta","text":"压缩"}\n\n',
          'data: {"t":"delta","text":"也能读"}\n\n',
          'data: {"t":"done","finish_reason":"stop","message":{"content":"压缩也能读"}}\n\n',
        ],
        contentEncoding: 'gzip',
      );
      expect(r.reply, isNotNull);
      expect(r.reply!.content, '压缩也能读');
    });

    test('服务端下发 error 帧仍走"看得见的失败"，不因换了宿主层而演成沉默', () async {
      final r = await _hostTransportRound([
        'data: {"t":"delta","text":"先说了半句"}\n\n',
        'data: {"t":"error","code":"INTERNAL","message":"上游没接住","status":500}\n\n',
      ]);
      expect(r.error, isNotNull, reason: 'error 帧必须变成异常，不许演成"模型没话说"');
      expect(r.error!.code, 'INTERNAL');
      expect(r.error!.message, '上游没接住');
    });

    test('没收到 done 就是失败：半截正文不许冒充答复，也不许偷偷重发第二遍', () async {
      // 「说到一半 ≠ 说完」这条语义不许为了通而放宽；同时它也不许被当成网络抖动重来一次
      // —— 已经给用户看过的字再来一遍是重影，而且上游会白生成一遍、token 账白记一次。
      final r = await _hostTransportRound([
        'data: {"t":"delta","text":"说到一半就断了"}\n\n', // 然后就 close，故意不给 done
      ]);
      expect(r.error, isNotNull, reason: '半截正文冒充答复 = 把故障演成沉默');
      expect(r.error!.code, 'STREAM_INCOMPLETE');
      expect(r.hits, 1, reason: '重试 = 模型白生成一遍、agent_usage 白记一条');
      expect(r.deltas.join(), '说到一半就断了', reason: '已经吐出去的字照旧是那些，不多不少');
    });

    test('这一轮没有能力时，上游收到的体里连 tools 这个键都不许出现', () async {
      // 钉的是**真发出去的原文**，不是单测里手搓的 Map：vLLM 对 `tools: []` 直接 400
      // 「must not be an empty array」，纯聊天回合会被整轮误杀。端侧本来就不该把
      // "这一轮没有能力可用"发成"有一个空能力"，第二道闸（服务端丢掉空数组）不算数。
      final r = await _hostTransportRound([
        'data: {"t":"done","finish_reason":"stop","message":{"content":"好"}}\n\n',
      ]);
      expect(r.body, isNotNull, reason: '上游压根没收到请求体');
      expect(r.body!.contains('"tools"'), isFalse, reason: '空工具集不许以 tools:[] 的形态出门');
      expect(r.body!.contains('"tool_choice"'), isFalse);
      expect(r.body!.contains('"stream":true'), isTrue, reason: '流式回合确实带了 stream 标记');
    });
  });

  // ────────────────────────────────────────────────────────────────────────────
  // ⑦ **重试闸门**。比修 bug 本身更该钉的一条。
  //
  // `retryable` 的旧判据是 `status == null || 408 || 429 || 503` —— 把"这条响应**根本没有**
  // HTTP 状态码"（= 端侧自己把响应接错了）当成了"网络抖了一下，再来一次就好"。
  // 后果：`STREAM_MISSING` 判可重试 → `maxAttempts=2` 把整轮**原样重发**，而每一次重发
  // 服务端都老老实实生成一遍并 `settleLlmUsage` 记账。老板那一次「你好啊」在
  // `agent_usage` 里落 4 条、端侧一个字没进屏，就是这么来的：故障被放大成双倍成本，
  // 还顺便把"我们到底有没有把话送出去"这件事彻底淹掉。
  // 规矩：**没有 status ≠ 可以再来一次**。只有真的连接层抖动才允许原样重试。
  // ────────────────────────────────────────────────────────────────────────────
  group('⑦ 重试闸门：没有 status ≠ 可重试', () {
    test('STREAM_MISSING 不许被判可重试（端侧接错响应，重试只是白烧一遍上游）', () {
      const e = AgentTransportException('STREAM_MISSING', '这条路没把话送回来，再发一次就行。');
      expect(e.status, isNull);
      expect(e.retryable, isFalse, reason: '无 status 是"我们没接住"，不是"网络抖了一下"');
    });

    test('STREAM_INCOMPLETE 不许被判可重试（已经吐出去的字不能被打印两遍）', () {
      expect(const AgentTransportException('STREAM_INCOMPLETE', '话说到一半断了。').retryable,
          isFalse);
    });

    test('真正的连接层抖动仍然可重试 —— 闸门不许一刀切把该重试的也关掉', () {
      expect(const AgentTransportException('NETWORK', '连不上').retryable, isTrue);
      expect(const AgentTransportException('X', '', status: 408).retryable, isTrue);
      expect(const AgentTransportException('X', '', status: 429).retryable, isTrue);
      expect(const AgentTransportException('SERVICE_UNAVAILABLE', '').retryable, isTrue);
    });

    test('护栏与灰度关仍然不重试（这条老规矩不能被新判据带崩）', () {
      expect(const AgentTransportException('SESSION_BROKEN', '', status: 409).retryable, isFalse);
      expect(const AgentTransportException('NOT_FOUND', '', status: 404).retryable, isFalse);
      expect(const AgentTransportException('BAD_REQUEST', '', status: 400).retryable, isFalse);
    });

    test('宿主层真抛 STREAM_MISSING 时，上游只被敲一次（旧代码这里是 2 次）', () async {
      var hits = 0;
      final transport = RemoteAgentTransport(
        post: (path, body) async => throw UnimplementedError('这条用例只走流式出口'),
        streamPost: (path, body) async {
          hits++;
          throw const AgentTransportException('STREAM_MISSING', '这条路没把话送回来，再发一次就行。');
        },
      );
      await expectLater(
        transport.completeStream(
            AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true), null),
        throwsA(isA<AgentTransportException>()),
      );
      expect(hits, 1, reason: 'maxAttempts=2 时代码记了 4 条账：一次点击 = 两遍生成');
    });
  });

  // ────────────────────────────────────────────────────────────────────────────
  // ⑧ **拿到了 HTTP 响应就不许原样重发**（2026-11-28 真机第二轮，比第一条更贵的那条）。
  //
  // 现场（DB + audit 钉死）：App 指着一台**不认识 `stream` 的旧服务端** —— 它按老契约
  // HTTP 200 用 JSON 整段回。`AgentSseStream` 一帧 `data:` 都解不出来 → `acc.toReply()==null`
  // 且 `emitted=false` → 旧代码在这一支抛 `NETWORK`（**status=null**）→ 落进旧判据的
  // `retryable` → `completeStream` 的 `for attempt < maxAttempts(=2)` **原样再发一遍**：
  // 同一份请求两遍、间隔 2.7s、两条 `agent_usage` 的 `prompt_tokens` 都是 2914、
  // `turn_index` 都是 0、session 各新建一条 —— **服务端真生成两遍、真记两笔账，
  // 端侧一个字没收到。**
  //
  // 原则（不是补丁）：**服务器活着的时候，重发是我们的成本，不是用户的出路。**
  // 这一组 `calls == 1` 那一条就是本次的全部价值所在。
  // ────────────────────────────────────────────────────────────────────────────
  group('⑧ 拿到 HTTP 响应就不许原样重发（旧服务端不认识 stream，200 用 JSON 整段回）', () {
    test('一次点击只许打上游一次：calls == 1（本组全部价值所在）', () async {
      final up = _JsonBodyUpstream();
      final seen = <String>[];
      Object? caught;
      try {
        await RemoteAgentTransport(
          post: (path, body) async => throw UnimplementedError('这条用例只走流式出口'),
          streamPost: up.post,
          maxAttempts: 2, // 旧代码正是在这个循环里把同一份请求发了两遍
        ).completeStream(
          AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true),
          (d) => seen.add(d),
        );
      } catch (e) {
        caught = e;
      }

      // ① **上游只被打了一次。** 服务端少生成一遍、`agent_usage` 少记一笔，全看这一条。
      expect(up.calls, 1,
          reason: '拿到 HTTP 响应之后原样重发 = 让活着的服务器再花一次算力、多记一笔账：'
              '真机那两条 prompt_tokens=2914 / turn_index=0 的 agent_usage 就是这么来的');
      expect(up.bodies, hasLength(1), reason: '第二发就是第二遍生成，一个字节都不许多发');

      // ② 抛出的是**端侧自伤码**，不可重试。
      expect(caught, isA<AgentTransportException>());
      final te = caught! as AgentTransportException;
      expect(te.code, 'STREAM_SILENT',
          reason: '"连上了却一个字没解出来"是**我们没听懂它的话**，不是网络抖了一下');
      expect(te.retryable, isFalse, reason: '端侧自伤类一律不许自动重发');
      expect(te.status, isNull,
          reason: '对面真给了 200；这里没状态码是端侧自己没接住，'
              '它不许再被旧判据（status==null 即重试）当成抖动');

      // ③ 一个字都不许上屏 —— 尤其不许把那份 JSON 正文当成答复贴出去。
      //    「没收到 done 就是失败」这条红线不许为了"兼容旧服务端"而放宽。
      expect(seen, isEmpty, reason: '半句都不该有：既没 done，也没资格假装说了话');
      expect(up.json, contains('创作助手'), reason: '替身里真得藏着一段能被误当答复的正文');
    });

    test('对面给的不是 SSE：整段 JSON / 网关 HTML / 零字节 —— 都不许被"顺手兼容"成答复', () async {
      // 最 tempting 的"修好它"是：解析不成 SSE 就把整段 JSON 按 OpenAI 形状读出来。
      // 那等于把"没收到 done 就是失败"这条红线为了兼容一台旧服务端而拆掉 ——
      // 端侧从此分不清"它真说完了"和"我们没听懂"，唯一的信号也就没了。所以三种形状一律必须抛。
      final cases = <String, String>{
        '整段 OpenAI JSON（那台不认识 stream 的旧服务端）': _JsonBodyUpstream._openAiJson,
        '中间层网关吐的 HTML（它把上游的错包成 200 页）':
            '<html><head><title>502 Bad Gateway</title></head>'
            '<body><center>nginx</center></body></html>',
        '200 但零字节正文': '',
      };
      for (final e in cases.entries) {
        final up = _JsonBodyUpstream(json: e.value, pieces: 3);
        Object? caught;
        try {
          await RemoteAgentTransport(
            post: (path, body) async => throw UnimplementedError(),
            streamPost: up.post,
          ).completeStream(AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true), null);
        } catch (e2) {
          caught = e2;
        }
        expect(caught, isA<AgentTransportException>(), reason: '${e.key}：不许返回空 reply 装答复');
        final te = caught! as AgentTransportException;
        expect(te.code, 'STREAM_SILENT', reason: e.key);
        expect(te.retryable, isFalse, reason: '${e.key}：拿到过响应就不许自动重发');
        expect(up.calls, 1, reason: '${e.key}：一次点击只许打上游一次');
      }
    });

    test('新码的文案：我们的锅 + 一颗能点的重试，不甩锅给用户，也不提钱', () async {
      expect(kAgentStreamSilentReply, contains('一个字都没回'));
      expect(kAgentStreamSilentReply, contains('我们这边'),
          reason: '锅必须写在我们这边：是我们没听懂它的话');
      expect(kAgentStreamSilentReply, contains('不是你没说清楚'));
      expect(kAgentStreamSilentReply, isNot(contains('把要求再说具体一点')),
          reason: '不许把我们的故障说成用户表达能力问题（那句假客套的老毛病）');
      expect(kAgentStreamSilentReply, contains('重试'), reason: '必须留一颗用户能自己按的钮');
      expect(kAgentStreamSilentReply, contains('不会自己偷偷发'),
          reason: '还得说破"自动重发不行" —— 主动点可以，偷偷发不行');
      for (final w in _priceWords) {
        expect(kAgentStreamSilentReply.contains(w), isFalse,
            reason: '智能体里一个字都不提钱，新文案也不例外：出现「$w」');
      }
      // 抛出去的必须**就是**这句，不许在传输层被泛化成"连不上服务，请稍后再试"。
      expect((await _throwOn(_JsonBodyUpstream())).message, kAgentStreamSilentReply,
          reason: '抛出去的那句必须就是它，端侧不许再替它编一句别的');
    });

    test('引擎收口：结果里是可读的一句 + 原因进审计，不是空回复', () async {
      final up = _JsonBodyUpstream();
      final events = <AgentEvent>[];
      final r = await AgentRunner(
        transport: RemoteAgentTransport(
          post: (path, body) async => throw UnimplementedError(),
          streamPost: up.post,
        ),
        registry: AgentToolRegistry(),
        config: const AgentEngineConfig(),
        onEvent: events.add,
      ).run(userText: '你好啊');

      expect(up.calls, 1, reason: '引擎这一轮同样只许打上游一次');
      expect(r.ok, isFalse, reason: '一个字没收到还报 ok = 把故障演成成功');
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.text.trim(), isNotEmpty,
          reason: '空收口 = 屏幕上什么都不出现，就是老板那句"跟卡死了一样"');
      expect(r.text, kAgentStreamSilentReply);
      expect(r.transportError, kAgentStreamSilentReply, reason: '原因要能上屏，也要能进审计');
      expect(r.text, isNot(contains('没能给出可用的答复')), reason: '假客套不许顶掉真原因');
      expect(r.text, isNot(contains('连不上服务')),
          reason: '连上了、200 也拿到了 —— 念"连不上"会把人往拔网线的方向带');
      for (final w in _priceWords) {
        expect(r.text.contains(w), isFalse, reason: '收口文案里出现钱字：$w');
      }
      expect(events.whereType<AgentToolStarted>(), isEmpty,
          reason: '模型一个字没回，界面冒出一张"开始办"的卡就是我们在造过程');
    });

    test('那颗「重试」点得动：用户主动点可以（第二发），自动重发不行（第一发之后就没了）',
        () async {
      final up = _JsonBodyUpstream();
      final session = _RunnerSession(RemoteAgentTransport(
        post: (path, body) async => throw UnimplementedError(),
        streamPost: up.post,
      ));
      final ctrl = ui.AgentUiController(session: session, baseUrl: 'http://100.81.83.59:7900');
      addTearDown(ctrl.dispose);

      await ctrl.send('你好啊');
      await pumpEventQueue();

      // ① 没有人点过任何钮 → 上游只有那一发。自动重发被关掉了。
      expect(up.calls, 1, reason: '一次点击 = 上游一发；第二发只能由用户的指尖带来');
      // ② 屏上不是空的、也没在装干活。
      expect(ctrl.snapshot.hasDraftText, isFalse, reason: '失败收口必须把草稿收掉（clearDraft）');
      expect(ctrl.snapshot.sending, isFalse);
      expect(ctrl.snapshot.awaitingFirstCharacter, isFalse, reason: '失败了就别转圈假装还在收字');
      final said = ctrl.snapshot.entries
          .where((e) => e.role != ui.AgentEntryRole.user)
          .map((e) => e.text)
          .where((t) => t.trim().isNotEmpty)
          .toList();
      expect(said, isNotEmpty, reason: '必须有一句看得见的实话，不许空回复');
      expect(said.any((t) => t.contains('重试')), isTrue,
          reason: '那句话里就得把"点重试"这条出路一并说出来');
      // ③ 那颗钮点下去 = 把**同一句原话**再发一次。这一发是有主人的（用户点的），所以它允许。
      expect(ctrl.snapshot.lastFailedText, '你好啊',
          reason: '手里没有可重发的原话，那颗钮就是颗死钮');
      await ctrl.retryLast();
      await pumpEventQueue();
      expect(up.calls, 2, reason: '用户主动点的「重试」必须真把话再发出去，不许灰在屏幕上');
      expect(session.sent, <String>['你好啊', '你好啊'], reason: '重试 = 原样重发同一句');
    });

    // —— 对照钉子：闸门只关"拿到过响应"那一档，**真断网的自愈必须留着** ——
    test('对照：真·连接层失败（压根没连上）仍然按 maxAttempts 自愈 —— 别把该重试的也关掉',
        () async {
      var calls = 0;
      final transport = RemoteAgentTransport(
        post: (path, body) async => throw UnimplementedError(),
        streamPost: (path, body) async {
          calls++;
          // 真断网到宿主层的原形：Dio 的 connectionError —— 连响应头都没有，
          // 服务端一个字都没生成，这里重发不烧任何算力，正是该自愈的那一档。
          throw DioException(
            type: DioExceptionType.connectionError,
            requestOptions: RequestOptions(path: path),
            error: 'ClientException with SocketException: Connection refused',
          );
        },
      );
      await expectLater(
        transport.completeStream(
            AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true), null),
        throwsA(isA<AgentTransportException>()),
      );
      expect(calls, 2,
          reason: '压根没连上 ≠ 拿到过响应：这一档仍然要按 maxAttempts 重来一次，'
              '把它一起关掉就是把老板那台真断网的手机也治成"一次就放弃"');
    });

    test('对照：宿主在交出响应体之前抛的 503 / NETWORK 仍然可重试（分码处置没被带崩）', () async {
      Future<int> hitsThrowingBeforeResponse(AgentTransportException e) async {
        var n = 0;
        final transport = RemoteAgentTransport(
          post: (path, body) async => throw UnimplementedError(),
          streamPost: (path, body) async {
            n++;
            throw e; // `_withLlmStreamErrorMapping` 的形状：POST 没 resolved 就抛，带码
          },
        );
        await expectLater(
          transport.completeStream(
              AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true), null),
          throwsA(isA<AgentTransportException>()),
        );
        return n;
      }

      expect(await hitsThrowingBeforeResponse(const AgentTransportException('NETWORK', '连不上')), 2,
          reason: '连接层抖动：自愈留着');
      expect(
          await hitsThrowingBeforeResponse(
              const AgentTransportException('SERVICE_UNAVAILABLE', '没就绪', status: 503)),
          2,
          reason: '503 = 它还没开始生成，重试一次是正解，不是白烧');
      expect(await hitsThrowingBeforeResponse(const AgentTransportException('STREAM_MISSING', 'x')),
          1,
          reason: '同样是"没交出响应体"，但它是端侧自伤码 —— 老那条钉子（⑦ 组）不许被新闸门带松');
    });

    test('真 HTTP：对面 200 + application/json 整段回，服务端只被敲一次（hits == 1）', () async {
      // ①–⑦ 的替身都是"手"写的流；这一条把同一件事钉在**真 socket** 上：
      // 数的是服务端自己数到的次数，不是我们替身里的计数器。
      final r = await _hostJsonRound();
      expect(r.hits, 1,
          reason: '这是老板那次事故的唯一判据：一次点击 = 服务端一次生成、一笔账');
      expect(r.error, isNotNull, reason: '没 done 就是失败，不许演成空答复');
      expect(r.error!.code, 'STREAM_SILENT');
      expect(r.error!.retryable, isFalse);
      expect(r.error!.message, kAgentStreamSilentReply);
      expect(r.deltas, isEmpty);
    });
  });
}

// ────────────────────── ⑥⑦ 的真 HTTP 夹具（只给宿主层用） ──────────────────────

class _HostResult {
  _HostResult(
      {this.reply,
      this.error,
      this.hits = 0,
      this.chunkCount = 0,
      this.deltas = const [],
      this.body});
  final AgentLlmReply? reply;
  final AgentTransportException? error;
  final int hits;
  final int chunkCount;
  final List<String> deltas;

  /// 上游**真的收到**的请求体原文（不是单测里手搓的 Map）。
  final String? body;
}

Future<ApiClient> _hostClient(int port) async {
  SharedPreferences.setMockInitialValues({'auth_access': 'at_test', 'auth_refresh': 'rt_test'});
  final prefs = Prefs(await SharedPreferences.getInstance());
  return ApiClient(api: AppConfig(baseUrl: 'http://127.0.0.1:$port'), prefs: prefs);
}

Map<String, dynamic> _hostBody() => const {
      'turn_index': 0,
      'messages': [
        {'role': 'user', 'content': '你好啊'}
      ],
      'max_tokens': 256,
      'stream': true,
    };

/// 起一个**真** HTTP 服务：分块传输 + 逐块 `flush`（复刻真机上的分块到达），
/// 用**真的** `ApiClient`/`Dio`/`_httpStreamPost` 走一遍，再交给引擎那套拆帧/累积器收尾。
Future<_HostResult> _hostRound(List<String> frames, {String? contentEncoding}) =>
    _hostRoundBytes(frames.map(utf8.encode).toList(), contentEncoding: contentEncoding);

Future<_HostResult> _hostRoundBytes(List<List<int>> byteChunks,
    {String? contentEncoding}) async {
  var hits = 0;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    hits++;
    await req.drain<void>(); // 请求体先吸干，别让客户端卡在发送上
    final res = req.response;
    res.headers.set('content-type', 'text/event-stream; charset=utf-8');
    res.headers.set('cache-control', 'no-cache, no-transform');
    if (contentEncoding != null) res.headers.set('content-encoding', contentEncoding);
    res.bufferOutput = false; // 关缓冲：逐块 flush 出去，边界落在哪儿由网络说了算
    final payload = contentEncoding == 'gzip'
        ? <List<int>>[gzip.encode(byteChunks.expand((b) => b).toList())]
        : byteChunks;
    for (final c in payload) {
      res.add(c);
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    await res.close();
  });

  var chunkCount = 0;
  try {
    final api = await _hostClient(server.port);
    final acc = AgentStreamAccumulator();
    final parser = AgentSseStream();
    await for (final chunk in await httpStreamPostForTest(api)('/v1/agent/llm', _hostBody())) {
      chunkCount++;
      for (final f in parser.feed(chunk)) {
        acc.apply(f);
      }
    }
    return _HostResult(reply: acc.toReply(), hits: hits, chunkCount: chunkCount);
  } finally {
    await server.close(force: true);
  }
}

/// 同一条真通路，但从**引擎用的那个入口**（`RemoteAgentTransport.completeStream`）进去：
/// 断言的是"失败必须抛、不许重试第二遍、已经吐出去的字不许多"。
Future<_HostResult> _hostTransportRound(List<String> frames) async {
  var hits = 0;
  String? body;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    hits++;
    body = await utf8.decoder.bind(req).join(); // 吸干请求体，顺便留一份原文当证据
    final res = req.response;
    res.headers.set('content-type', 'text/event-stream; charset=utf-8');
    res.bufferOutput = false;
    for (final f in frames) {
      res.add(utf8.encode(f));
      await res.flush();
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    await res.close(); // 收尾由调用方决定：这里可以"不给 done"直接掐
  });

  final deltas = <String>[];
  try {
    final api = await _hostClient(server.port);
    final transport = RemoteAgentTransport(
      post: (path, body) async => throw UnimplementedError('这条用例只走流式出口'),
      streamPost: httpStreamPostForTest(api),
    );
    try {
      final reply = await transport.completeStream(
        AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true),
        (d) => deltas.add(d),
      );
      return _HostResult(reply: reply, hits: hits, deltas: deltas, body: body);
    } on AgentTransportException catch (e) {
      return _HostResult(error: e, hits: hits, deltas: deltas, body: body);
    }
  } finally {
    await server.close(force: true);
  }
}


// ──────────────────────────────── 测试替身 ────────────────────────────────

/// 只回半截正文然后断掉的会话（模拟流式途中失败）。
class _HalfBrokenSession implements ui.AgentSession {
  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;
  @override
  Future<void> send(String text) async {
    _ctl.add(const ui.AssistantTextDelta('说到一半就断了'));
    throw Exception('上游断了');
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}
  @override
  Future<void> skipQuestion(int qIdx) async {}
}

/// 可控会话：由测试决定什么时候给下一个事件，模拟"字一个一个回来"。
///
/// `send` 故意**挂着不返回**（真机上请求就是这样：控制器在 await 里等，回合由事件流推进），
/// 否则控制器的 finally 会立刻把 sending 收掉，"第一个字回来之前"那一段就测不到了。
class _HeldSession implements ui.AgentSession {
  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final _hold = Completer<void>();
  final sent = <String>[];
  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;
  @override
  Future<void> send(String text) async {
    sent.add(text);
    _ctl.add(const ui.TurnStarted(turnId: 1));
    await _hold.future;
  }

  /// 收尾：让 send 返回（模拟引擎那一轮跑完）。
  void finish() {
    if (!_hold.isCompleted) _hold.complete();
  }

  void emit(ui.AgentEvent e) => _ctl.add(e);
  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}
  @override
  Future<void> skipQuestion(int qIdx) async {}
}

// ─────────────────── ⑧ 的替身：200 + 非 event-stream 正文 ───────────────────

/// 与 `scripts/verify_agent_ui.mjs` 同一张表（智能体里一个字都不提钱，v5.9.8）。
const List<String> _priceWords = <String>[
  '⚡', '积分', '余额', '额度', '单价', '合计', '花钱', '扣费', '付费', '充钱', '充值',
  '花费', '价格', '计费', '收费', '钱', '扣', '费用', '成本', '免费', '涨价', '折扣',
];

/// 「HTTP 200 + 非 event-stream 正文」的 `AgentHttpStreamPost` 替身 ——
/// 就是那台**不认识 `stream` 的旧服务端**到端侧的形状。
///
/// 关键在它是**成功返回**的：宿主的 POST 已经拿到响应体（`await`  resolved 了 → 传输层那句
/// `responded = true` 会成立），交出来的正文却是整段 OpenAI JSON，一行 `data:` 都没有。
/// 于是 `AgentSseStream` 一帧都解不出来：既没有 `done`（`toReply()==null`），也没吐过字。
/// 旧代码在这一支抛 `NETWORK` + `status=null` → 判可重试 → 整轮原样重发 —— 本组钉的就是它。
class _JsonBodyUpstream {
  _JsonBodyUpstream({this.json = _openAiJson, this.pieces = 2});

  /// 整段回的那份正文。**故意**带一句能被误当答复的自我介绍：
  /// 我们必须在"它没按 SSE 说话"时失败，而不是顺手把这段 JSON 读成回复。
  static const String _openAiJson = '{"id":"cmpl-1","object":"chat.completion",'
      '"choices":[{"index":0,"message":{"role":"assistant",'
      '"content":"你好！我是 MusicBox 的创作助手，可以陪你把想法做成一首歌。",'
      '"reasoning":null},"finish_reason":"stop"}],'
      '"usage":{"prompt_tokens":2914,"completion_tokens":41,'
      '"completion_tokens_details":{"reasoning_tokens":0}}}';

  final String json;

  /// 切成几块到达（真机上是 TCP 分块，整段 JSON 也不会一次到位）。
  final int pieces;

  final List<Map<String, dynamic>> bodies = [];
  int get calls => bodies.length;

  AgentHttpStreamPost get post => (path, body) async {
        expect(path, '/v1/agent/llm');
        expect(body['stream'], true, reason: '我们确实按流式要的 —— 是对面不认识，不是我们没要');
        bodies.add(body);
        if (json.isEmpty) return Stream<String>.fromIterable(const <String>[]); // 200 + 零字节
        final size = (json.length / pieces).ceil();
        final out = <String>[];
        for (var i = 0; i < json.length; i += size) {
          out.add(json.substring(i, i + size > json.length ? json.length : i + size));
        }
        return Stream<String>.fromIterable(out);
      };
}

/// 跑一遍那条"200 + 整段 JSON"的通路，把抛出来的异常取回来（文案用例复用）。
Future<AgentTransportException> _throwOn(_JsonBodyUpstream up) async {
  try {
    await RemoteAgentTransport(
      post: (path, body) async => throw UnimplementedError(),
      streamPost: up.post,
    ).completeStream(AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true), null);
  } on AgentTransportException catch (e) {
    return e;
  }
  throw StateError('这一轮必须以 AgentTransportException 收口，不许返回一个空 reply 冒充答复');
}

/// 把**真的** `AgentRunner` + 真的 `RemoteAgentTransport` 包成界面认得的会话。
///
/// 为什么不用手写的 `ui.TurnFinished`：那等于我自己替引擎编一句"它是怎么收口的"，
/// 断言就成了自证。这里只照抄 `agent_bootstrap` 那一条防腐投影 ——
/// 引擎按 `transport` 收口 → `transportFailed: true` → 界面才给那颗「重试」。
class _RunnerSession implements ui.AgentSession {
  _RunnerSession(this.transport);

  final AgentTransport transport;
  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final sent = <String>[];

  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    await AgentRunner(
      transport: transport,
      registry: AgentToolRegistry(),
      config: const AgentEngineConfig(),
      onEvent: (e) {
        if (e is AgentTurnFinished) {
          _ctl.add(ui.TurnFinished(
            ok: false,
            reply: e.text,
            usedTool: false,
            transportFailed: e.stopReason == AgentStopReason.transport,
          ));
        }
      },
    ).run(userText: text);
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}
  @override
  Future<void> skipQuestion(int qIdx) async {}
}

/// 真 HTTP 版的"200 + JSON 整段回"：**服务端自己数到的**次数（不是替身里的计数器）。
///
/// 老板那次事故的唯一判据是"一次点击 = 服务端一次生成、一笔账"，所以这个数必须由
/// 被打的那一侧来数 —— 真 socket + 真 Dio + 真 `httpStreamPostForTest`。
Future<_HostResult> _hostJsonRound() async {
  var hits = 0;
  String? body;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    hits++;
    body = await utf8.decoder.bind(req).join();
    final res = req.response;
    // 旧服务端的原样：不认识 stream 这个参数，照样 200，照样 application/json 整段回。
    res.headers.set('content-type', 'application/json; charset=utf-8');
    res.write(_JsonBodyUpstream._openAiJson);
    await res.close();
  });

  final deltas = <String>[];
  try {
    final api = await _hostClient(server.port);
    final transport = RemoteAgentTransport(
      post: (path, body) async => throw UnimplementedError('这条用例只走流式出口'),
      streamPost: httpStreamPostForTest(api),
    );
    try {
      final reply = await transport.completeStream(
        AgentLlmRequest(turnIndex: 0, messages: _hi(), streaming: true),
        (d) => deltas.add(d),
      );
      return _HostResult(reply: reply, hits: hits, deltas: deltas, body: body);
    } on AgentTransportException catch (e) {
      return _HostResult(error: e, hits: hits, deltas: deltas, body: body);
    }
  } finally {
    await server.close(force: true);
  }
}
