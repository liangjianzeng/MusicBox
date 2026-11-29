// V61 · 「失败终态必须**默认就在屏上**」+ 三条把失败吞掉的路（2026-11-29 小米13 `98fc9410` / `.ag7` 真机第二轮）。
//
// 上一版（`3542469`）把 job 的终态接上了真源，state 里确实是对的 —— 真机上**屏上没对**：
//  · 帧 `71/72/73-r5-failed*.png`（收起态）：那一条屏上没有任何 job 状态行；
//  · `75-r5-receipt-expanded.png`：`没办成 + MOCK_FAIL · <原话>` 只存在于默认折叠的
//    「刚才 N 步 · 看」里面 —— 取证那个 agent 是**误点「看」**才拍到的。
// 根因不是"没算出失败"，是**收起态只摆"最近有动静的那一条"**：job 定性之后只要屏幕上还有
// 别的东西动过（模型又起了一步、下一条工具卡回了话），那条失败就被挤进折叠里。
// 「查一眼折叠才看得见失败」不叫看得见 —— 判词要的是**不点任何东西就在屏上**。
//
// 另一侧是三条把失败**整个吞掉**的路（一条比一条隐蔽）：
//  1. `confirmBrief` 的 `catch`：派单那一跳抛了，界面上只留一条 error 行，
//     用户已经拍过板的那一步在屏上一个字没留 —— 网络瞬断时那张卡压根没上过屏；
//  2. `TicketSettled` 撞上 `confirming=true`：回执被 `if (!state.confirming)` 整条跳过，
//     跳过后没有任何补救路径（派单那一跳要是一直不返回，这条就永远不存在）；
//  3. `_jobPollMax` 用尽后 `_jobTimer` 一 cancel 就**永不重挂** —— 网络恢复也不会再问一句，
//     终态永远到不了界面（真机那两分钟就是这么停住的）。
//
// 三条反面（上一版定过的调子，这里一并钉住，不许为了"看得见"把它们破坏）：
//  · job 真 done 时那条 job 卡不许冒出 `没办成`；
//  · `syncJobsOnce` 查不到 / 抛错时一个字都不许改，问满停手**不宣判**；
//  · 「刚才 N 步 · 看」那颗钮永远可点，折叠交互不动。
//
// 判词纪律：真渲染。① 组整页 pump `AgentCocreatePage`（收起态 = 一个字都没点过），
// 断的是**视口里读得到**的那几个字，不是 state 字段 —— 上一版就是 state 对、屏上没有。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart' as eng;
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';

// ── 假的模型回包 / 假的出票层 / 假的 job 读数（形状照服务端那三条路由）────────────
// 与 `agent_job_terminal_test.dart` 同一口径：跑真装配（真引擎 + 真防腐层 + 真控制器 +
// 真步骤卡），只把最外层两条 HTTP 换成假的。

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

bootstrap.AgentProposalClient _proposalClient(String jobId) =>
    bootstrap.AgentProposalClient(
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
            'diff': '出 ${params['count']} 条候选',
            'minutes': 2,
            'params': params,
          },
        };
      },
      confirm: (id, ver, hash) async => {
        'executed': true,
        'ticket_id': id,
        'job_id': jobId,
        'intent_id': 'in_agent_1',
        'params': const {'count': 3, 'sec': 180},
        'reply': '好，这版已经开始排队，出 3 条候选，好了我放在这里等你听。',
      },
      deny: (id) async {},
    );

/// 会话套一层**注入口**：真事件照原样过，测试要"job 定性之后屏上还有别的动静"时
/// 直接从注入口推 —— 与 `agent_layout_compact_test` 里 `_FakeSession.tool/result` 同一做法。
class _InjectSession implements AgentSession {
  _InjectSession(this._inner) {
    _inner.events.listen(_out.add);
    _in.stream.listen(_out.add);
  }

  final AgentSession _inner;
  final _out = StreamController<AgentEvent>.broadcast(sync: true);
  final _in = StreamController<AgentEvent>.broadcast(sync: true);

  @override
  Stream<AgentEvent> get events => _out.stream;

  void inject(AgentEvent e) => _in.add(e);

  @override
  Future<void> send(String text) => _inner.send(text);

  @override
  Future<void> answer(int qIdx, int? optionIdx) => _inner.answer(qIdx, optionIdx);

  @override
  Future<void> skipQuestion(int qIdx) => _inner.skipQuestion(qIdx);

  Future<void> dispose() async {
    await _in.close();
    await _out.close();
  }
}

class _FakeJobWatch {
  _FakeJobWatch(this.snapshots);
  final List<Object?> snapshots; // AgentJobSnapshot | null | 异常
  int calls = 0;

  Future<AgentJobSnapshot?> call(String jobId) async {
    if (snapshots.isEmpty) return null;
    final i = calls < snapshots.length ? calls : snapshots.length - 1;
    calls++;
    final s = snapshots[i];
    if (s is Exception) throw s;
    return s as AgentJobSnapshot?;
  }
}

AgentJobSnapshot _running() => const AgentJobSnapshot(status: 'running');
AgentJobSnapshot _failed() => const AgentJobSnapshot(
      status: 'failed',
      errorCode: 'MOCK_FAIL',
      errorMessage: 'ag7 失败路径验证：模拟执行失败',
    );
AgentJobSnapshot _done() => const AgentJobSnapshot(status: 'done');

const String _jobId = 'j_b33bc6e726d76674c715';

/// 真装配脚手架（整页判词用它）：真引擎 + 真 `AgentBridgeSession` + 真控制器。
class _Harness {
  _Harness(List<AgentLlmReply> replies, {List<Object?> jobReads = const []})
      : transport = _ScriptedTransport(replies),
        jobs = _FakeJobWatch(jobReads) {
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(),
      librarySearch: (_, __) async => const [],
      onProposal: (p) => bridge.handleProposal(p),
      onEvent: (e) {
        if (!ctl.isClosed) ctl.add(e);
      },
    );
    bridge = bootstrap.AgentBridgeSession(
      engine: engine,
      events: ctl.stream,
      tickets: _proposalClient(_jobId),
      jobWatch: jobs.call,
    );
    session = _InjectSession(bridge);
    // 控制器吃**套了注入口**的那条流：真事件一个字不改，测试补的那一步也从这里进。
    vm = AgentUiController(
      session: session,
      tickets: bridge.ticketGateway,
      jobWatch: jobs.call,
    );
  }

  final _ScriptedTransport transport;
  final _FakeJobWatch jobs;
  final ctl = StreamController<eng.AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  late final bootstrap.AgentBridgeSession bridge;
  late final _InjectSession session;
  late final AgentUiController vm;
  bool _disposed = false;
  bool _stopped = false;

  /// 收尾：把轮询表摘掉（`testWidgets` 结尾见到没_cancel_的 Timer 会直接判失败）。
  void stopTimers() {
    if (_stopped) return;
    _stopped = true;
    vm.dispose();
  }

  String get jobId => _jobId;

  /// 真机那一段：说一句灵感 → 模型提「真开始做」→ 用户拍板 → 服务端派单。
  Future<void> dispatch() async {
    await vm.send('来一首深夜加班听的安静纯音乐');
    await pumpEventQueue();
    final pending = vm.snapshot.ticket;
    expect(pending, isNotNull, reason: '前置：票必须挂在界面上');
    await vm.confirmTicket(pending!.id);
    await pumpEventQueue();
  }

  /// 「job 定性之后屏幕上还有别的动静」—— 真机收起态露面的就是后来那条工具卡。
  void laterStepMoved({String id = 'late_1', String label = '再去库里捞两条能参考的'}) {
    session.inject(ToolCallRequested(AgentToolCall(
        id: id,
        name: 'library.search',
        arguments: const <String, dynamic>{},
        label: label)));
    session.inject(ToolResultReceived(
        toolCallId: id,
        ok: true,
        summary: null,
        toolName: 'library.search',
        serverBacked: true));
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    stopTimers();
    await session.dispose();
    await bridge.dispose();
    await ctl.close();
  }
}

/// 可控的假会话：能把 `send` 卡在半路（gate）、能让它抛（throwOnSend）。
class _FakeSession implements AgentSession {
  final StreamController<AgentEvent> ctl =
      StreamController<AgentEvent>.broadcast(sync: true);
  Object? throwOnSend;
  Completer<void>? gate;
  void Function()? beforeThrow;
  final sent = <String>[];

  @override
  Stream<AgentEvent> get events => ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    if (gate != null) await gate!.future;
    if (throwOnSend != null) {
      beforeThrow?.call(); // 让用例把"请求半路才断"演成 catch 里读到的那个样子
      throw throwOnSend!;
    }
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}

  @override
  Future<void> skipQuestion(int qIdx) async {}

  Future<void> dispose() async => ctl.close();
}

// ── 屏上读数：只看**真的在视口里**的那些字 ──────────────────────────────────────
//
// 只断 state 字段是上一版被抓的原因（state 对、屏上没有）。这里一律"渲染出来 + 在视口内"。
List<String> _visibleTexts(WidgetTester tester, [Finder? scope]) {
  final screen = tester.getRect(find.byType(MaterialApp));
  final finder =
      scope == null ? find.byType(Text) : find.descendant(of: scope, matching: find.byType(Text));
  final out = <String>[];
  for (final e in finder.evaluate()) {
    final w = e.widget as Text;
    final t = w.data ?? w.textSpan?.toPlainText() ?? '';
    if (t.trim().isEmpty) continue;
    final r = tester.getRect(find.byWidget(w));
    if (r.bottom <= screen.top + 1 || r.top >= screen.bottom - 1) continue; // 整条在视口外
    out.add(t);
  }
  return out;
}

bool _sees(WidgetTester tester, String needle, [Finder? scope]) =>
    _visibleTexts(tester, scope).any((t) => t.contains(needle));

/// 点开「刚才 N 步 · 看」—— 反面判词用它去核对**折叠清单里**的那条有没有被偷偷改口。
Future<void> _expandFlow(WidgetTester tester) async {
  await tester.tap(find.byKey(AgentStepFlow.toggleKey));
  await _frames(tester);
}

/// 版面里那些**一直在动**的东西（背景墨效、呼吸的圈）会让 `pumpAndSettle` 永远停不下来 ——
/// 只 pump 固定几帧，别把测试挂在那儿。
Future<void> _frames(WidgetTester tester, {int n = 8}) async {
  for (var i = 0; i < n; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _pumpPage(WidgetTester tester, AgentUiController vm, AgentSession s,
    {Size size = const Size(393, 850)}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(ProviderScope(
    overrides: [agentSessionProvider.overrideWithValue(s)],
    child: MaterialApp(
      theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
      home: AgentCocreatePage(controller: vm, enableVoice: false),
    ),
  ));
  await _frames(tester);
}

Future<void> _pumpFlow(WidgetTester tester, AgentUiController vm) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(393, 850);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
    home: Scaffold(
      body: SingleChildScrollView(
        child: AgentStepFlow(key: const ValueKey('agent-step-flow'), steps: vm.snapshot.steps),
      ),
    ),
  ));
  await _frames(tester, n: 3);
}

const List<Map<String, String>> _proposeCall = [
  {
    'name': 'music.propose_generate',
    'args': '{"intent_id":"in_agent_1","reason":"就用这一版","count":"3"}'
  }
];

List<AgentLlmReply> _replies() => [
      _toolReply(_proposeCall),
      _textReply('好，交给后台了。'),
    ];

String? _receiptOf(AgentUiState st, String jobId) {
  final id = agentJobReceiptId(jobId);
  for (final e in st.entries) {
    if (e.id == id) return e.text;
  }
  return null;
}

/// 那条 job 卡（`agent-job:<id>`）现在屏上说的是哪句。
Finder get _flow => find.byType(AgentStepFlow);

void main() {
  group('V61-① 失败终态必须默认就在屏上（不许先点「看」）', () {
    /// 真机那两分钟：派单 → 真源那一眼定性 → 屏幕上又有别的步动了 → 整页 pump（一个字没点过）。
    Future<_Harness> scenario(WidgetTester tester, List<Object?> jobReads) async {
      final h = _Harness(_replies(), jobReads: jobReads);
      addTearDown(h.dispose);
      await tester.runAsync(() async {
        await h.dispatch();
        await h.vm.syncJobsOnce(); // = 真源那一眼：库里是 status=failed / attempts=3
        await pumpEventQueue();
      });
      h.laterStepMoved(); // 真机收起态露面的就是后来这条工具卡
      await _pumpPage(tester, h.vm, h.session);
      // 前置自检：按"最近有动静"该摆出来的是**别的**步 —— 否则这条判词什么都没判。
      expect(h.vm.snapshot.steps.last.id, 'late_1',
          reason: '前置自检失效：最后动过的不是那条工具卡，这条用例没在判"被挤进折叠"那种病');
      expect(find.text('收起'), findsNothing, reason: '前置：一个字都没点过 = 收起态');
      return h;
    }

    testWidgets('job failed 且屏上后来还有别的动静：收起态仍要读到那条失败 + MOCK_FAIL',
        (tester) async {
      final h = await scenario(tester, [_failed()]);

      expect(_sees(tester, kAgentJobFailedLabel, _flow), isTrue,
          reason: 'job 已经 failed，收起态屏上必须**常驻**一条失败呈现；真机上它只活在'
              '「刚才 N 步 · 看」里面（71/72/73 收起态什么都没，75 是误点「看」才拍到的）');
      expect(_sees(tester, '没办成', _flow), isTrue,
          reason: '状态字必须走 agentStepTruthLabel 那六档里的 `没办成`，一个字不许改');
      expect(_sees(tester, 'MOCK_FAIL', _flow), isTrue,
          reason: '后台回的 error_code 要原样在屏上，用户报障时能直接念给我们听');
      // 折叠入口永远可点、字还是那个字（不许为了"看得见"把它禁掉或挪走）。
      expect(find.byKey(AgentStepFlow.toggleKey), findsOneWidget);
      expect(_sees(tester, '看'), isTrue, reason: '「刚才 N 步 · 看」不许被禁用或改名');
      h.stopTimers();
    });

    testWidgets('聊天往上推一屏，那条失败呈现不许跟着滚走（常驻状态，不是可滚走的历史）',
        (tester) async {
      final h = await scenario(tester, [_failed()]);
      expect(_sees(tester, kAgentJobFailedLabel, _flow), isTrue, reason: '前置：收起态就得在屏上');

      final chat = find.byKey(const ValueKey('agent-chat-stream'));
      expect(chat, findsOneWidget);
      await tester.drag(chat, const Offset(0, -320));
      await _frames(tester);

      expect(_sees(tester, kAgentJobFailedLabel, _flow), isTrue,
          reason: '把聊天流往上推一屏，失败那条不许随之滚出视口 —— 判词要的是"不点任何东西就在屏上"');
      expect(_sees(tester, 'MOCK_FAIL', _flow), isTrue);
      h.stopTimers();
    });

    testWidgets('反面：job 真 done 时那条 job 卡不许冒出「没办成」', (tester) async {
      final h = await scenario(tester, [_done()]);
      expect(_sees(tester, kAgentJobFailedLabel), isFalse,
          reason: '后台真把这一批出完了还写着"这一批没办成"＝另一种撒谎（为了看得见最容易踩的坑）');
      expect(_sees(tester, 'MOCK_FAIL'), isFalse);
      expect(_sees(tester, '没办成', _flow), isFalse);
      expect(_sees(tester, kAgentJobDoneLabel, _flow), isTrue,
          reason: 'done 那一档说的是这句，状态字 服务器已回话');
      expect(_sees(tester, '服务器已回话', _flow), isTrue);
      h.stopTimers();
    });

    testWidgets('反面：查不到（返回 null）时一个字都不许改，也不宣判', (tester) async {
      final h = await scenario(tester, [null]);
      // 屏上（一个字没点过）：不许凭空冒出任何定性。
      expect(_sees(tester, kAgentJobFailedLabel), isFalse,
          reason: '没读到东西就说没办成 = 把我们自己的没问着说成后台的失败（与 V46-④ 同一口径）');
      expect(_sees(tester, 'MOCK_FAIL'), isFalse);
      // 折叠清单里那一条也原样：'查不到 = 什么都别改'，连'在等它回话'这句都不许换。
      await _expandFlow(tester);
      expect(_sees(tester, kAgentJobWaitingLabel, _flow), isTrue, reason: '查不到就维持原来那句，一个字不改');
      expect(_sees(tester, '没办成', _flow), isFalse);
      expect(_sees(tester, '没连上，没办', _flow), isFalse, reason: '这一档更不许凭空点出来');
      h.stopTimers();
    });

    testWidgets('反面：真源那一跳抛错时一个字都不许改，也不宣判', (tester) async {
      final h = await scenario(tester, [Exception('打不通')]);
      expect(_sees(tester, kAgentJobFailedLabel), isFalse,
          reason: '我们自己的那一跳抛了，就把它说成后台办砸了 —— 主语错位');
      expect(_sees(tester, 'MOCK_FAIL'), isFalse);
      await _expandFlow(tester);
      expect(_sees(tester, kAgentJobWaitingLabel, _flow), isTrue, reason: '抛错也维持原句，等下一次');
      expect(_sees(tester, '没办成', _flow), isFalse);
      expect(_sees(tester, '没连上，没办', _flow), isFalse);
      h.stopTimers();
    });
  });

  group('V61-② 三条把失败吞掉的路', () {
    testWidgets('派单请求抛了、判据此刻说连不上：屏上必须留「没连上，没办」那一条', (tester) async {
      final s = _FakeSession()
        ..throwOnSend = const AgentTransportException('NETWORK', '连不上服务器');
      var online = true;
      s.beforeThrow = () => online = false; // 按下「开始做」时链路是好的，请求半路才断
      final vm = AgentUiController(session: s, isOnline: () => online);
      await vm.confirmBrief();
      await tester.pump();
      await _pumpFlow(tester, vm);

      expect(_sees(tester, '没连上，没办', _flow), isTrue,
          reason: '判据说连不上 ⇒ 六档里的 `没连上，没办` 必须上屏；真机上这条只在 error 行里一闪，'
              '用户已经拍过板的那一步在屏上一个字没留');
      expect(_sees(tester, '正在办', _flow), isFalse, reason: '没交上去却挂着进行时＝真机那一屏');
      expect(vm.snapshot.lastFailedText, isNotNull,
          reason: '用户已经确认过的那句话不许被吞 —— 「重试」要有弹药（离线不许吞输入，今天定过）');
      vm.dispose();
      await s.dispose();
    });

    testWidgets('派单请求抛了、判据说明明连着：屏上必须留「没办成」那一条', (tester) async {
      final s = _FakeSession()..throwOnSend = StateError('后端炸了');
      final vm = AgentUiController(session: s, isOnline: () => true);
      await vm.confirmBrief();
      await tester.pump();
      await _pumpFlow(tester, vm);

      expect(_sees(tester, '没办成', _flow), isTrue,
          reason: '判据说在线、请求却失败 ⇒ 真值是 `没办成`，六档之外一个字不许造');
      expect(_sees(tester, '没连上，没办', _flow), isFalse,
          reason: '判据没说连不上就凭空写"连不上"是另一种谎报（今天刚拆掉"超时被当断网"）');
      vm.dispose();
      await s.dispose();
    });

    test('TicketSettled 撞上 confirming=true：那条按 job 编号为键的卡不许被丢掉', () async {
      final s = _FakeSession()..gate = Completer<void>();
      final jobs = _FakeJobWatch([_running(), _failed()]);
      final vm = AgentUiController(session: s, jobWatch: jobs.call);

      final inflight = vm.confirmBrief(); // confirming = true，send 卡在 gate 上
      await pumpEventQueue();
      expect(vm.snapshot.confirming, isTrue, reason: '前置：这一条判的就是 confirming=true 那一瞬');

      s.ctl.add(const TicketSettled(ticketId: 'tk_1', jobId: 'j_9', count: 3));
      await pumpEventQueue();

      expect(_receiptOf(vm.snapshot, 'j_9'), isNotNull,
          reason: '服务端已经建出任务了，回执却被 `!state.confirming` 整条跳过 —— 跳过后没有任何补救路径：'
              '派单这一跳要是不返回，屏上永远没有这一条');
      expect(_receiptOf(vm.snapshot, 'j_9'), contains('排队'));

      s.gate!.complete();
      await inflight;
      await vm.syncJobsOnce(); // 第一眼：还在跑 —— 未到终态不改口
      expect(_receiptOf(vm.snapshot, 'j_9'), contains('排队'));
      await vm.syncJobsOnce(); // 第二眼：真源说 failed ⇒ 同一个键**改口**，不许再贴一条
      expect(_receiptOf(vm.snapshot, 'j_9'), contains('没办成'));
      expect(_receiptOf(vm.snapshot, 'j_9'), contains('MOCK_FAIL'));
      expect(
        vm.snapshot.entries.where((e) => e.id == agentJobReceiptId('j_9')).length,
        1,
        reason: '按 job 编号为键 = 改口，不是再贴一条新的',
      );
      vm.dispose();
      await s.dispose();
    });

    testWidgets('盯梢预算用尽 ⇒ 停手；判据从"连不上"翻回"连得上" ⇒ 必须能续上盯', (tester) async {
      final s = _FakeSession();
      var online = true;
      var calls = 0;
      final vm = AgentUiController(
        session: s,
        isOnline: () => online,
        jobWatch: (id) async {
          calls++;
          return const AgentJobSnapshot(status: 'running'); // 一直在跑，永不终态
        },
        jobPollEvery: const Duration(seconds: 5),
        jobPollMax: 3,
      );
      s.ctl.add(const TicketSettled(ticketId: 'tk_1', jobId: 'j_9', count: 3));
      await tester.pump();

      for (var i = 0; i < 3; i++) {
        await vm.syncJobsOnce();
      }
      expect(calls, 3, reason: '前置：问满三次（预算 = jobPollMax）');
      final stopped = calls;
      await tester.pump(const Duration(seconds: 40));
      expect(calls, stopped, reason: '问满就该停手：继续敲服务端不改变任何事实');

      // 网络真断了又真回来（判据 = 现有那套真在线判据，端侧不自己造"看起来在线"）。
      online = false;
      await tester.pump(const Duration(seconds: 45));
      online = true;
      await tester.pump(const Duration(seconds: 45));
      expect(calls, greaterThan(stopped),
          reason: '预算用尽后 `_jobTimer` 一 cancel 就永不重挂 —— 网络恢复了也没人再去问一句，'
              '终态永远到不了界面（真机 71/72/73 那两分钟就是这么停住的）');
      vm.dispose();
      await s.dispose();
    });

    testWidgets('预算用尽后用户一有动静就该重新起盯（不必等网络翻转）', (tester) async {
      final s = _FakeSession();
      var calls = 0;
      final vm = AgentUiController(
        session: s,
        isOnline: () => true,
        jobWatch: (id) async {
          calls++;
          return const AgentJobSnapshot(status: 'running');
        },
        jobPollEvery: const Duration(seconds: 5),
        jobPollMax: 3,
      );
      s.ctl.add(const TicketSettled(ticketId: 'tk_1', jobId: 'j_9', count: 3));
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await vm.syncJobsOnce();
      }
      final stopped = calls;
      await tester.pump(const Duration(seconds: 60));
      expect(calls, stopped, reason: '前置：预算用尽，已经停手');

      await vm.send('刚那批怎么样了');
      await tester.pump();
      await tester.pump(const Duration(seconds: 30));
      expect(calls, greaterThan(stopped),
          reason: '用户都开口问了一句，还一次都不去问真源 = 屏上那句话永远停在「正在办」');
      vm.dispose();
      await s.dispose();
    });

    testWidgets('反面：判据没翻转、用户也没动静 ⇒ 不许变成无限轮询烧电', (tester) async {
      final s = _FakeSession();
      var calls = 0;
      final vm = AgentUiController(
        session: s,
        isOnline: () => true,
        jobWatch: (id) async {
          calls++;
          return const AgentJobSnapshot(status: 'running');
        },
        jobPollEvery: const Duration(seconds: 5),
        jobPollMax: 3,
      );
      s.ctl.add(const TicketSettled(ticketId: 'tk_1', jobId: 'j_9', count: 3));
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        await vm.syncJobsOnce();
      }
      final stopped = calls;
      await tester.pump(const Duration(minutes: 10));
      expect(calls, stopped,
          reason: '恢复时要能续，但没人恢复、没人问 ⇒ 就该一直停着 —— 拿常驻轮询换"看得见"是另一种事故');
      vm.dispose();
      await s.dispose();
    });

    test('反面：查不到 / 抛错时一个字都不许改（问满停手也不宣判）', () async {
      for (final probe in <Object?>[null, Exception('打不通')]) {
        final s = _FakeSession();
        final jobs = _FakeJobWatch([probe]);
        final vm = AgentUiController(session: s, jobWatch: jobs.call);
        s.ctl.add(const TicketSettled(ticketId: 'tk_1', jobId: 'j_9', count: 3));
        await pumpEventQueue();
        final before = _receiptOf(vm.snapshot, 'j_9');
        await vm.syncJobsOnce();
        expect(_receiptOf(vm.snapshot, 'j_9'), before,
            reason: '没问到 = 什么都别改；把没读到的东西说成失败是上一版定过的红线');
        final step = vm.snapshot.steps.firstWhere((x) => x.id == agentJobStepId('j_9'));
        expect(step.truth, AgentStepTruth.working);
        expect(agentStepTruthLabel(step.truth), '正在办');
        vm.dispose();
        await s.dispose();
      }
    });
  });
}
