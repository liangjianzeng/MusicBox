import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/ui/agent_ask_panel.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:musicbox/features/agent/ui/ask_card.dart';
import 'package:musicbox/features/agent/ui/brief_card.dart';

// ─────────────────────────────────────────────────────────────────────────────
// 2026-11-28 老板判词的钉子：「感觉卡片提问占的位置太多，智能体消息没啥位置看了，
// 顶部你还搞那堆消息，消息能否就显示一条最新的就好，塞不下了。」
//
// 这一份钉三件事，不发明第四条：
// ① 步骤/工具卡收成一条：屏上恒为一条步骤卡 + 一行「刚才 N 步 · 看」，点开能展开、能收回；
//    "哪一条算最新"按**真实时序**（谁最后有动静）判，故意做成列表末尾猜不到的形状。
//    那一行入口永远可点、不许禁用 —— 读一眼"刚才都干了什么"不该被网络状态扣住。
// ② 提问卡只留题干 + 选项：同义复读的说明行不许上屏。
// ③ **消息区这条地板 = 四成**，输入框不许被卡片顶出屏幕。
//    这条就是上面那句判词的量化形态，来历得说清楚，别让人再把它改弱一遍：
//    · 最早它是写死的 `flex 6 : 4`（消息区六成）—— 治好了"卡片占位置"，却留下反面：
//      三题一次问齐时四成装不下，第三张卡的选项落在卡区视口之外，主 CTA 永锁
//      「还有 1 题没答」（缺陷 C，取证 `tmp/evidence/mi13-ag7/defectC-*`）；
//    · 2026-11-29 那条交活把配额换成"按内容给 + 两条线"，却把天花板放到 `.72`，
//      等于把老板的六成一路改成两成八 —— 病治了，原话也改弱了；
//    · 现在**两个都保，不二选一**：消息区地板抬回四成（`AgentCocreatePage.kCardCeiling = .60`
//      的补集），装不下的那部分由**卡区自己内部滚** + `_focusFirstUnanswered` 把该答的
//      那一题滚到视口上沿解决，**不许靠抢消息区的地方来装卡片**。
//    卡区自己那条"不许比它装的东西高出一截"（半屏空白是另一头）在
//    `agent_ask_reach_test.dart` 里钉着，第三题够不着那组判词也在那一份里。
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

  /// 下一次 [send] 顺带把那张票结算成**真任务**（(c) 要造"卡片已锁定"那一档：
  /// `confirmBrief` 之后 `askLocked` 只在这一批真开工了才翻 true）。
  bool settleOnNextSend = false;

  @override
  Stream<AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    _ctl.add(TurnStarted(turnId: sent.length));
    _ctl.add(const AssistantTextDelta('懂了，我按这个方向来'));
    if (settleOnNextSend) {
      // 「这一批真开工了」的唯一凭据就是这条（`_workStarted` 只认带 jobId 的 TicketSettled，
      // 而 `confirmBrief` 一进来就把 `_workStarted` 清了）—— 拍板那一下发出去才作数。
      settleOnNextSend = false;
      _ctl.add(const TicketSettled(ticketId: 'tk_1', jobId: 'job_1', count: 3, sec: 180));
    }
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

  void ticket() => _ctl.add(const TicketIssued(AgentTicketInfo(
        id: 'tk_1',
        actionLabel: '出 3 条候选',
        diff: '深夜加班听的安静纯音乐 · 3 条 · 180 秒',
        minutes: 2,
        count: 3,
        sec: 180,
      )));

  /// 直接推一句正文进草稿：它会排在步骤流**上面**，于是下面所有件的槽位往后挪一格
  /// —— 正是"步骤流被当成新建的件"那种触发条件。
  void text(String t) => _ctl.add(AssistantTextDelta(t));

  /// 一整轮**长回复**（真机上助手回话从来不止一行：它一开口就是三五行，
  /// 消息区这条地板到底有没有内容，就得拿这种长度来判，不能拿「懂了」四个字判）。
  void longTurn({
    String reply = '先按你说的这条线走：情绪压到偏低，鼓点别太密，贝斯垫一层铺底；'
        '副歌那里留一点呼吸，人声靠后半步，像隔着房间听见的那种。'
        '候选我先出三条，你挑一条，不满意的当场改，不用从头再来一遍。',
  }) {
    _ctl.add(TurnStarted(turnId: sent.length + 1));
    _ctl.add(AssistantTextDelta(reply));
    _ctl.add(TurnFinished(reply: reply, usedTool: true, mode: 'llm+rule'));
  }
}

/// 用户从输入框真打出去的那句话（最坏内容那条判词要验的就是这颗气泡还在不在屏上）。
const String kUserTyped = '来一首深夜加班听的安静纯音乐';

/// 助手正在说的下一段（草稿那条气泡排在 entries **上面**，正是把用户那句往下顶的东西）。
/// 长度照真机那种一开口就是几行的回话写，短到一行就判不出"顶没顶出去"。
const String kLongDraft = '这一版我把鼓收了一半，贝斯改成走根音铺底，人声往后放了半步；'
    '副歌那里我留了一口气没填满，你想更满我就把和声叠上去，想更空我就把pad再拉远一点。'
    '候选出三条，你先听第一条，不顺耳的当场说，我不用从头再来一遍。';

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

/// 某一题的选项那颗 chip（照语义节点找，不看文案 —— 答完题之后简报卡里也会印出同一个词，
/// 拿 `find.text('平静')` 找就撞成两个，命中的是哪个全看运气）。
Finder _option(String label) => find.byWidgetPredicate((w) {
      if (w is! Semantics) return false;
      final l = w.properties.label;
      if (l == null) return false;
      return l == '选项：$label' || l.startsWith('选项：$label（'); // 「（AI 推荐）」是后缀
    });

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

    // ── (c) 「刚才 N 步 · 看 / 收起」永远可点（2026-11-29 定过的一条，别再丢）──────
    // 这一行是**唯一**看得见整份过程的入口：收起态屏上恒为一条步骤卡，其余全在它里面。
    // 它要是哪天跟着"这一轮不能改了 / 助手还在说话"一起灰掉，用户就在最需要回看过程的那段
    // 时间里彻底看不见自己点了什么 —— 而读一眼清单本来不该被任何东西扣住。
    //
    // 忙（`state.busy`）那一档这里**判不了**，不是偷懒：`AgentThinkingTile(showSpinner: false)`
    // 的 `late final _pulse` 从没被 build 读过，`dispose()` 才第一次构造它 →
    // "Looking up a deactivated widget's ancestor is unsafe"，任何进入 busy 的 widget 测试
    // 都在收尾时当场炸（`agent_step_tile.dart` 里那颗 tile 的既有毛病，不在本次改动范围）。
    // 所以这一条拿卡片这一族**另一条真会禁用**的状态 `askLocked` 做对照面：拍完板之后
    // 卡片可以锁（既有语义），那一行入口不许跟着锁。
    testWidgets('「刚才 N 步 · 看 / 收起」永远可点：最坏内容 + 卡片已锁定也不许禁用',
        (tester) async {
      final s = _FakeSession();
      final c = await _pump(tester, session: s, size: const Size(393, 850));
      s.longTurn(); // 消息区有内容（也在抢同一屏的地方）
      for (final (id, label) in const [
        ('c1', '先把你要的三件事列清楚'),
        ('c2', '再挑几个能听的候选'),
        ('c3', '把内置的做法翻出来看看'),
        ('c4', '把这次要改的地方记下来'),
      ]) {
        s.tool(id, label);
      }
      s.ask(lead: '先定这三件事，之后就不用再问了');
      s.ticket(); // 最坏内容：三题 + 简报卡同时挂着
      await tester.pumpAndSettle();
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      expect(find.byType(AgentBriefCard), findsOneWidget);
      expect(find.textContaining('刚才 4 步'), findsOneWidget);
      expect(find.byType(AgentStepTile), findsOneWidget, reason: '前置：收起态屏上恒为一条');

      // ① 语义节点上它是 enabled 的。
      expect(semNode('刚才 4 步，看', enabled: true), findsOneWidget,
          reason: '「看」不许出现"这会儿别点了"的分支：读一眼过程不该被任何东西扣住');
      // ② 结构上也没有那条分支 —— `onTap` 必须是非空（只查语义节点会放过"enabled=true 但点不动"）。
      expect(tester.widget<InkWell>(find.byKey(AgentStepFlow.toggleKey)).onTap, isNotNull,
          reason: '「看」那颗 InkWell 的 onTap 被写成 null 的话，语义节点还写着可点，屏幕上却是颗死钮');
      // ③ 真点得动：展开 → 收起，两头都要有动静。
      await tester.tap(find.byKey(AgentStepFlow.toggleKey));
      await tester.pumpAndSettle();
      expect(find.byType(AgentStepTile), findsNWidgets(4), reason: '点「看」必须真展开整份清单');
      expect(semNode('刚才 4 步，收起', enabled: true), findsOneWidget,
          reason: '展开之后那颗「收起」同样不许禁用 —— 把人关在里面比不给看更糟');
      await tester.tap(find.byKey(AgentStepFlow.toggleKey));
      await tester.pumpAndSettle();
      expect(find.byType(AgentStepTile), findsOneWidget, reason: '还得收得回去');

      // 拍板：三题答完 ⇒ 主 CTA 能点；拍下去之后卡片这一族进 `askLocked`（灰掉 + 说明），
      // 那一行入口必须照样点得动。
      await tester.tap(_option('平静'));
      await tester.pumpAndSettle();
      await tester.tap(_option('女声'));
      await tester.pumpAndSettle();
      await tester.tap(_option('电子'));
      await tester.pumpAndSettle();
      expect(c.state.confirmGate.enabled, isTrue, reason: '前置：三题齐了，主 CTA 该能拍板');
      s.settleOnNextSend = true; // 拍板那一下这张票结算成真任务 ⇒ confirmBrief 才把这一轮认成"已开工"
      await _tap(tester, semNode('就用这些，开始做（待你确认）'));
      expect(c.state.askLocked, isTrue,
          reason: '前置：这一屏必须真进到"卡片已锁定"那一档，否则下面的对照面是空的');

      expect(semNode('跳过这题：想要什么情绪？', enabled: false), findsOneWidget,
          reason: '对照面：卡片这一族确实灰下去了（既有语义，不是这条判词要改的东西）');
      expect(semNode('刚才 ${c.state.steps.length} 步，看', enabled: true), findsOneWidget,
          reason: '卡片可以锁，那一行入口不许跟着锁 —— 刚拍完板恰恰是最想回看过程的时候');
      await tester.tap(find.byKey(AgentStepFlow.toggleKey));
      await tester.pumpAndSettle();
      expect(find.byType(AgentStepTile), findsNWidgets(c.state.steps.length),
          reason: '锁定态点「看」也必须真展开');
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

    testWidgets('提问卡上屏时：消息区仍有自己的地板，输入框还在屏上', (tester) async {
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

      // 这条地板的来历（别再把它改弱第三遍）：最早它是写死的 `flex 6 : 4`，消息区六成 ——
      // 就是老板那句「卡片提问占的位置太多，智能体消息没啥位置看了」的量化形态。
      // 2026-11-29 治缺陷 C（三题一次问齐时第三张卡够不着 ⇒ 主 CTA 永锁「还有 1 题没答」，
      // 取证 `tmp/evidence/mi13-ag7/defectC-*`：卡区内容 ~590px，四成只给到 294px）时，
      // 配额换成了"按内容给 + 两条线"，可天花板被放到 `.72`，这条地板跟着被改成两成八 ——
      // 病是治了，老板的原话也一并改弱了。现在两个都保：
      //  · 消息区地板 = **四成**（`AgentCocreatePage.kCardCeiling = .60` 的补集）—— 这一条；
      //  · 卡区不许比它装的东西高出一截（半屏空白是另一头）—— `agent_ask_reach_test.dart`；
      //  · 装不下时靠卡区自己内部滚 + `_focusFirstUnanswered` 把该答的那一题带到眼前，
      //    **不许靠抢消息区的地方来装卡片** —— 下面那条与 `agent_ask_reach_test.dart` 判。
      expect(chatRect.height,
          greaterThanOrEqualTo((chatRect.height + cardRect.height) * .40 - 1),
          reason: '消息区这条地板（四成 = 1 − 卡区天花板 .60）必须还在 —— 卡片是问用户的话，不是主角');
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
      // 同一条地板（四成 = 1 − 卡区天花板 .60）；来历见上面那条判词的注释。
      // 矮屏上"装不下"是常态 —— 装不下也不许把消息区压到四成以下。
      expect(chatRect.height,
          greaterThanOrEqualTo((chatRect.height + cardRect.height) * .40 - 1),
          reason: '矮屏上卡片装不下，也不许拿消息区的地方去补 —— 四成这条地板是老板原话的量化形态');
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
      // 滚的是卡自己那一格：消息区的地板不许因此被吃掉（还是那条四成）。
      expect(tester.getRect(find.byKey(const ValueKey('agent-chat-stream'))).height,
          greaterThanOrEqualTo(
              (chatRect.height + cardRect.height) * .40 - 1),
          reason: '滚卡区不许把消息区滚没 —— 地板是布局约束，不是"还没滚之前刚好够"');
    });

    // ── (b) 最坏内容下的消息区地板 + 用户刚打的那句 ────────────────────────────
    // 这条是 2026-11-29 那条交活把地板放到两成八之后**必须补回来**的一条：
    // 「装不下」不是消息区的错。卡区内容 ~590px 而天花板只给到四成，解法在卡区那一格里
    // （自己滚 + 把该答的那一题滚到视口上沿，见 `agent_ask_reach_test.dart` 的 (a) 组），
    // 不在"把消息区再压矮一点"。所以这一条拿**最坏内容**判：三题 + 简报卡 + 一长段正在
    // 说的话 + 四个步骤，谁也不许把谁挤没。
    testWidgets('最坏内容（三题 + 简报卡 + 一长段话 + 四个步骤）：消息区仍是四成，用户刚打的那句还在屏上',
        (tester) async {
      final s = _FakeSession();
      // 小米13 `98fc9410` 的等效逻辑尺寸（392.7×872.7 / dpr 2.8）—— 缺陷 C 就是在它身上拍到的。
      await _pump(tester, session: s, size: const Size(393, 850));

      // 助手先来一整段（真机上它一开口就是几行：地板有没有内容，得拿这种长度判，
      // 不能拿「懂了」四个字判 —— 那才是老板那句「消息没啥位置看了」的现场）。
      s.longTurn();
      await tester.pumpAndSettle();

      // 用户刚打的那句：从输入框走**真发送路径**（那条气泡是 controller 贴上屏的，
      // 假会话直接 add 事件贴不出用户气泡 —— 判"看得见"就必须真发出去）。
      await tester.enterText(find.byType(TextField), kUserTyped);
      await tester.pump();
      expect(semNode('发送'), findsOneWidget);
      await tester.tap(semNode('发送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      for (final (id, label) in const [
        ('c1', '先把你要的三件事列清楚'),
        ('c2', '再挑几个能听的候选'),
        ('c3', '把内置的做法翻出来看看'),
        ('c4', '把这次要改的地方记下来'),
      ]) {
        s.tool(id, label);
      }
      s.ask(lead: '先定这三件事，之后就不用再问了');
      s.ticket(); // 简报卡：出曲前那唯一一次总确认
      s.text(kLongDraft); // 助手又在说下一段 —— 这条草稿气泡排在 entries 上面，正是把用户那句往下顶的东西
      await tester.pumpAndSettle();

      // 前置：这一屏确实是"装不下"那一屏（否则这条判词什么都没判，绿得没有意义）。
      final cardArea = find.byKey(const ValueKey('agent-card-area'));
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      expect(find.byType(AgentBriefCard), findsOneWidget);
      final cardRect = tester.getRect(cardArea);
      expect(_cardContentHeight(tester), greaterThan(cardRect.height),
          reason: '前置：卡区里装的东西必须比卡区本身高（真机最坏那一屏就是这个形状），'
              '否则"装不下时怎么办"这条根本没被判到');

      final chatRect = tester.getRect(find.byKey(const ValueKey('agent-chat-stream')));
      final two = chatRect.height + cardRect.height;
      expect(
        chatRect.height,
        greaterThanOrEqualTo(two * .40 - 1),
        reason: '最坏内容下消息区也不许被压到四成以下 —— 卡片是问用户的话，不是主角'
            '（老板 2026-11-28 原话「卡片提问占的位置太多，智能体消息没啥位置看了」）；'
            '装不下该由卡区自己滚 + 把该答的那一题带到眼前解决，不许抢消息区的地方',
      );

      // 用户刚打的那句必须**还在屏上**：消息区的地板要是能随便压，第一个消失的就是它。
      // ListView 只建视口里的件 —— 连被建出来都没建出来，就是被卡片挤出视口了。
      final typed = find.text(kUserTyped);
      expect(typed, findsOneWidget,
          reason: '用户刚打的那句连被建出来都没被建出来 = 被卡片挤出消息区视口了'
              '（ListView 只建视口里的件）：这就是「消息没啥位置看了」的现场');
      final typedRect = tester.getRect(typed);
      expect(typedRect.top, greaterThanOrEqualTo(chatRect.top - 1),
          reason: '刚打的那句的上沿已经滚出消息区视口外了');
      expect(typedRect.bottom, lessThanOrEqualTo(chatRect.bottom + 1),
          reason: '刚打的那句整颗必须落在消息区视口里 —— 让用户看不见自己刚说什么，等于没收到');

      // 输入区是 Column 里的定高件，排在弹性区之外：卡片再多也顶不到它下面。
      expect(tester.getRect(find.byType(TextField)).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(MaterialApp)).bottom + 1),
          reason: '输入框整颗必须在屏上');
    });
  });
}

/// 卡区里**装了**多少东西（提问卡 + 简报卡各自渲染出来的真实高度 + 两堆之间那条 10）。
///
/// 判"装不下"要拿内容真高，不能拿配额：`maxScrollExtent` 在内容比视口短时是 0，
/// 拿它判就等于"永远装得下"。
double _cardContentHeight(WidgetTester tester) {
  var h = 0.0;
  var n = 0;
  if (find.byType(AgentAskPanel).evaluate().isNotEmpty) {
    h += tester.getSize(find.byType(AgentAskPanel)).height;
    n++;
  }
  if (find.byType(AgentBriefCard).evaluate().isNotEmpty) {
    h += tester.getSize(find.byType(AgentBriefCard)).height;
    n++;
  }
  return h + (n > 1 ? 10 : 0); // 两堆之间那条 SizedBox(height: 10)
}

/// 屏上出现的**状态字**：只取那些与允许名单同名的 Text（状态字全等才认，避免把正文里的字算进来）。
List<String> _statusWordsOnScreen(WidgetTester tester) {
  final on = _onScreenTexts(tester).toSet();
  return [for (final w in kAllowedStatusWords) if (on.contains(w)) w];
}
