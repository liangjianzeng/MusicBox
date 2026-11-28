/// 首轮整片重置的回归钉（2026-11-29，lead 指定）。
///
/// 老板真机现场（小米13 `com.musicbox.musicbox.mi13`，2026-11-28 两轮独立记录）：
/// 冷启动后**第一次**发送，用户气泡先上屏、转着「正在整理下一步」，几秒后**整屏回到空态，
/// 连用户自己打的那句气泡都被回收**；同一台第二次发送一切正常。
///
/// 根因（一句话）：`agentUiProvider` 的创建函数 `ref.watch(remoteConfigProvider)` ——
/// 冷启动 `SessionNotifier.bootstrap()` 那条 unawaited 的 `refresh()` 几秒后落地，
/// `RemoteConfigNotifier` 换了新实例 → Riverpod **把整个 `AgentUiController` 重建一份**，
/// `send()` 刚推上屏的用户气泡连同整片 `AgentUiState` 回到 `const AgentUiState()`。
/// 第二次发送正常，正是因为那时配置早已到位、没人再重建控制器。
///
/// 这个文件钉四件事：
///  1. **首轮回归**：冷启动第一次 `send()` 之后，哪怕这一轮零产出、远程配置随后才落地，
///     控制器必须还是**同一个实例**，用户气泡必须在，state 不许被整片重置；
///  2. **自伤码不亮离线卡**（lead 追加任务）：`transportFailed=true` 且 code 属
///     `kAgentSelfInflictedCodes` → `offline != true`、屏上零句「连不上」、留一颗「重试」；
///  3. **真连不上照旧**：`NETWORK` 那一档离线卡照挂、地址原样念出；
///  4. **名单与传输层同源**：自伤码一律不可自动重发，真抖动照旧可。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart';
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart' as eng;
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_offline_tile.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

/// 远程配置的**探针替身**：把"冷启动几秒后才落地"变成测试里可手动拨动的开关。
/// 真身 `RemoteConfigNotifier` 只有走网络的 `refresh()`，这里保留同一状态形状。
class _RcProbe extends RemoteConfigNotifier {
  _RcProbe(super.ref);

  void push(Map<String, dynamic> data) => state = RemoteConfig(data);
}

/// 最小假会话：`send()` **什么都不吐**（零产出的一轮 —— 首轮事故里屏上就只有用户那句）。
class _SilentSession implements ui.AgentSession {
  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final sent = <String>[];

  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    _ctl.add(ui.TurnStarted(turnId: sent.length));
    // 零产出：不发任何正文/工具/收尾事件 —— 「这一轮没办成任何事」的原样。
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}

  @override
  Future<void> skipQuestion(int qIdx) async {}
}

/// 手动推事件的假会话（TurnFinished 分档用）。
class _ScriptedSession implements ui.AgentSession {
  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final sent = <String>[];

  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
  }

  void emit(ui.AgentEvent e) => _ctl.add(e);

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}

  @override
  Future<void> skipQuestion(int qIdx) async {}
}

const String _ask = '你好啊';
const String _server = 'http://100.81.83.59:7900';

String _allScreenText(WidgetTester tester) {
  final sb = StringBuffer();
  for (final t in tester.widgetList<Text>(find.byType(Text))) {
    sb.write(t.data ?? '');
    sb.write('\n');
  }
  return sb.toString();
}

void main() {
  group('首轮回归：冷启动第一次 send() 之后，零产出 + 远程配置晚到，state 不许整片重置', () {
    test('配置在 send 之后才落地：控制器必须是同一个实例，用户气泡必须还在', () async {
      final session = _SilentSession();
      _RcProbe? probe;
      final container = ProviderContainer(overrides: [
        ui.agentSessionProvider.overrideWith((ref) => session),
        remoteConfigProvider.overrideWith((ref) => probe = _RcProbe(ref)),
      ]);
      addTearDown(container.dispose);

      final c1 = container.read(ui.agentUiProvider.notifier);
      final sent = await c1.send(_ask);
      expect(sent, isTrue, reason: '零产出的一轮也算发出去了，不然这条用例什么都没验');
      expect(session.sent, [_ask], reason: '会话必须真收到这句话');

      // 这一轮零产出：屏上唯一该留下的，就是用户自己那句。
      final bubbles = c1.snapshot.entries
          .where((e) => e.role == ui.AgentEntryRole.user && e.text == _ask)
          .length;
      expect(bubbles, 1,
          reason: 'send() 之后用户气泡必须已上屏 —— 这是"发送生效了"的唯一凭据');

      // 冷启动的远程配置**此刻才落地**（真机上就是 bootstrap 那条 unawaited 的 refresh，
      // 服务器慢的时候它比第一次发送还晚）。
      // 旧写法 `ref.watch(remoteConfigProvider)` 在这里把整条 provider 链重算，
      // 用户气泡连整片聊天流一起回到空态 —— 老板那句「第一次发送整屏回空态」。
      probe!.push({'features': {'createAgentMode': true}});
      await container.pump();

      final c2 = container.read(ui.agentUiProvider.notifier);
      expect(identical(c1, c2), isTrue,
          reason: '远程配置晚到**不许**重建 AgentUiController —— 重建 = 整片 state 归零，'
              '真机上"连用户自己打的那句气泡都没了"就是这么来的');
      expect(c2.snapshot.entries.map((e) => e.text), contains(_ask),
          reason: '这一轮就算一个字没产出，用户气泡也必须还在');
      expect(c2.snapshot.offline, isFalse,
          reason: '配置落地不是断网，不许顺手点亮离线卡');
    });

    testWidgets('页面上重演同一现场：第二份配置落地前后，「你好啊」气泡必须一直在屏上',
        (tester) async {
      final session = _SilentSession();
      _RcProbe? probe;
      await tester.pumpWidget(ProviderScope(
        overrides: [
          ui.agentSessionProvider.overrideWith((ref) => session),
          remoteConfigProvider.overrideWith((ref) => probe = _RcProbe(ref)),
        ],
        child: const MaterialApp(home: AgentCocreatePage(enableVoice: false)),
      ));
      await tester.pumpAndSettle();

      // 智能体页本身是 remoteConfig 门禁的（`cocreateEnabledOf`）：第一份配置没落地前
      // 这一屏根本不给用户看 —— 所以"配置晚到"在页面上能演的是**第二份**落地那一刻
      // （真机触发器同一族：bootstrap 慢响应 / server_url_editor / 更新弹窗 / me_page
      // 「创作模型」，全部走 `RemoteConfigNotifier.refresh()` 换实例）。
      probe!.push({'features': {'createAgentMode': true}});
      await tester.pumpAndSettle();

      final container =
          ProviderScope.containerOf(tester.element(find.byType(AgentCocreatePage)));
      final c1 = container.read(ui.agentUiProvider.notifier);
      await c1.send(_ask);
      await tester.pump();
      expect(find.text(_ask), findsOneWidget,
          reason: '用户气泡上屏（端侧先贴字，不等服务器）—— 老板截图里"发送生效了"那一帧');

      probe!.push({'features': {'createAgentMode': true}, 'rev': 2});
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));

      expect(find.text(_ask), findsOneWidget,
          reason: '配置换新实例之后再看同一屏：气泡被回收 = 老板看到的"回到空态"，零容忍');
      expect(identical(c1, container.read(ui.agentUiProvider.notifier)), isTrue,
          reason: '控制器整份重建就是事故的根 —— 判实例，不判"看起来像没清"');
    });
  });

  group('自伤码那一档：连上了、200 也拿到了，屏上不许念「连不上」', () {
    test('transportFailed + 自伤码 → offline 不点亮、原话留给「重试」、屏上零句「连不上」',
        () async {
      final s = _ScriptedSession();
      final c = ui.AgentUiController(session: s, baseUrl: _server);
      await c.send(_ask);
      s.emit(const ui.TurnFinished(
          ok: false, transportFailed: true, transportCode: 'STREAM_SILENT'));
      await pumpEventQueue();

      expect(c.snapshot.offline, isNot(true),
          reason: '连上了、200 也拿到了 —— 点亮「连不上服务器」那一屏就是谎报，'
              '与今天刚拆掉的"超时被当断网"是同一类错');
      final said = c.snapshot.entries.map((e) => e.text).join('\n');
      expect(said, isNot(contains('连不上')), reason: '这一轮的屏上零句「连不上」');
      expect(said, contains('重试'),
          reason: '锅在我们的那句必须自带出路（点「重试」，我再要一次）');
      expect(said, isNot(contains('把要求再说具体一点')),
          reason: '我们没接住响应，不许写成用户没说清楚');
      expect(c.snapshot.lastFailedText, _ask,
          reason: '原话必须留着 —— 「重试」点下去要重发的就是这一句');
    });

    testWidgets('composer 那颗钮在这一档翻成可点的「重试」，点它 = 原样重发、不贴第二遍气泡',
        (tester) async {
      final s = _ScriptedSession();
      final c = ui.AgentUiController(session: s, baseUrl: _server);
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: AgentCocreatePage(controller: c, enableVoice: false),
        ),
      ));
      await tester.pumpAndSettle();

      await c.send(_ask);
      s.emit(const ui.TurnFinished(
          ok: false, transportFailed: true, transportCode: 'STREAM_SILENT'));
      await tester.pump();

      expect(find.byType(AgentOfflineCardTile), findsNothing, reason: '这一档没有"离线那一屏"');
      expect(_allScreenText(tester), isNot(contains('连不上')));
      expect(find.byIcon(Icons.refresh_rounded), findsOneWidget,
          reason: '失败必须留一颗还能点的钮 —— 这一档它长在 composer 上');

      await tester.tap(find.byIcon(Icons.refresh_rounded));
      await tester.pumpAndSettle();
      expect(s.sent, [_ask, _ask], reason: '「重试」= 把原话**原样**再发一次');
      expect(find.text(_ask), findsOneWidget,
          reason: '重发不许再贴一条一样的用户气泡（echoUser=false 那条纪律）');
    });

    test('真 NETWORK 收口：离线卡照旧点亮，地址原样念出', () async {
      final s = _ScriptedSession();
      final c = ui.AgentUiController(session: s, baseUrl: _server);
      await c.send(_ask);
      s.emit(const ui.TurnFinished(
          ok: false, transportFailed: true, transportCode: 'NETWORK'));
      await pumpEventQueue();

      expect(c.snapshot.offline, isTrue,
          reason: '真没连上那一档**必须**换成离线那一屏 —— 修自伤码不许把它一起修没');
      expect(c.snapshot.offlineServerUrl, _server,
          reason: '现场排障第一个问题永远是"它到底在连哪儿"，地址必须原样带出');
    });

    testWidgets('真 NETWORK：屏上挂出离线卡并念出配置的地址', (tester) async {
      final s = _ScriptedSession();
      final c = ui.AgentUiController(session: s, baseUrl: _server);
      await tester.pumpWidget(ProviderScope(
        child: MaterialApp(
          home: AgentCocreatePage(controller: c, enableVoice: false),
        ),
      ));
      await tester.pumpAndSettle();

      await c.send(_ask);
      s.emit(const ui.TurnFinished(
          ok: false, transportFailed: true, transportCode: 'NETWORK'));
      await tester.pump();

      expect(find.byType(AgentOfflineCardTile), findsOneWidget);
      expect(_allScreenText(tester), contains(_server),
          reason: '地址必须原样念出来，不是"稍后再试"四个字糊弄');
      expect(find.text(_ask), findsOneWidget,
          reason: '连离线那一屏，用户气泡也必须在（它排在卡下面）');
    });

    test('两条空 TurnFinished 不许把「这次没拿到结果」并排贴两遍', () async {
      final s = _ScriptedSession();
      final c = ui.AgentUiController(session: s, baseUrl: _server);
      await c.send(_ask);
      s.emit(const ui.TurnFinished(
          ok: false, transportFailed: true, transportCode: 'NETWORK'));
      // 防腐层降级补发的那条（reply=null、零正文）—— 旧写法在这里贴出第二条同文气泡。
      s.emit(const ui.TurnFinished(ok: false));
      await pumpEventQueue();

      final repeats = c.snapshot.entries
          .where((e) =>
              e.role == ui.AgentEntryRole.assistant && e.text == kAgentNoResultReply)
          .length;
      expect(repeats, 1,
          reason: '同一句实话念两遍正是这轮整改要收掉的"念两遍"那一族');
    });
  });

  group('名单与传输层同源（transport 不许漂出第二份自伤码名单）', () {
    test('kAgentSelfInflictedCodes 里的码一律不可自动重试；NETWORK 照旧可', () {
      expect(kAgentSelfInflictedCodes,
          containsAll(<String>['STREAM_MISSING', 'STREAM_INCOMPLETE', 'STREAM_SILENT']));
      for (final code in kAgentSelfInflictedCodes) {
        expect(
          AgentTransportException(code, 'x').retryable,
          isFalse,
          reason: '$code 是端侧自伤：自动重发 = 让服务器白生成一遍、多记一笔账；'
              '名单漂了，离线卡分档和重试闸门就会互相打架',
        );
      }
      expect(const AgentTransportException('NETWORK', 'x').retryable, isTrue,
          reason: '真连接抖动仍然允许按 maxAttempts 重来');
    });
  });

  group('整链（真引擎 + 真防腐层，只注入 post）：分档必须一路落到 state 上', () {
    test('post 抛 STREAM_SILENT：offline 不亮、用户气泡在、原话留着、post 只被打一次',
        () async {
      var calls = 0;
      final engineEvents = StreamController<eng.AgentEvent>.broadcast(sync: true);
      addTearDown(engineEvents.close);
      final engine = buildAgentEngine(
        transport: buildAgentTransport(post: (path, body) async {
          calls += 1;
          throw const AgentTransportException('STREAM_SILENT', '连上了，一个字都没吐出来');
        }),
        config: const AgentEngineConfig(maxStepsPerTurn: 2),
        onEvent: engineEvents.add,
      );
      final bridge = AgentBridgeSession(engine: engine, events: engineEvents.stream);
      addTearDown(bridge.dispose);
      final c = ui.AgentUiController(session: bridge, baseUrl: _server);

      await c.send(_ask);
      await pumpEventQueue();

      expect(calls, 1,
          reason: '自伤码不许自动重发 —— no-resend 的核心断言跨层再钉一遍：'
              '服务器活着的时候，重发是我们的成本，不是用户的出路');
      expect(c.snapshot.offline, isNot(true),
          reason: '整链跑完也必须停在"不亮离线卡"那一档');
      expect(c.snapshot.entries.map((e) => e.text), contains(_ask),
          reason: '连真引擎收口，用户气泡也必须在');
      final said = c.snapshot.entries.map((e) => e.text).join('\n');
      expect(said, isNot(contains('连不上')),
          reason: '整链也不许把 200 的一轮念成断网');
      expect(c.snapshot.lastFailedText, _ask);
    });

    test('post 抛 NETWORK（真断网）：整链点亮离线卡并把地址带到 state 上', () async {
      final engineEvents = StreamController<eng.AgentEvent>.broadcast(sync: true);
      addTearDown(engineEvents.close);
      final engine = buildAgentEngine(
        transport: buildAgentTransport(
          post: (path, body) async => throw Exception(
              'ClientException with SocketException: Connection refused'),
        ),
        config: const AgentEngineConfig(maxStepsPerTurn: 2),
        onEvent: engineEvents.add,
      );
      final bridge = AgentBridgeSession(engine: engine, events: engineEvents.stream);
      addTearDown(bridge.dispose);
      final c = ui.AgentUiController(session: bridge, baseUrl: _server);

      await c.send(_ask);
      await pumpEventQueue();

      expect(c.snapshot.offline, isTrue,
          reason: '真没连上：离线那一屏必须出现 —— 分档只准收窄自伤码，不准动这一档');
      expect(c.snapshot.offlineServerUrl, _server);
      expect(c.snapshot.entries.map((e) => e.text), contains(_ask));
    });
  });
}
