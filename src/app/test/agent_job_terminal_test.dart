// V60 · 「job 真失败了，屏上必须看得见失败」（2026-11-29 小米13 `98fc9410` 真机取证）。
//
// 现场（证据目录 `tmp/evidence/mi13-cv16/`，第 3 轮）：执行器对同一个 job 连续上报失败 3 次，
// 服务端 `jobs` 表里那一行是 `status=failed / attempts=3 / error_code=MOCK_FAIL`，
// `audit` 里有 `job.failed`（见 `64-accounts-failure.txt`）；**屏上却什么都没收**：
//  · 步骤卡挂着「我把这次要做的事列成清单了 · 服务器已回话」（`65-r3-failed.png` 1:1 裁条核对过）；
//  · 我们自己的告警行还写着「已按你确认的这份交给后台排队，出 3 条候选，做好我会在这里放出来」；
//  · 助手气泡还写着「已经开始排队了…正在办，出来我会告诉你。」
// 失败态那六个状态字里的 `没办成` / `没连上，没办` 一次都没上屏，持续 2 分钟以上。
//
// 为什么端上要自己去拉（而不是"等服务器推"）：服务端**确实**推 —— `core/engine.js` 的
// `requeueOrFail` 走到终态时调 `bus.jobError(...)`，把 `{type:'job.done', job_id, error}`
// 发给挂在 `/ws` 上的连接；但 `lib/features/agent/**` 里**没有任何一处 import `ws_client`**
// （只有 features/create、features/mv、features/assistant 用它），智能体这条线一个字都没订阅。
// 唯一那条拉取通道 `job.status`（`tools/query_tools.dart`）要模型自己想起来才调，而且
// 装配处把响应体按 `r['job']` 解包 —— `GET /v1/jobs/:id` 的响应体**就是那一行 job 本身**，
// 没有 `job` 这一层，于是那条通道永远拿到 null。两头都指望不上，终态就到不了屏幕。
//
// 判词纪律（§6.3）：跑真装配（真 `AgentBridgeSession` + 真 `AgentUiController` + 真步骤卡），
// 只把最外层两条 HTTP 换成假的（模型回包、`GET /v1/jobs/:id`）。
// 「查不到 ≠ 失败」与「错误码不许被吞」各钉一条，都是能破坏验证的硬性质。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// ── 假的模型回包 / 假的出票通道 / 假的 job 读数（形状照服务端那三条路由）──────────

class _ScriptedTransport implements AgentTransport {
  _ScriptedTransport(this.replies);
  final List<AgentLlmReply> replies;
  int calls = 0;

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest r) async {
    final i = calls++;
    return i < replies.length ? replies[i] : replies.last;
  }
}

AgentLlmReply _toolReply(List<Map<String, String>> calls) => AgentLlmReply(
      content: '',
      toolCalls: [
        for (var i = 0; i < calls.length; i++)
          AgentToolCallDto(
            id: calls[i]['id'] ?? 'call_$i',
            name: calls[i]['name']!,
            argumentsJson: calls[i]['args'] ?? '{}',
          ),
      ],
      finishReason: AgentFinishReason.toolCalls,
      usage: const AgentUsage(promptTokens: 100, completionTokens: 30),
    );

AgentLlmReply _textReply(String t) => AgentLlmReply(
      content: t,
      finishReason: AgentFinishReason.stop,
      usage: const AgentUsage(promptTokens: 120, completionTokens: 40),
    );

/// 假的服务端出票层（`src/server/api/agent.js` 那三条路由的形状）。
class _FakeTicketServer {
  String nextJobId = 'j_b33bc6e726d76674c715'; // 真机上那个 job 的编号
  int confirmCalls = 0;

  bootstrap.AgentProposalClient get client => bootstrap.AgentProposalClient(
        issue: (body) async {
          final payload = body['payload'] is Map
              ? Map<String, dynamic>.from(body['payload'] as Map)
              : <String, dynamic>{};
          final params = <String, dynamic>{
            'count': payload['count'] ?? 3,
            'sec': payload['sec'] ?? 180,
          };
          return {
            'executed': false,
            'ticket': {
              'ticket_id': 'tk_1',
              'action': '${body['action']}',
              'status': 'pending',
              'ver': '1',
              'hash': 'htk_1',
              'diff': '出 ${params['count']} 条候选 · 大约 ${params['sec']} 秒',
              'minutes': 2,
              'params': params,
            },
          };
        },
        confirm: (id, ver, hash) async {
          confirmCalls++;
          return {
            'executed': true,
            'ticket_id': id,
            'job_id': nextJobId,
            'intent_id': 'in_agent_1',
            'params': const {'count': 3, 'sec': 180},
            // 服务端在**开工那一刻**说的那句（当时确实是排队中，这句话当时不假）。
            'reply': '好，这版已经开始排队，出 3 条候选，好了我放在这里等你听。',
          };
        },
        deny: (id) async {},
      );
}

/// 假的 `GET /v1/jobs/:id`。列表里放 `null` / 异常就能钉「查不到 ≠ 失败」；
/// 读完之后重复最后一个（"一直在跑"就用 `[_running()]`）。
class _FakeJobWatch {
  _FakeJobWatch(this.snapshots);
  final List<Object?> snapshots; // AgentJobSnapshot | null | 异常
  int calls = 0;

  Future<ui.AgentJobSnapshot?> call(String jobId) async {
    if (snapshots.isEmpty) return null;
    final i = calls < snapshots.length ? calls : snapshots.length - 1;
    calls++;
    final s = snapshots[i];
    if (s is Exception) throw s;
    return s as ui.AgentJobSnapshot?;
  }
}

ui.AgentJobSnapshot _running() => const ui.AgentJobSnapshot(status: 'running');
ui.AgentJobSnapshot _failed() => const ui.AgentJobSnapshot(
      status: 'failed',
      errorCode: 'MOCK_FAIL',
      errorMessage: 'cv16 失败路径验证：模拟执行失败',
    );
ui.AgentJobSnapshot _done() => const ui.AgentJobSnapshot(status: 'done');

/// 真装配脚手架：真引擎 + 真 `AgentBridgeSession` + 真 `AgentUiController`。
class _Harness {
  _Harness(List<AgentLlmReply> replies,
      {List<Object?> jobReads = const [], bool giveJobWatch = true})
      : transport = _ScriptedTransport(replies),
        jobs = _FakeJobWatch(jobReads) {
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(),
      librarySearch: (_, __) async => const [],
      onProposal: (p) => session.handleProposal(p),
      onEvent: (e) {
        if (!ctl.isClosed) ctl.add(e);
      },
    );
    session = bootstrap.AgentBridgeSession(
      engine: engine,
      events: ctl.stream,
      tickets: server.client,
      jobWatch: giveJobWatch ? jobs.call : null,
    );
    vm = ui.AgentUiController(
      session: session,
      tickets: session.ticketGateway,
      jobWatch: giveJobWatch ? jobs.call : null,
    );
  }

  final _ScriptedTransport transport;
  final _FakeJobWatch jobs;
  final _FakeTicketServer server = _FakeTicketServer();
  final ctl = StreamController<AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  late final bootstrap.AgentBridgeSession session;
  late final ui.AgentUiController vm;

  String get jobId => server.nextJobId;

  /// 真机上那一段：说一句灵感 → 模型提「真开始做」→ 用户点「就按这张票办」→ 服务端派单。
  Future<void> dispatch() async {
    await vm.send('来一首深夜加班听的安静纯音乐');
    await pumpEventQueue();
    final pending = vm.snapshot.ticket;
    expect(pending, isNotNull, reason: '前置：票必须挂在界面上');
    await vm.confirmTicket(pending!.id);
    await pumpEventQueue();
  }

  ui.AgentStep? jobStep() {
    final id = ui.agentJobStepId(jobId);
    for (final s in vm.snapshot.steps) {
      if (s.id == id) return s;
    }
    return null;
  }

  String? receipt() {
    final id = ui.agentJobReceiptId(jobId);
    for (final e in vm.snapshot.entries) {
      if (e.id == id) return e.text;
    }
    return null;
  }

  Future<void> dispose() async {
    // ignore: invalid_use_of_visible_for_testing_member
    vm.dispose();
    await session.dispose();
    await ctl.close();
  }
}

/// 我们这边不许再留在屏幕上的"进行时"（真机那一屏停在的就是这几句）。
const List<String> kOngoingWords = <String>[
  '已经开始排队',
  '已开始排队',
  '正在排队',
  '正在办',
  '做好我会在这里放出来',
  '好了我会放在这里等你听',
];

void main() {
  group('V60 · job 终态必须上屏（真机 2026-11-29 小米13）', () {
    test('V60-① job failed ⇒ 那条回执步骤落到 没办成，error_code 原样可见', () async {
      final h = _Harness([
        _toolReply([
          {
            'name': 'music.propose_generate',
            'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
          }
        ]),
        _textReply('好，交给后台了。'),
      ], jobReads: [_failed()]);
      addTearDown(h.dispose);

      await h.dispatch();
      // 派单那一刻：有真 job 句柄 = 真在跑，这一档允许说「正在办」（它不是编的）。
      final before = h.jobStep();
      expect(before, isNotNull, reason: '服务端真建出了任务，屏幕上就该有这一条回执');
      expect(before!.truth, AgentStepTruth.working);
      expect(agentStepTruthLabel(before.truth), '正在办');

      await h.vm.syncJobsOnce(); // = 真源那一眼（GET /v1/jobs/:id）

      final after = h.jobStep();
      expect(after, isNotNull);
      expect(after!.truth, AgentStepTruth.failed,
          reason: '库里那一行是 status=failed / attempts=3，还挂着「正在办」＝把失败说成在跑');
      expect(agentStepTruthLabel(after.truth), '没办成',
          reason: '状态字只许走那六档真值（agent_offline_copy.dart）');
      expect(after.detail, contains('MOCK_FAIL'),
          reason: '错误码是排查线索，用户报障时能直接念给我们听，不许吞');
      expect(after.state, ui.AgentStepState.skipped,
          reason: '还在 running 就等于"这一屏永远在转"');
    });

    test('V60-② 失败之后我们那条回执上不许再有任何"进行时"', () async {
      final h = _Harness([
        _toolReply([
          {
            'name': 'music.propose_generate',
            'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
          }
        ]),
        _textReply('好，交给后台了。'),
      ], jobReads: [_failed()]);
      addTearDown(h.dispose);

      await h.dispatch();
      expect(h.receipt(), isNotNull, reason: '派单那一刻必须有一句我们自己的回执');
      expect(h.receipt(), contains('排队'),
          reason: '那一刻它真在排队，这句当时不假 —— 判的是它后来有没有被改成实话');

      await h.vm.syncJobsOnce();

      final r = h.receipt() ?? '';
      expect(r, contains('没办成'), reason: '终态是失败，这句就得跟着改成失败');
      expect(r, contains('MOCK_FAIL'), reason: '后台回的是哪个码，屏幕上就念哪个码');
      for (final w in kOngoingWords) {
        expect(r.contains(w), isFalse, reason: '已经失败了还挂着进行时「$w」＝真机那一屏');
      }
      // 步骤卡这一侧同样不许留在进行时
      final step = h.jobStep()!;
      expect(agentStepTruthLabel(step.truth), isNot('正在办'));
    });

    testWidgets('V60-③ 真渲染：步骤卡上那几个字必须是「没办成」，错误码要看得见', (tester) async {
      final h = _Harness([
        _toolReply([
          {
            'name': 'music.propose_generate',
            'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
          }
        ]),
        _textReply('好，交给后台了。'),
      ], jobReads: [_failed()]);
      addTearDown(h.dispose);
      // 派单这段跑在**真异步**里：`testWidgets` 的 body 在 FakeAsync 区，`pumpEventQueue()`
      // 与引擎内部的 `Future.delayed` 都靠假时钟推进，没人 pump 就永远等不到 —— 第一次写这
      // 条时它就在这儿挂了 10 分钟（TimeoutException after 0:10:00）。渲染部分照旧走假时钟。
      await tester.runAsync(() async {
        await h.dispatch();
        await h.vm.syncJobsOnce();
        await pumpEventQueue();
      });

      // 判的是**我们自己的两处呈现**：步骤流（状态字挂在那儿）+ 我们那条回执气泡。
      // 刻意不整页 pump `AgentCocreatePage`：那一屏里还挂着助手气泡 = 模型的原话，
      // 端侧不许拿判据去砍它（今天的纪律：修源头，不修嘴）—— 把它圈进"屏上不许出现进行时"
      // 的判词里，就等于变相审查服务器的回话。缺陷 B 在 prompt 层收它。
      tester.view.physicalSize = const Size(430, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final receiptEntry = h.vm.snapshot.entries
          .firstWhere((e) => e.id == ui.agentJobReceiptId(h.jobId));
      await tester.pumpWidget(MaterialApp(
        theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                AgentStepFlow(steps: h.vm.snapshot.steps),
                AgentChatBubble(entry: receiptEntry),
              ],
            ),
          ),
        ),
      ));
      await tester.pump();

      final stepFlow = find.byType(AgentStepFlow);
      final bubble = find.byType(AgentChatBubble);
      expect(find.descendant(of: stepFlow, matching: find.text('没办成')), findsWidgets,
          reason: '失败必须出现在这一屏，不是只写在 state 里（真机上它 2 分钟都没出现过）');
      expect(
          find.descendant(of: stepFlow, matching: find.textContaining('MOCK_FAIL')),
          findsWidgets,
          reason: '错误码要看得见，用户报障时能直接念给我们听');
      expect(find.descendant(of: bubble, matching: find.textContaining('没办成')),
          findsOneWidget,
          reason: '我们那条回执整条要跟着改成失败，而不是在旁边再贴一句新的');
      for (final w in kOngoingWords) {
        expect(find.descendant(of: stepFlow, matching: find.textContaining(w)),
            findsNothing,
            reason: '步骤卡上还挂着进行时「$w」＝真机那一屏');
        expect(find.descendant(of: bubble, matching: find.textContaining(w)),
            findsNothing,
            reason: '我们自己的回执上还挂着进行时「$w」＝真机那一屏');
      }
    });

    test('V60-④ 查不到 ≠ 失败：job 查询抛错或没这一行，不许把在跑的任务判死', () async {
      for (final probe in <Object?>[
        null, // 服务端没这一行 / 响应体空
        Exception('network down'), // 打不通
      ]) {
        final h = _Harness([
          _toolReply([
            {
              'name': 'music.propose_generate',
              'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
            }
          ]),
          _textReply('好，交给后台了。'),
        ], jobReads: [probe]);
        addTearDown(h.dispose);
        await h.dispatch();
        await h.vm.syncJobsOnce();
        final s = h.jobStep();
        expect(s, isNotNull);
        expect(s!.truth, AgentStepTruth.working,
            reason: '没有凭据就宣判失败＝另一种撒谎（与 MV V46-④ 同一口径）');
        expect(agentStepTruthLabel(s.truth), '正在办');
        expect(h.receipt() ?? '', isNot(contains('没办成')));
      }
    });

    test('V60-⑤ 成功终态：状态字是 服务器已回话，不许冒出 没办成', () async {
      final h = _Harness([
        _toolReply([
          {
            'name': 'music.propose_generate',
            'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
          }
        ]),
        _textReply('好，交给后台了。'),
      ], jobReads: [_done()]);
      addTearDown(h.dispose);
      await h.dispatch();
      await h.vm.syncJobsOnce();
      final s = h.jobStep()!;
      expect(s.truth, AgentStepTruth.serverDone);
      expect(agentStepTruthLabel(s.truth), '服务器已回话');
      expect(agentMayShowSuccess(s.truth), isTrue,
          reason: '后台真把这一批做完了 —— 唯一配亮绿灯的一档');
      expect((h.receipt() ?? '').contains('没办成'), isFalse);
    });

    test('V60-⑥ 终态之后不许再反复打接口（别把服务端当轮询靶子）', () async {
      final h = _Harness([
        _toolReply([
          {
            'name': 'music.propose_generate',
            'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
          }
        ]),
        _textReply('好，交给后台了。'),
      ], jobReads: [_failed()]);
      addTearDown(h.dispose);
      await h.dispatch();
      await h.vm.syncJobsOnce();
      final afterFirst = h.jobs.calls;
      await h.vm.syncJobsOnce();
      await h.vm.syncJobsOnce();
      expect(h.jobs.calls, afterFirst,
          reason: '一次定性；已经终态的任务不该再被反复查（与 MV V46-⑦ 同一口径）');
    });

    test('V60-⑦ 用户又发一句，不许把还在跑的那一批扫成"没等到结果"', () async {
      final h = _Harness([
        _toolReply([
          {
            'name': 'music.propose_generate',
            'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
          }
        ]),
        _textReply('好，交给后台了。'),
        _textReply('在等它。'),
      ], jobReads: [_running(), _failed()]);
      addTearDown(h.dispose);
      await h.dispatch();
      // 用户又打了一句（`TurnStarted` 会把还挂在 running 的旧卡判成 skipped+failed）
      await h.vm.send('再多来两条');
      await pumpEventQueue();
      final s = h.jobStep();
      expect(s, isNotNull);
      expect(s!.truth, AgentStepTruth.working,
          reason: '任务在库里还在跑，凭空说它"没办成"就是我们在演失败 —— 它得由真源定性');
      await h.vm.syncJobsOnce();
      expect(h.jobStep()!.truth, AgentStepTruth.working,
          reason: '真源说还在跑（status=running），那就还在跑 —— 拿"没等到"当失败是另一种撒谎');
      await h.vm.syncJobsOnce();
      expect(h.jobStep()!.truth, AgentStepTruth.failed,
          reason: '真源说 failed 才算失败');
    });

    test('V60-⑧ 接线锁：会话带得出 job 读数就必须交给控制器；带不出就不许凭空轮询', () async {
      final withWatch = _Harness([_textReply('你好。')]);
      addTearDown(withWatch.dispose);
      expect(withWatch.session, isA<ui.AgentJobWatchCapableSession>(),
          reason: '会话必须把"能不能查任务"这件事说出来，接线处才知道该不该挂');
      expect((withWatch.session as ui.AgentJobWatchCapableSession).jobWatch, isNotNull);
      final container = ProviderContainer(overrides: [
        ui.agentSessionProvider.overrideWithValue(withWatch.session),
      ]);
      addTearDown(container.dispose);
      expect(container.read(ui.agentUiProvider.notifier).watchesJobs, isTrue,
          reason: 'provider 漏把 jobWatch 交给控制器 = 修好了也没人调用（真机上就是这种"修了等于没修"）');
      await container.read(ui.agentUiProvider.notifier).syncJobsOnce();
      expect(withWatch.jobs.calls, 0, reason: '还没派出过任务，一次都不该打');

      final blind = _Harness([_textReply('你好。')], giveJobWatch: false);
      addTearDown(blind.dispose);
      expect((blind.session as ui.AgentJobWatchCapableSession).jobWatch, isNull,
          reason: '没这条通道就明说没有，不许拿别的东西凑');
      final c2 = ProviderContainer(overrides: [
        ui.agentSessionProvider.overrideWithValue(blind.session),
      ]);
      addTearDown(c2.dispose);
      expect(c2.read(ui.agentUiProvider.notifier).watchesJobs, isFalse);
    });
  });
}
