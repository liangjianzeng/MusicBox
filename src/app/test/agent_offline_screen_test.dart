/// 真机同形证据（lead 2026-11-28 指定：不给设备，就把"地址是死的"这一屏钉成可执行断言）。
///
/// 老板那张截图的形状是：顶部红横幅说连不上 `http://100.81.83.59:7900`，底下却挂着绿卡「办好了」，
/// 气泡里再冒一句自我介绍。这里用的是**真的** `RemoteAgentTransport` —— 只把它的 `post` 注入成
/// "地址是死的"（不是我手写的假 transport），所以传输层的重试、归一化、异常形状全都真走一遍。
/// 钉三件事：
///  1. 死地址这一轮**一张工具卡都不许出** —— 哪怕注册表里就摆着那个必然成功的本机 `load_skill`；
///  2. 这屏必须**原样念出那个死地址**，并给一颗能点的「重试」；
///  3. 这屏零句「办好了 / 有结果了」、零个钱字，也不许出现自我介绍冒充答复。
///
/// 视图模型那一半（`state.offline` / `lastFailedText` / `retryLast()` / 正文判据）
/// 已随 P1 落地接上 —— 就是本文件末尾那两组（原来整段躺着的注释块已清掉，不留死代码）。
/// 注意最后一组钉的是**反方向**：非空正文一律上屏，端侧不许拿"像不像客套话"当判据砍服务器的回话。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_registry.dart';
import 'package:musicbox/features/agent/engine/agent_runner.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/skill_provider.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_offline_tile.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

const String _deadUrl = 'http://100.81.83.59:7900';
const String _userAsk = '来一首雨夜的歌，安静一点';

/// 真机（小米13，2026-11-28 22:36 那一轮）模型**逐字打完**的那 141 字。
/// 现场证据：`tmp/evidence/mi13/A11_final.png` / `A12_recheck.png` = 收尾被吞的那一屏。
///
/// 那一轮端上留痕：`ok deltas=40 chars=141 reasoning_tokens=0 attempt=0`、
/// `turn stop=AgentStopReason.completed projected_ok=true text_chars=141`；宿主机
/// `buildCocreateSession(api)` 跑真服务器整条路（TurnStarted → AssistantActivity →
/// 39× AssistantTextDelta → AssistantTextFinal → TurnFinished）零错误。
/// 可屏幕上那 141 字被换成了 [kAgentNoResultReply] —— 就是下面那条用例要钉死的东西。
///
/// 这句话刻意保留"你好！我是…创作助手…"那个开头：它**确实**命中
/// [agentLooksLikeSelfIntro]（用例里当场钉住），这正是旧判据把它判死的原因。
const String _deviceReply141 = '你好！我是 MusicBox 的创作助手，可以帮你把脑子里那句模糊的想法，'
    '做成一首完整的歌。你可以先跟我说一句此刻的心情，或者一句你想唱出来的话，哪怕只有几个字也行。'
    '我会先把它整理成一张任务单：主题、曲风、快慢、要不要人声，一样一样跟你确认，'
    '你点一下头我这边才真正动手去做那一首歌。';

/// 钱字镜像表（`scripts/verify_agent_ui.mjs` 那份）。
const List<String> _priceWords = [
  '钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣',
];

/// 成功态那类含糊话：本轮没真办成事时一个字都不许出现。
const List<String> _successFuzz = ['办好了', '有结果了', '办完了', '已完成', '搞定了'];

class _DeadPost {
  _DeadPost(this.url);

  final String url;
  int calls = 0;
  final List<String> paths = [];
  final List<Map<String, dynamic>> bodies = [];

  Future<Map<String, dynamic>> call(
      String path, Map<String, dynamic> body) async {
    calls += 1;
    paths.add(path);
    bodies.add(body);
    // 真机上"地址是死的"到这一层就是这个样子：宿主层抛底层错误（连接被拒 / 主机不可达）。
    throw Exception('ClientException with SocketException: Connection refused ($url)');
  }
}

/// 把离线卡装进最小可渲染环境（只依赖 CreationPalette，不需要真 provider）。
Future<void> _pumpCard(
  WidgetTester tester, {
  required AgentOfflineCard card,
  VoidCallback? onRetry,
  VoidCallback? onEditAddress,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: AgentOfflineCardTile(
          card: card,
          onRetry: onRetry,
          onEditAddress: onEditAddress,
        ),
      ),
    ),
  ));
}

String _screenText(WidgetTester tester) {
  final sb = StringBuffer();
  for (final t in tester.widgetList<Text>(find.byType(Text))) {
    sb.write(t.data ?? '');
    sb.write('\n');
  }
  return sb.toString();
}

void main() {
  group('死地址那一轮：真传输跑完，一张卡都不许出', () {
    test('注入死 post 的真 RemoteAgentTransport：真打了 /v1/agent/llm，且零张工具卡', () async {
      final dead = _DeadPost(_deadUrl);
      // 注册表里**真的**摆着 load_skill（内置正文、一个字节不出网 → 联网时它必然成功）。
      // 它在这儿就是诱饵：断网这一轮只要冒出任何一张卡，就说明我们在演。
      final registry = AgentToolRegistry(tools: [
        buildLoadSkillTool(
          skills: SkillProvider(builtin: kBuiltinSkills, remoteReachable: false),
          ledger: SkillLoadLedger(),
        ),
      ]);
      expect(registry.all.map((t) => t.name), contains('load_skill'),
          reason: '诱饵没摆上，这条用例就是空的');

      final events = <AgentEvent>[];
      final runner = AgentRunner(
        transport: RemoteAgentTransport(post: dead.call),
        registry: registry,
        onEvent: events.add,
      );

      final r = await runner.run(userText: _userAsk);

      // 真试过（不是我们根本没发）：端点与用户那句话都得在场。
      expect(dead.calls, greaterThan(0), reason: '一次都没发出去 = 这条用例什么也没验');
      expect(dead.paths.toSet(), {'/v1/agent/llm'},
          reason: '端点是契约 v5.5.3 那一条，打错地方等于绕过了所有闸门');
      expect(dead.bodies.first.toString(), contains(_userAsk),
          reason: '用户那句话必须真的进了请求体，不许偷偷丢掉');

      // 但一张卡都不许出。
      expect(events.whereType<AgentToolStarted>(), isEmpty,
          reason: '连模型都没问到话，任何一张"开始办"的卡都是演出来的');
      expect(events.whereType<AgentToolFinished>().where((e) => e.ok), isEmpty);
      expect(r.ok, isFalse);
      expect(r.stopReason, AgentStopReason.transport);
      expect(r.steps, lessThanOrEqualTo(1));
      expect(r.text, isNot(contains('把要求再说具体一点')),
          reason: '我们没问出东西来，不许写成用户没说清楚');
      for (final w in _priceWords) {
        expect(r.text, isNot(contains(w)), reason: '收口文案里出现钱字：$w');
      }
    });

    test('传输层的重试不许把"死地址"重试成"成功"', () async {
      final dead = _DeadPost(_deadUrl);
      final transport = RemoteAgentTransport(post: dead.call, maxAttempts: 2);
      expect(transport.supportsStreaming, isFalse,
          reason: '这个宿主没接流式出口 —— 那就整段一次给完，绝不许半个字都不给');

      Object? err;
      try {
        await transport.complete(AgentLlmRequest(turnIndex: 0, messages: [
          AgentChatMessage.user(_userAsk),
        ]));      } catch (e) {
        err = e;
      }
      expect(dead.calls, 2, reason: '瞬时失败按 maxAttempts 重来一次；一次就放弃或无限重试都不对');
      expect(err, isA<AgentTransportException>(),
          reason: '死地址必须以 AgentTransportException 收口，不许返回一个空 reply 冒充答复');
      final te = err as AgentTransportException;
      expect(te.retryable, isTrue);
      expect(te.message, isNotEmpty, reason: '总得给用户一句能读的话');
    });
  });

  group('离线那一屏：该念的地址、该给的钮、不许出现的含糊话', () {
    testWidgets('把死地址原样念出来，并给一颗能点的「重试」和一颗「改地址」', (tester) async {
      var retried = 0;
      var edited = 0;
      final card = agentOfflineCard(serverUrl: _deadUrl, staleCards: 2);
      await _pumpCard(tester,
          card: card,
          onRetry: () => retried++,
          onEditAddress: () => edited++);

      expect(find.textContaining(_deadUrl), findsWidgets,
          reason: '地址必须原样念出 —— 老板截图里那串 IP:端口就是我们念出来的，念错了用户改哪儿');
      expect(find.text(card.headline), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('改地址'), findsOneWidget);

      await tester.tap(find.text('重试'));
      await tester.pump();
      await tester.tap(find.text('改地址'));
      await tester.pump();
      expect(retried, 1, reason: '「重试」点了不干活 = 又一次演');
      expect(edited, 1);

      // 能干什么 / 这会儿办不成：两条列表都得真在屏上，一条不许漏。
      for (final l in card.canLines) {
        expect(find.text(l), findsOneWidget, reason: '"还能"这条没上屏：$l');
      }
      for (final l in card.cannotLines) {
        expect(find.text(l), findsOneWidget, reason: '"办不成"这条没上屏：$l');
      }

      // 无障碍：读屏软件也得知道这颗钮是干什么的。
      final semanticsLabels = tester
          .widgetList<Semantics>(find.byType(Semantics))
          .map((w) => w.properties.label ?? '')
          .toList();
      expect(semanticsLabels.any((l) => l.contains('重试')), isTrue,
          reason: '只有视觉上的钮，读屏用户点不到出路');
    });

    testWidgets('这一屏零句成功含糊话、零个钱字，也不许出现自我介绍', (tester) async {
      await _pumpCard(tester,
          card: agentOfflineCard(serverUrl: _deadUrl, staleCards: 0),
          onRetry: () {},
          onEditAddress: () {});
      final screen = _screenText(tester);

      for (final fuzz in _successFuzz) {
        expect(screen, isNot(contains(fuzz)),
            reason: '连不上服务器的这一屏上出现了「$fuzz」—— 那就是老板拍桌子的东西');
      }
      for (final w in _priceWords) {
        expect(screen, isNot(contains(w)), reason: '离线卡上出现钱字：$w');
      }
      expect(screen, isNot(contains('你好！我是')),
          reason: '客套话不许出现在这屏上 —— 它不是答复');
      expect(screen, contains('重试'), reason: '这颗钮不在屏上，用户就只能杀进程');
    });

    testWidgets('上一轮遗留的绿卡必须被说破；没有遗留时不许凭空提', (tester) async {
      await _pumpCard(tester,
          card: agentOfflineCard(serverUrl: _deadUrl, staleCards: 3), onRetry: () {});
      expect(_screenText(tester), contains('3'),
          reason: '有几张遗留卡就说几张，含混过去等于继续骗');

      await _pumpCard(tester,
          card: agentOfflineCard(serverUrl: _deadUrl, staleCards: 0), onRetry: () {});
      expect(_screenText(tester), isNot(contains('上一次')),
          reason: '一张遗留卡都没有却提"上一次办成的"，是凭空给自己脸上贴金');
    });

    testWidgets('地址没设时不许念出空串、也不许编一个地址', (tester) async {
      final card = agentOfflineCard(serverUrl: '');
      await _pumpCard(tester, card: card, onRetry: () {});
      final screen = _screenText(tester);
      expect(screen, isNot(contains('http://')), reason: '没设地址却念出个 http:// —— 那是编的');
      expect(card.hasRetry, isTrue, reason: '地址没设更要给一颗钮，别让人去清数据');
      expect(screen, isNotEmpty);
    });
  });

  group('诚实文案本身不许被规则误伤', () {
    test('我们那句"没拿到结果"不许被当成自我介绍（否则会被"不许当答复"的规则误杀）', () {
      expect(agentLooksLikeSelfIntro(kAgentNoResultReply), isFalse,
          reason: '这句是给用户看的收口话；若哪天被改写成客套话，P1 里"客套话不上气泡"就会把它一起吞掉');
      expect(agentMayShowSuccess(AgentStepTruth.failed), isFalse);
      expect(agentMayShowSuccess(AgentStepTruth.localOnly), isFalse);
      expect(agentMayShowSuccess(AgentStepTruth.offline), isFalse);
      expect(agentMayShowSuccess(AgentStepTruth.serverDone), isTrue);
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  // 视图模型侧（P1 落地后接上）：离线那一屏的**行为**，不只是那张卡的长相。
  // ───────────────────────────────────────────────────────────────────────────

  group('离线那一屏的形状（视图模型侧，P1）', () {
    testWidgets('输入没被吞、离线卡上屏、客套话不许当答复、重试能把原话再发一次',
        (tester) async {
      final dead = _DeadPost(_deadUrl);
      final session = _ScriptedSession(post: dead, online: false);
      final ctrl = ui.AgentUiController(
        session: session,
        isOnline: () => session.online,
        baseUrl: _deadUrl,
      );
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: [ui.agentSessionProvider.overrideWithValue(session)],
        child: MaterialApp(
          home: AgentCocreatePage(controller: ctrl, enableVoice: false),
        ),
      ));
      await tester.pumpAndSettle();

      await ctrl.send(_userAsk);
      await tester.pump();
      await tester.pumpAndSettle();

      // ① 没进引擎：断网那一轮连一次都不该打（打一次 = 一张凭空点绿的卡 + 一次白等）。
      expect(dead.calls, 0, reason: '离线还往引擎里冲');
      expect(session.sent, isEmpty);
      // ② 没吞字、没转圈。
      expect(ctrl.snapshot.lastFailedText, _userAsk, reason: '字被吞了 = 用户白打一遍');
      expect(ctrl.snapshot.sending, isFalse, reason: '没在干活就别转圈');
      // ③ 离线这一位 + 地址 + 卡。
      expect(ctrl.snapshot.offline, isTrue);
      expect(ctrl.snapshot.offlineServerUrl, _deadUrl);
      expect(find.textContaining(_deadUrl), findsWidgets);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('改地址'), findsOneWidget);
      // ④ 零张成功态步骤 + 零句含糊话 + 零个钱字 + 不许有自我介绍。
      expect(ctrl.snapshot.steps.any((s) => agentMayShowSuccess(s.truth)), isFalse,
          reason: '零张成功态步骤');
      final screen = _screenText(tester);
      for (final fuzz in _successFuzz) {
        expect(screen, isNot(contains(fuzz)), reason: '离线这一屏出现了「$fuzz」');
      }
      for (final w in _priceWords) {
        expect(screen, isNot(contains(w)), reason: '离线这一屏出现钱字：$w');
      }
      expect(screen, isNot(contains('你好！我是')),
          reason: '离线这一轮根本没进引擎（dead.calls==0）：屏幕上不该冒出任何助手正文，'
              '更不许冒出一句自我介绍冒充答复');
      expect(screen, contains('这句我没发出去'),
          reason: '必须明说这句没出去，不许让用户以为发出去了');

      // ⑤ 「重试」这颗钮离线时也必须点得动（不是灰的、不是 disabled）。
      final retryNodes = tester
          .widgetList<Semantics>(find.byType(Semantics))
          .where((w) => w.properties.label == kAgentRetryLabel)
          .toList();
      expect(retryNodes, isNotEmpty, reason: '屏幕上找不到那颗「重试」');
      expect(retryNodes.every((w) => w.properties.enabled == true), isTrue,
          reason: '离线时把唯一的出路画成灰的 = 逼用户杀进程');

      // ⑥ 现在假装服务器活了：点「重试」= 把**同一句原话**再发一次。
      dead.calls = 0;
      session.online = true;
      await ctrl.retryLast();
      await tester.pumpAndSettle();
      expect(dead.calls, greaterThan(0), reason: '「重试」得把原话真发出去');
      expect(dead.paths.toSet(), {'/v1/agent/llm'});
      expect(dead.bodies.first.toString(), contains(_userAsk),
          reason: '重试 = 原样重发同一句，不是重开一页、也不是换个说法');
      expect(session.sent, <String>[_userAsk]);
      expect(ctrl.snapshot.offline, isFalse, reason: '真发出去了就不许再挂着离线那一屏');
    });

    testWidgets('手上没有可重发的原话时，那颗「重试」也必须说得出实话（不许变成死钮）',
        (tester) async {
      final dead = _DeadPost(_deadUrl);
      final session = _ScriptedSession(post: dead, online: false);
      final ctrl = ui.AgentUiController(
        session: session,
        isOnline: () => session.online,
        baseUrl: _deadUrl,
      );
      addTearDown(ctrl.dispose);
      await tester.pumpWidget(ProviderScope(
        overrides: [ui.agentSessionProvider.overrideWithValue(session)],
        child: MaterialApp(
          home: AgentCocreatePage(controller: ctrl, enableVoice: false),
        ),
      ));
      await tester.pumpAndSettle();

      // 一进来就断网、还没打过任何一句话：这时点「重试」没原话可发 —— 它也得回一句实话，
      // 而不是悄悄什么都不发生（"点了没反应"的钮和一颗灰掉的钮一样是死路）。
      await ctrl.retryLast();
      await tester.pumpAndSettle();
      expect(dead.calls, 0, reason: '连不上就不许假装发出去了');
      expect(session.sent, isEmpty);
      expect(_screenText(tester), contains('连不上服务器'),
          reason: '点它至少要告诉用户现在是什么状态');
      expect(_screenText(tester), contains(_deadUrl),
          reason: '连的是哪儿都得念出来，不然用户去哪儿改');
    });

    test('TurnStarted 不许把上一轮还 running 的卡提成成功态（那四行已删）', () async {
      final session = _ScriptedSession();
      final ctrl = ui.AgentUiController(session: session, baseUrl: _deadUrl);
      addTearDown(ctrl.dispose);

      session.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.ToolCallRequested(ui.AgentToolCall(
                id: 'c1', name: 'library.search', label: '在曲库里找「雨夜」')),
          ];
      await ctrl.send(_userAsk);
      final running = ctrl.snapshot.steps.single;
      expect(running.state, ui.AgentStepState.running);
      expect(agentMayShowSuccess(running.truth), isFalse,
          reason: '还在跑的步骤只能说"正在办"，不许提前宣布办成');

      // 上一轮那张卡一直没回填，第二轮开始了。
      session.onSend = (t) => const <ui.AgentEvent>[ui.TurnStarted(turnId: 2)];
      await ctrl.send('换个说法再来一版');

      final s = ctrl.snapshot.steps.single;
      expect(s.state, ui.AgentStepState.skipped,
          reason: '旧写法在这里把它提成 done（状态字「办好了」）—— 老板那排假绿卡的根');
      expect(s.truth, AgentStepTruth.failed);
      expect(s.detail, '没等到结果');
      expect(agentMayShowSuccess(s.truth), isFalse,
          reason: '没等到结果就是没等到结果，不许我们替它宣布办成');
    });

    test('load_skill 读 APK 内置手册：ok=true 也绝不亮成功态，且必须点名是哪一份',
        () async {
      final session = _ScriptedSession();
      final ctrl = ui.AgentUiController(session: session, baseUrl: _deadUrl);
      addTearDown(ctrl.dispose);

      session.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.ToolCallRequested(
                ui.AgentToolCall(id: 'k1', name: 'load_skill', label: '我翻出这套做法')),
            ui.ToolResultReceived(
              toolCallId: 'k1',
              ok: true,
              toolName: 'load_skill',
              summary: '我翻出这套做法，有结果了',
              label: '我翻出这套做法',
            ),
            ui.StepManualLoaded(toolCallId: 'k1', skillName: 'genre-recipe'),
          ];
      await ctrl.send(_userAsk);

      final s = ctrl.snapshot.steps.single;
      expect(s.truth, AgentStepTruth.localOnly,
          reason: '一个字节都没出网的本机读取，凭什么和"服务器帮我办了事"长一个样');
      expect(agentMayShowSuccess(s.truth), isFalse);
      expect(agentStepTruthLabel(s.truth), contains('本机自带'));
      // 三句同义复读里那句「，有结果了」被收掉：副标题不许复读标题。
      expect(s.detail, isNot(contains('有结果了')));
      // 卡必须说清是哪一份手册、干什么用（内置就那三份，这里点名曲风配方）。
      expect(s.label, contains('曲风配方'));
      expect(s.detail, contains('BPM'));
      expect(agentMayShowSuccess(s.truth), isFalse,
          reason: '点了名也不许变绿 —— 它还是没问过服务器');
    });

    test('空收口必须说话；非空正文一律上屏（判据里不许再有"像不像客套话"）', () async {
      String? bubble(List<ui.AgentChatEntry> entries) {
        final a = entries
            .where((e) => e.role == ui.AgentEntryRole.assistant)
            .map((e) => e.text)
            .toList();
        return a.isEmpty ? null : a.last;
      }

      // ① 空收口：屏幕上什么都不出现 = 老板那句「跟卡死了一样」。
      final empty = _ScriptedSession();
      final c1 = ui.AgentUiController(session: empty, baseUrl: _deadUrl);
      addTearDown(c1.dispose);
      empty.onSend = (t) => const <ui.AgentEvent>[ui.TurnStarted(turnId: 1), ui.TurnFinished(ok: false)];
      await c1.send(_userAsk);
      expect(bubble(c1.snapshot.entries), kAgentNoResultReply,
          reason: '空收口必须 push 那句"我们没拿到结果"，而且锅不许甩给用户');
      expect(bubble(c1.snapshot.entries), isNot(contains('把要求再说具体一点')));

      // ② 一句以自我介绍开头的真回话，这一轮**没有**工具卡、也没有票：照样得上屏。
      //    纯聊天那一轮模型一个工具都不调，`steps` 恒空 → "有 serverDone"这一条**永远**不成立；
      //    而这段正文本身就是服务器回的（`done` 已收到）。拿"没有工具卡"当"没有服务器背书"，
      //    实际效果是审查掉模型的开场白 —— 2026-11-28 22:36 真机那 141 字就是这么没的。
      final intro = _ScriptedSession();
      final c2 = ui.AgentUiController(session: intro, baseUrl: _deadUrl);
      addTearDown(c2.dispose);
      intro.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.TurnFinished(
              ok: true,
              reply: '你好！我是 MusicBox 的创作助手，可以陪你把脑子里那句模糊的想法做成一首完整的歌。',
            ),
          ];
      await c2.send(_userAsk);
      final said = bubble(c2.snapshot.entries);
      expect(said, '你好！我是 MusicBox 的创作助手，可以陪你把脑子里那句模糊的想法做成一首完整的歌。',
          reason: '服务器回的一句话凭"它像自我介绍"就被砍掉 = 我们在审查服务器的回话');
      expect(said, isNot(kAgentNoResultReply));
      expect(c2.snapshot.steps, isEmpty, reason: '这一轮确实一张工具卡都没有 —— 而这不再是判死的理由');
      expect(c2.snapshot.ticket, isNull);

      // ③ 同一句话、这一轮服务器真回过话（有 serverDone 的步骤）：那更是正经答复，不许误杀。
      final real = _ScriptedSession();
      final c3 = ui.AgentUiController(session: real, baseUrl: _deadUrl);
      addTearDown(c3.dispose);
      real.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.ToolCallRequested(
                ui.AgentToolCall(id: 'w1', name: 'knowledge.web_search', label: '去外面查「雨夜」的说法')),
            ui.ToolResultReceived(
                toolCallId: 'w1', ok: true, toolName: 'knowledge.web_search',
                summary: '拿到 3 条可用说法'),
            ui.TurnFinished(
              ok: true,
              reply: '你好！我是 MusicBox 的创作助手，可以陪你把脑子里那句模糊的想法做成一首完整的歌。',
            ),
          ];
      await real.send(_userAsk);
      expect(c3.snapshot.steps.any((s) => s.truth == AgentStepTruth.serverDone), isTrue);
      expect(bubble(c3.snapshot.entries), contains('你好！我是'),
          reason: '这一轮真办了事，同一句话就是正经回答');
    });
  });

  // ───────────────────────────────────────────────────────────────────────────
  // 真机 2026-11-28 22:36（小米13）那一轮的回归网：`done` 已收到、141 字正文是服务器回的，
  // 端侧不许拿"像不像客套话"当判据把它换成"这次没拿到结果"。
  // 判据方向：**这一步没有工具卡 ≠ 没有服务器背书 —— 这 141 字正文本身就是服务器回的。**
  // 真空收口（trim 后零字）才是唯一允许出 [kAgentNoResultReply] 的一支。
  // ───────────────────────────────────────────────────────────────────────────
  group('服务器真回话不许被"客套话判据"吃掉（真机 141 字回归）', () {
    List<String> assistantBubbles(ui.AgentUiController c) => c.snapshot.entries
        .where((e) => e.role == ui.AgentEntryRole.assistant)
        .map((e) => e.text)
        .toList();

    test('stopReason=completed + 141 字正文：历史里就是那 141 字，「没拿到结果」一次都不出现',
        () async {
      // 先钉住这条用例真的打在旧判据的七寸上：这句话本身命中那个客套话判据（且 ≤160 字）。
      expect(_deviceReply141.length, 141, reason: '字数变了就不是真机那一句，钉不住现场');
      expect(agentLooksLikeSelfIntro(_deviceReply141), isTrue,
          reason: '这句话不再命中客套话判据 = 这条回归用例什么都没钉（判据本身留在 engine 里，'
              '有 agent_offline_honesty_test 钉着，但它不再决定正文能不能上屏）');
      // 上屏前还要过 `agentHuman` 那道改写闸；这句话必须原样穿过去，"逐字"才不是一句空话。
      expect(ui.agentHuman(_deviceReply141), _deviceReply141,
          reason: '被改写掉一个字就不叫"历史里就是那 141 字"');

      final session = _ScriptedSession();
      final ctrl = ui.AgentUiController(session: session, baseUrl: _deadUrl);
      addTearDown(ctrl.dispose);
      // 纯聊天那一轮的真形状：一个工具都不调 → steps 恒空、ticket 恒 null。
      // 引擎那条 `AgentTurnFinished(stopReason: completed)` 由防腐层投成 ok:true + 终稿正文。
      session.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.TurnFinished(ok: true, reply: _deviceReply141, mode: 'llm+rule'),
          ];
      await ctrl.send('你好啊');

      // ① 历史里就是那 141 字，逐字，且只有这一条助手气泡。
      expect(assistantBubbles(ctrl), <String>[_deviceReply141],
          reason: 'done 已收到、正文 141 字全打完了：这一条就是服务器的回话，一个字都不许换');
      expect(assistantBubbles(ctrl).single.length, 141);
      // ② 「没拿到结果」这句话一次都不许出现（历史里、屏幕上都不许）。
      expect(ctrl.snapshot.entries.where((e) => e.text == kAgentNoResultReply), isEmpty,
          reason: '把真回话换成"我们没问出东西来" = 老板那句「跟卡死了一样」的原文');
      // ③ 这一轮没有工具卡、没有票 —— 这两件都不再是判死的理由（旧判据正是拿它们当"无背书"）。
      expect(ctrl.snapshot.steps, isEmpty);
      expect(ctrl.snapshot.ticket, isNull);
      // ④ 成功收口不许被顺手写成失败态（转圈停、草稿收掉、离线位不亮 —— 既有红线原样保留）。
      expect(ctrl.snapshot.sending, isFalse);
      expect(ctrl.snapshot.offline, isNot(isTrue));
      expect(ctrl.snapshot.lastFailedText, isNull,
          reason: '这一轮发出去了也答完了，不许留一颗"重试"冒充失败收口');
    });

    test('反向钉子：正文为空（trim 后零字）时必须出现那句「没拿到结果」', () async {
      // 空白 = 真空收口：这一支必须留着说话，否则又是"跟卡死了一样"。
      final ws = _ScriptedSession();
      final c1 = ui.AgentUiController(session: ws, baseUrl: _deadUrl);
      addTearDown(c1.dispose);
      ws.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.TurnFinished(ok: true, reply: '   \n　 '),
          ];
      await c1.send('你好啊');
      expect(assistantBubbles(c1), <String>[kAgentNoResultReply],
          reason: 'trim 后零字就是没拿到结果，必须说话，而且锅在我们这边');
      expect(assistantBubbles(c1).single, contains('重试'));

      // 同一形状的第二种给法：压根没给终稿、也没有流式草稿。
      final nul = _ScriptedSession();
      final c2 = ui.AgentUiController(session: nul, baseUrl: _deadUrl);
      addTearDown(c2.dispose);
      nul.onSend = (t) => const <ui.AgentEvent>[
            ui.TurnStarted(turnId: 1),
            ui.TurnFinished(ok: true, reply: null),
          ];
      await nul.send('你好啊');
      expect(assistantBubbles(c2), <String>[kAgentNoResultReply]);
    });
  });
}

// ─────────────────────────────── 测试替身 ───────────────────────────────

/// 可控会话：`send` 把话记下来、可选地**真打一次那个死地址**，再吐测试排好的事件。
///
/// 为什么不给它写"成功"分支：这一组用例要钉的就是**没连上**那一屏，会话这边一给成功，
/// 断言就自己骗自己了。
class _ScriptedSession implements ui.AgentSession {
  _ScriptedSession({this.post, this.online = true});

  /// 非空 = `send` 真去打那个死地址（异常照原样抛给控制器，不自己兜成"成功"）。
  final _DeadPost? post;

  /// 连通判据的开关（视图模型从外面注入的那颗）。
  bool online;

  /// send 时要吐的事件（由用例自己排，顺序 = 用户看到的顺序）。
  List<ui.AgentEvent> Function(String text)? onSend;

  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final sent = <String>[];

  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    final p = post;
    if (p != null) {
      // 死地址到这一层就是这个形状：底层连接错误，原样抛给控制器。
      await p.call('/v1/agent/llm', <String, dynamic>{'text': text});
    }
    for (final e in onSend?.call(text) ?? const <ui.AgentEvent>[]) {
      _ctl.add(e);
    }
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}

  @override
  Future<void> skipQuestion(int qIdx) async {}
}

