import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:musicbox/features/agent/ui/ask_card.dart';

// ─────────────────────────────────────────────────────────────────────────────
// 2026-11-28 老板判词的钉子：「感觉卡片提问占的位置太多，智能体消息没啥位置看了，
// 顶部你还搞那堆消息，消息能否就显示一条最新的就好，塞不下了。」
//
// 这一份只钉两件事，不发明第三条：
// ① 步骤/工具卡收成一条：屏上恒为一条步骤卡 + 一行「刚才 N 步 · 看」，点开能展开、能收回；
//    "哪一条算最新"按**真实时序**（谁最后有动静）判，故意做成列表末尾猜不到的形状。
// ② 提问卡只留题干 + 选项：同义复读的说明行不许上屏；同时消息区仍占至少六成、
//    输入框不许被卡片顶出屏幕。
// 状态字一律沿用引擎的真值文案，本文件不写任何状态判据（判据在 agentMayShowSuccess()）。
// ─────────────────────────────────────────────────────────────────────────────

/// 今天被砍掉的**假成功**那一族（离线整改）。屏上一个都不许再出现。
const List<String> kFakeSuccessWords = [
  '办好了',
  '有结果了',
  '办完了',
  '已完成',
  '搞定了',
];

/// 允许出现在屏幕上的状态字 —— 全部取自引擎 `agentStepTruthLabel()` 的真值，
/// 这里只列"允许名单"用来判"有没有冒出新的含糊话"，不据此判任何一步算不算办成。
const List<String> kAllowedStatusWords = [
  '服务器已回话',
  '正在办',
  '本机自带，没问过服务器',
  '没办成',
  '没连上，没办',
  '等你点头',
];

class _FakeSession implements AgentSession {
  // sync: true —— 与真防腐层同一投递口径，事件顺序才和真机一致。
  final _ctl = StreamController<AgentEvent>.broadcast(sync: true);
  final sent = <String>[];
  final answered = <int, int?>{};
  final skipped = <int>[];

  @override
  Stream<AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    _ctl.add(TurnStarted(turnId: sent.length));
    _ctl.add(const AssistantTextDelta('懂了，我按这个方向来'));
    _ctl.add(const TurnFinished(
        reply: '懂了，我按这个方向来', usedTool: true, mode: 'llm+rule'));
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async =>
      answered[qIdx] = optionIdx;

  @override
  Future<void> skipQuestion(int qIdx) async => skipped.add(qIdx);

  /// 一步开工（`library.search` 是有服务器背书的一档，`load_skill` 那一档留给"本机自带"）。
  void tool(String id, String label, {String name = 'library.search'}) {
    _ctl.add(ToolCallRequested(AgentToolCall(
        id: id, name: name, arguments: const <String, dynamic>{}, label: label)));
  }

  void result(
    String id, {
    bool ok = true,
    String? summary,
    String? toolName,
    bool serverBacked = true,
  }) {
    _ctl.add(ToolResultReceived(
      toolCallId: id,
      ok: ok,
      summary: summary,
      toolName: toolName,
      serverBacked: serverBacked,
    ));
  }

  void ask({String? lead, List<Map<String, dynamic>>? questions}) {
    _ctl.add(NeedsUserAnswer(
      (questions ?? _questions3).toList(),
      lead: lead,
    ));
  }

  /// 直接推一句正文进草稿：它会排在步骤流**上面**，于是下面所有件的槽位往后挪一格
  /// —— 正是"步骤流被当成新建的件"那种触发条件。
  void text(String t) => _ctl.add(AssistantTextDelta(t));
}

const List<Map<String, dynamic>> _questions3 = [
  {
    'q_idx': 0,
    'q': '想要什么情绪？',
    'recommended_idx': 1,
    'options': [
      {'idx': 0, 'label': '平静', 'set': {'mood_add': ['平静']}},
      {'idx': 1, 'label': '热血', 'set': {'mood_add': ['热血'], 'bpm': 128}},
      {'idx': 2, 'label': '微醺', 'set': {'mood_add': ['微醺']}},
    ],
  },
  {
    'q_idx': 1,
    'q': '谁来唱？',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '女声', 'set': {'tags_add': ['female vocal']}},
      {'idx': 1, 'label': '男声', 'set': {'tags_add': ['male vocal']}},
    ],
  },
  {
    'q_idx': 2,
    'q': '曲风偏哪边？',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '电子', 'set': {'genre_add': ['电子']}},
      {'idx': 1, 'label': '民谣', 'set': {'genre_add': ['民谣']}},
    ],
  },
];

Future<AgentUiController> _pump(
  WidgetTester tester, {
  _FakeSession? session,
  Size size = const Size(412, 915),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final s = session ?? _FakeSession();
  final controller = AgentUiController(session: s);
  addTearDown(controller.dispose);

  await tester.pumpWidget(ProviderScope(
    overrides: [agentSessionProvider.overrideWithValue(s)],
    child: MaterialApp(
      theme: ThemeData(useMaterial3: true, brightness: Brightness.dark),
      home: AgentCocreatePage(controller: controller, enableVoice: false),
    ),
  ));
  await tester.pumpAndSettle();
  return controller;
}

Finder semNode(String label, {bool? enabled, bool button = true}) {
  return find.byWidgetPredicate((w) {
    if (w is! Semantics) return false;
    final p = w.properties;
    if (p.label != label) return false;
    if (button && p.button != true) return false;
    if (enabled != null && p.enabled != enabled) return false;
    return true;
  });
}

/// 不加任何静音参数：语义节点没挂、点不到，测试直接红（§11.6）。
Future<void> _tap(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

List<String> _onScreenTexts(WidgetTester tester) => tester
    .widgetList<Text>(find.byType(Text))
    .map((t) => t.data ?? t.textSpan?.toPlainText() ?? '')
    .toList(growable: false);

/// 折叠入口那行（「刚才 N 步 · 看」）在不在屏上。
Finder get _foldRow => find.byKey(AgentStepFlow.toggleKey);

void main() {
  group('步骤/工具卡收成一条（判词：顶部那堆在抢消息的地方）', () {
    testWidgets('多条步骤时屏上只有一条步骤卡 + 一行折叠入口', (tester) async {
      final s = _FakeSession();
      final c = await _pump(tester, session: s);
      s.tool('c1', '先把你要的三件事列清楚');
      s.tool('c2', '再挑几个能听的候选');
      s.tool('c3', '把内置的做法翻出来看看', name: 'load_skill');
      s.tool('c4', '把这次要改的地方记下来');
      await tester.pumpAndSettle();

      // 视图模型里确实有四条 —— 收的是**屏上**的展示，不是把事件吞了（不许静默早退）。
      expect(c.state.steps.length, 4, reason: '事件一条没丢：只是不一条条摆出来');

      expect(find.byType(AgentStepTile), findsOneWidget,
          reason: 'N 步就该只有一条卡：一条条往下堆正是老板判词点名的毛病');
      expect(_foldRow, findsOneWidget, reason: '少了那行入口 = 旧步骤再也看不见了，比堆着更糟');
      expect(find.textContaining('刚才 4 步'), findsOneWidget);
      expect(find.text('看'), findsOneWidget, reason: '入口就一个字：看');
    });

    testWidgets('点「看」展开完整清单，再点收回 —— 折叠必须能展开回来',
        (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      const steps = [
        ('c1', '先把你要的三件事列清楚'),
        ('c2', '再挑几个能听的候选'),
        ('c3', '把内置的做法翻出来看看'),
        ('c4', '把这次要改的地方记下来'),
      ];
      for (final (id, label) in steps) {
        s.tool(id, label);
      }
      await tester.pumpAndSettle();
      expect(find.byType(AgentStepTile), findsOneWidget);

      await _tap(tester, semNode('刚才 4 步，看'));
      expect(find.byType(AgentStepTile), findsNWidgets(4),
          reason: '点「看」必须真的能看见整份清单，否则折叠就是隐藏');
      for (final (id, label) in steps) {
        expect(find.textContaining(label), findsOneWidget, reason: '展开后少一条：$id/$label');
      }
      // 展开态里那颗钮还在、还写着「收起」，而且 enabled=true。
      expect(_foldRow, findsOneWidget);
      expect(semNode('刚才 4 步，收起'), findsOneWidget);

      await _tap(tester, semNode('刚才 4 步，收起'));
      expect(find.byType(AgentStepTile), findsOneWidget,
          reason: '展开后必须收得回去');
    });

    testWidgets('上面多出一条气泡不许把展开的清单打回收起（件按 key 认，不按槽位）',
        (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      for (final (id, label) in const [
        ('c1', '先把你要的三件事列清楚'),
        ('c2', '再挑几个能听的候选'),
        ('c3', '把内置的做法翻出来看看'),
        ('c4', '把这次要改的地方记下来'),
      ]) {
        s.tool(id, label);
      }
      await tester.pumpAndSettle();
      await _tap(tester, semNode('刚才 4 步，看'));
      expect(find.byType(AgentStepTile), findsNWidgets(4));

      // 聊天流**上面**多出一句助手正文 → 步骤流在 ListView 里的槽位往后挪一格。
      s.text('先按这个方向走，我再补你两句');
      await tester.pumpAndSettle();

      expect(find.byType(AgentChatBubble), findsWidgets);
      expect(find.textContaining('先按这个方向走'), findsOneWidget);
      expect(find.byType(AgentStepTile), findsNWidgets(4),
          reason: '步骤流没挂永久 key 的话，槽位一挪整个件被重建，用户点开的清单会自己收回去');
      expect(_foldRow, findsOneWidget);
      await _tap(tester, semNode('刚才 4 步，收起'));
      expect(find.byType(AgentStepTile), findsOneWidget, reason: '还得收得回去');
    });

    testWidgets('只有一条步骤时不摆「刚才 1 步」那行糊用户', (tester) async {      final s = _FakeSession();
      await _pump(tester, session: s);
      s.tool('c1', '先把你要的三件事列清楚');
      await tester.pumpAndSettle();
      expect(find.byType(AgentStepTile), findsOneWidget);
      expect(_foldRow, findsNothing);
    });

    testWidgets('「最新一条」按真实时序判，不是拿列表末尾猜', (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      s.tool('slow', '先把你要的三件事列清楚');
      s.tool('fast', '再挑几个能听的候选');
      await tester.pumpAndSettle();

      // 后起的先回话，先起的**最后**才有动静 —— 列表末尾是 fast，最后有动静的却是 slow。
      s.result('fast', ok: true, summary: '候选挑好了');
      await tester.pumpAndSettle();
      s.result('slow', ok: true, summary: '清单列清楚了');
      await tester.pumpAndSettle();

      expect(find.textContaining('先把你要的三件事列清楚'), findsOneWidget,
          reason: '谁最后有动静就露谁；拿 steps.last 猜的话这条会红');
      expect(find.textContaining('再挑几个能听的候选'), findsNothing);

      // 反过来再验一次：这回 fast 最后有动静，露面的就该换成 fast。
      s.result('fast', ok: false, summary: '候选没挑出来');
      await tester.pumpAndSettle();
      expect(find.textContaining('再挑几个能听的候选'), findsOneWidget);
      expect(find.textContaining('先把你要的三件事列清楚'), findsNothing);
    });

    testWidgets('状态字仍是引擎那几句真话，屏上零个「办好了」类字样',
        (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      s.tool('a', '先把你要的三件事列清楚');
      s.tool('b', '把内置的做法翻出来看看', name: 'load_skill');
      s.tool('c', '把这次要改的地方记下来');
      s.tool('d', '再去库里捞两条能参考的');
      await tester.pumpAndSettle();

      s.result('a', ok: true, summary: '清单列清楚了');
      s.result('b', ok: true, summary: '翻出一段本机自带的做法', toolName: 'load_skill');
      s.result('c', ok: false, summary: '这一步没走通');
      await tester.pumpAndSettle();

      // 收起态：屏上那一条的状态字必须是允许名单里的真话（不新造词、不宣布办成）。
      var words = _statusWordsOnScreen(tester);
      expect(words, isNotEmpty);
      for (final w in words) {
        expect(kAllowedStatusWords, contains(w), reason: '屏幕上冒出了没在名单里的状态字：$w');
      }

      await _tap(tester, semNode('刚才 4 步，看'));
      words = _statusWordsOnScreen(tester);
      expect(words, contains('服务器已回话'), reason: '有服务器背书的那条该念这句');
      expect(words, contains('本机自带，没问过服务器'),
          reason: '读 APK 内置手册那条不许跟着亮绿灯');
      expect(words, contains('没办成'));
      expect(words, contains('正在办'));

      for (final bad in kFakeSuccessWords) {
        expect(find.textContaining(bad), findsNothing,
            reason: '「$bad」是 2026-11-28 整类作废的假成功话');
      }
    });
  });

  group('提问卡只留题干 + 选项，消息区仍占主角位', () {
    testWidgets('引导语只念一遍：卡里不再复读同一句话', (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      s.ask(lead: '先定这三件事，之后就不用再问了');
      await tester.pumpAndSettle();

      // 改之前这句上屏两处（区头一行 + 第一张卡的 leading 又念一遍）。
      expect(find.text('先定这三件事，之后就不用再问了'), findsOneWidget,
          reason: '同义复读的说明行就是判词里"卡片占位置"的那几行');
      // 题干与选项一个字不少。
      expect(find.text('想要什么情绪？'), findsOneWidget);
      expect(find.text('谁来唱？'), findsOneWidget);
      expect(find.text('曲风偏哪边？'), findsOneWidget);
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      // 区头压成一行：左边引导语、右边还欠几题。
      expect(find.text('还差 3 题'), findsOneWidget);
    });

    testWidgets('note 与题干同义就不上屏；不重复的那条留着（不拿压缩当挡箭牌删信息）',
        (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      s.ask(questions: [
        {
          'q_idx': 0,
          'q': '想要什么情绪？',
          'note': '想要什么情绪？', // 服务端复述句：同一个意思念两遍
          'recommended_idx': 1,
          'options': [
            {'idx': 0, 'label': '平静'},
            {'idx': 1, 'label': '热血'},
          ],
        },
        {
          'q_idx': 1,
          'q': '谁来唱？',
          'note': '这个决定会改掉副歌的唱法', // 真信息：得留着
          'options': [
            {'idx': 0, 'label': '女声'},
            {'idx': 1, 'label': '纯音乐'},
          ],
        },
      ]);
      await tester.pumpAndSettle();

      expect(find.text('想要什么情绪？'), findsOneWidget,
          reason: '题干一份就够，note 那份是同义复读');
      expect(find.text('这个决定会改掉副歌的唱法'), findsOneWidget,
          reason: '不重复的补充行不许被"压缩"顺手删掉');
    });

    testWidgets('选项照样可点，点完把用户选中的原话回显（既有验收，不许砍）',
        (tester) async {
      final s = _FakeSession();
      final c = await _pump(tester, session: s);
      s.ask(lead: '先定这三件事，之后就不用再问了');
      await tester.pumpAndSettle();

      await _tap(tester, find.text('热血'));
      expect(c.state.answers[0], 1);
      expect(s.answered[0], 1);
      expect(find.text('你选了「热血」'), findsOneWidget,
          reason: '命中后必须回显用户选中的原话');

      await _tap(tester, semNode('跳过这题：谁来唱？'));
      expect(s.skipped, contains(1));
      expect(find.textContaining('已跳过，先用推荐的「女声」'), findsOneWidget);
    });

    testWidgets('提问卡上屏时：消息区仍占至少六成，输入框还在屏上', (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s);
      await s.send('来一首深夜加班听的歌');
      s.ask(lead: '先定这三件事，之后就不用再问了');
      await tester.pumpAndSettle();

      final chatRect = tester.getRect(find.byKey(const ValueKey('agent-chat-stream')));
      final cardRect =
          tester.getRect(find.byKey(const ValueKey('agent-card-area')));
      final composerRect = tester.getRect(find.byType(TextField));
      final viewport = tester.getRect(find.byType(MaterialApp));

      // 助手说的话必须看得见（判词里"消息没啥位置看了"就是这一条）。
      expect(find.byType(AgentChatBubble), findsWidgets);
      expect(find.textContaining('懂了，我按这个方向来'), findsWidgets);

      expect(chatRect.height,
          greaterThanOrEqualTo((chatRect.height + cardRect.height) * .6 - 1),
          reason: '消息区 : 卡片区 至少 6:4 —— 弹性配额判的，不是写死像素');
      expect(chatRect.height, greaterThan(cardRect.height));
      expect(chatRect.top, greaterThanOrEqualTo(viewport.top));
      expect(chatRect.bottom, lessThanOrEqualTo(cardRect.top + 1),
          reason: '两块不许叠在一起，卡片不许盖到消息上');
      expect(cardRect.bottom, lessThanOrEqualTo(composerRect.top + 1),
          reason: '卡片不许把聊天区顶到看不见输入框');
      expect(composerRect.bottom, lessThanOrEqualTo(viewport.bottom),
          reason: '输入框整颗必须在屏上');
    });

    testWidgets('卡片内容再多也只在自己那一格里滚，不越界、不压消息', (tester) async {
      final s = _FakeSession();
      await _pump(tester, session: s, size: const Size(412, 620));
      await s.send('来一首深夜加班听的歌');
      s.ask(lead: '先定这三件事');
      await tester.pumpAndSettle();

      final chatRect = tester.getRect(find.byKey(const ValueKey('agent-chat-stream')));
      final cardRect =
          tester.getRect(find.byKey(const ValueKey('agent-card-area')));
      final composerRect = tester.getRect(find.byType(TextField));
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      expect(chatRect.height,
          greaterThanOrEqualTo((chatRect.height + cardRect.height) * .6 - 1));
      expect(cardRect.bottom, lessThanOrEqualTo(composerRect.top + 1));
      // 三题在矮屏上必然超过配额 —— 超出的部分归卡片区自己滚，不许撑破布局。
      final cardArea = find.byKey(const ValueKey('agent-card-area'));
      final scrollable =
          find.descendant(of: cardArea, matching: find.byType(Scrollable));
      expect(scrollable, findsOneWidget, reason: '卡片区得能自己滚，而不是把版面顶高');
      final st = tester.state<ScrollableState>(scrollable);
      expect(st.position.maxScrollExtent, greaterThan(0),
          reason: '配额装不下三题时，多出来的那点必须落在卡片区内部');
      await tester.drag(cardArea, const Offset(0, -120));
      await tester.pumpAndSettle();
      expect(st.position.pixels, greaterThan(0), reason: '拖一下就要真滚起来');
      // 滚的是卡自己那一格：消息区的地板不许因此被吃掉。
      expect(tester.getRect(find.byKey(const ValueKey('agent-chat-stream'))).height,
          greaterThanOrEqualTo(
              (chatRect.height + cardRect.height) * .6 - 1));
    });
  });
}

/// 屏上出现的**状态字**：只取那些与允许名单同名的 Text（状态字全等才认，避免把正文里的字算进来）。
List<String> _statusWordsOnScreen(WidgetTester tester) {
  final on = _onScreenTexts(tester).toSet();
  return [for (final w in kAllowedStatusWords) if (on.contains(w)) w];
}
