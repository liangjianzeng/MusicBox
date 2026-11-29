// H 项（真机复现判词）：三题 × **四个选项** + 简报卡，答完前两题，**全程零手动滚**
// ⇒ 第三题「曲风偏哪边？」的题面、四个选项、「跳过这题」必须全部落进**卡区视口**。
//
// 为什么现有那份 `agent_ask_reach_test.dart` 绿了、真机却够不着：那份的三题是
// **3 / 2 / 2 个选项**（一张提问卡 ~150px 逻辑高），而小米13 `98fc9410` / `.ag8`
// 真机那一屏（帧 `tmp/evidence/mi13-final/12-r1-q1.png`…`14-r1-q2-answered.png`）
// 每题都是**四个选项、换行成两排**，一张卡量到 ~225px 逻辑高（620px 物理 / dpr 2.75），
// 三题 + 简报卡（带票面）合计远超卡区能给的高 —— 那份判词的"装不下"是个**温和版**。
// 这一份把内容换成真机原样（题干/选项照屏幕抄），屏也换成真机等效尺寸
// 392.7×872.7（1080×2400 / dpr 2.75），并带上真机上一直在长的常驻状态条（6 步）。
//
// 判据（lead 2026-11-30 拍的）：`position.pixels > 0` 必须落在**卡区那个 Scrollable** 上
// —— 外层（步骤流那条 SingleChildScrollView / 聊天 ListView）滚了不算。
//
// 不许为了绿做的事：不许 `tester.drag` 卡区、不许 `ensureVisible`、不许 `warnIfMissed:false`、
// 不许把消息区那条地板压掉、不许改题干。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/ui/agent_ask_panel.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:musicbox/features/agent/ui/ask_card.dart';
import 'package:musicbox/features/agent/ui/brief_card.dart';

/// 真机等效逻辑尺寸：`wm size` = 1080×2400，dpr 2.75 → 392.7×872.7。
const Size _mi13 = Size(392.7, 872.7);

class _FakeSession implements AgentSession {
  final _ctl = StreamController<AgentEvent>.broadcast(sync: true);
  final sent = <String>[];
  final answered = <int, int?>{};
  final skipped = <int>[];

  /// 真机上「答一题」是要打服务端一跳的（`/v1/agent/answer`），不是同步改 state。
  /// 这一跳的延迟会牵动卡区在滚动之后再来一次重建 —— 与真机同口径，才可能撞上同一个洞。
  Duration answerLatency = const Duration(milliseconds: 30);

  @override
  Stream<AgentEvent> get events => _ctl.stream;

  @override
  Future<void> send(String text) async {
    sent.add(text);
    _ctl.add(TurnStarted(turnId: sent.length));
    _ctl.add(const AssistantTextDelta('就按这三条来：安静专注 / 纯音乐（无人声）/ 曲风不限。'));
    _ctl.add(const TurnFinished(
        reply: '就按这三条来：安静专注 / 纯音乐（无人声）/ 曲风不限。',
        usedTool: true,
        mode: 'llm+rule'));
  }

  @override
  Future<void> answer(int qIdx, int? optionIdx) async {
    await Future<void>.delayed(answerLatency);
    answered[qIdx] = optionIdx;
  }

  @override
  Future<void> skipQuestion(int qIdx) async {
    await Future<void>.delayed(answerLatency);
    skipped.add(qIdx);
  }

  void ask({String? lead, List<Map<String, dynamic>>? questions}) =>
      _ctl.add(NeedsUserAnswer((questions ?? _questionsDevice).toList(), lead: lead));

  void tool(String id, String label, {String name = 'library.search'}) => _ctl.add(
      ToolCallRequested(AgentToolCall(
          id: id, name: name, arguments: const <String, dynamic>{}, label: label)));

  /// 真机上答完题模型还在往下说（又冒出「我把这张任务单整理好了」那一步）——
  /// 常驻状态条跟着长高，两个区能分的总高就变了。这是真机与温和版最大的差别之一。
  void toolAfterAnswers() =>
      tool('c4', '我把这张任务单整理好了', name: 'music.propose_card_patch');

  void ticket() => _ctl.add(const TicketIssued(AgentTicketInfo(
        id: 'mktick_9c0f79915187c94d6be1',
        actionLabel: '出 3 条候选',
        diff: '深夜加班听的安静纯音乐 · 3 条 · 180 秒',
        minutes: 0,
        count: 3,
        sec: 180,
      )));

  Future<void> dispose() async => _ctl.close();
}

/// 小米13 真机那一组的三题（题干与选项照屏抄：帧 12/13（Q1）、14（Q2）、15/16（Q3））。
/// 每题四个选项 —— 换行成两排，这是"一张卡 225px"的来源，也是这份判词的全部重量所在。
const List<Map<String, dynamic>> _questionsDevice = [
  {
    'q_idx': 0,
    'q': '想要什么情绪基调？',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '安静专注', 'set': {'mood_add': ['安静专注']}},
      {'idx': 1, 'label': '治愈放松', 'set': {'mood_add': ['治愈放松']}},
      {'idx': 2, 'label': '微暗氛围感', 'set': {'mood_add': ['微暗氛围感']}},
      {'idx': 3, 'label': '轻快不吵', 'set': {'mood_add': ['轻快不吵']}},
    ],
  },
  {
    'q_idx': 1,
    'q': '谁来唱？',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '纯音乐', 'set': {'vocal': 'instrumental'}},
      {'idx': 1, 'label': '女声', 'set': {'tags_add': ['female vocal']}},
      {'idx': 2, 'label': '男声', 'set': {'tags_add': ['male vocal']}},
      {'idx': 3, 'label': '都可以', 'set': {}},
    ],
  },
  {
    'q_idx': 2,
    'q': '曲风偏哪边？',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': 'Lo-fi', 'set': {'genre_add': ['Lo-fi']}},
      {'idx': 1, 'label': '氛围电子', 'set': {'genre_add': ['氛围电子']}},
      {'idx': 2, 'label': '轻爵士', 'set': {'genre_add': ['轻爵士']}},
      {'idx': 3, 'label': '钢琴独奏', 'set': {'genre_add': ['钢琴独奏']}},
    ],
  },
];

Future<AgentUiController> _pump(
  WidgetTester tester,
  _FakeSession s, {
  Size size = _mi13,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final controller = AgentUiController(session: s);
  addTearDown(controller.dispose);
  addTearDown(s.dispose);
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

Finder get _cardArea => find.byKey(const ValueKey('agent-card-area'));

/// **卡区自己**那个 Scrollable（不是外层：步骤流住在两个区外面，它自己也是一条
/// SingleChildScrollView；聊天 ListView 是卡区的兄弟）。拿错那条，`pixels` 就是假绿。
ScrollableState _cardScroll(WidgetTester tester) {
  final inCard =
      find.descendant(of: _cardArea, matching: find.byType(Scrollable));
  expect(inCard, findsWidgets, reason: '卡区里没有 Scrollable：缺陷 C 的"内部自滚"这条根本不存在了');
  final candidates = <ScrollableState>[];
  for (final e in inCard.evaluate()) {
    final st = tester.state<ScrollableState>(find.byWidget(e.widget as Widget));
    if (st.position.hasContentDimensions) candidates.add(st);
  }
  expect(candidates, isNotEmpty, reason: '卡区里的 Scrollable 一个都没有内容尺寸 —— 判不到"滚没滚"');
  return candidates.first;
}

bool _insideCardViewport(WidgetTester tester, Finder finder) {
  expect(finder, findsOneWidget, reason: '要量的件在树里必须唯一存在');
  final r = tester.getRect(finder);
  final v = tester.getRect(_cardArea);
  return r.top >= v.top - 1 && r.bottom <= v.bottom + 1 && r.height > 0;
}

/// 卡区里**装了**多少东西（提问卡 + 简报卡渲染出来的真实高度 + 两堆之间那条 10）。
double _contentHeight(WidgetTester tester) {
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
  return h + (n > 1 ? 10 : 0);
}

Finder _option(String label) => find.byWidgetPredicate((w) {
      if (w is! Semantics) return false;
      final l = w.properties.label;
      if (l == null) return false;
      return l == '选项：$label' || l.startsWith('选项：$label（');
    });

Finder semNode(String label, {bool button = true, bool? enabled}) =>
    find.byWidgetPredicate((w) {
      if (w is! Semantics) return false;
      final p = w.properties;
      if (p.label != label) return false;
      if (button && p.button != true) return false;
      if (enabled != null && p.enabled != enabled) return false;
      return true;
    });

/// 直接点那个件本身：不 drag、不 ensureVisible、不 warnIfMissed —— 点不到就要红。
Future<void> _tapRaw(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
      'H：真机形状（三题×四选项 + 简报卡 + 6 步常驻条），答完前两题、零手动滚 ⇒ '
      '第三题「曲风偏哪边？」的题面/四个选项/「跳过这题」全部进卡区视口', (tester) async {
    final s = _FakeSession();
    final c = await _pump(tester, s);

    // ── 真机顺序：说一句灵感 → 模型先跑几步（常驻条起来）→ 一次问齐三题 → 简报卡出来 ──
    await s.send('来一首深夜加班听的歌');
    s.tool('c1', '翻出《开场三问》这份做法');
    s.tool('c2', '翻出《曲风配方》这份做法');
    await tester.pumpAndSettle();
    s.ask(lead: '先定这三件事，之后就不用再问了');
    s.tool('c3', '我把要问你的事列成了选项');
    s.ticket(); // 简报卡（带票面）——真机上主 CTA 与那句锁就挂在这张卡里
    await tester.pumpAndSettle();

    // ── 前置一：这一屏就是真机那一屏的形状（不是温和版） ─────────────────────
    expect(find.byType(AgentAskCard), findsNWidgets(3));
    expect(find.byType(AgentBriefCard), findsOneWidget);
    for (final q in _questionsDevice) {
      expect(find.text(q['q'] as String), findsOneWidget,
          reason: '题干「${q['q']}」不在树上：真机原话丢了');
    }
    expect(find.text('安静专注'), findsOneWidget);
    expect(find.text('Lo-fi'), findsOneWidget);
    expect(find.text('钢琴独奏'), findsOneWidget);

    final cardRect = tester.getRect(_cardArea);
    final contentH = _contentHeight(tester);
    // 这一屏是不是真机那一屏的形状（393×851：视口 389.9..797.7 高 407.8、内容 933.0、
    // pixels 27.5、max 541.2，三张提问卡 185/137/185、简报卡 374），全由下面这两条 expect
    // 的 reason 带出来 —— 红的时候直接读它，不需要平时往测试输出里灌 print。
    String hPreShape() => '卡区视口 ${cardRect.top.toStringAsFixed(1)}..${cardRect.bottom.toStringAsFixed(1)}'
        '(高 ${cardRect.height.toStringAsFixed(1)}) 内容高 ${contentH.toStringAsFixed(1)} '
        'pixels ${_cardScroll(tester).position.pixels.toStringAsFixed(1)} '
        'max ${_cardScroll(tester).position.maxScrollExtent.toStringAsFixed(1)} '
        '三张提问卡高 ${find.byType(AgentAskCard).evaluate().map((e) => tester.getSize(find.byWidget(e.widget)).height.toStringAsFixed(0)).join('/')} '
        '简报卡高 ${find.byType(AgentBriefCard).evaluate().isEmpty ? '—' : tester.getSize(find.byType(AgentBriefCard)).height.toStringAsFixed(0)}';
    // 真机上卡区视口 ~985px 物理 = ~358 逻辑；内容 ~2300px 物理 = ~836 逻辑。
    expect(contentH, greaterThan(cardRect.height),
        reason: '前置：卡区装的东西必须比卡区能给的高（真机那一屏 836 vs 358），'
            '否则这条判词判的是一个装得下的局面，绿得没有意义。当下形状：${hPreShape()}');
    // 开局那一滚是版面把**该答的第一题**摆到 `alignment: .02` 造成的（`_focusFirstUnanswered`），
    // 量级只有几 px（真机/测试里都是 27.5 这种数）。它不许把第三题带进视口，也不许是大段位移
    // —— 大段位移说明开局就有人替用户滚过屏幕，判词失去起点。
    final scroll = _cardScroll(tester);
    expect(scroll.position.pixels, lessThan(60.0),
        reason: '前置：动手之前卡区应当基本在顶上（真机帧 12 里 Q1 标题就贴着卡区上沿）。'
            '现在 pixels=${scroll.position.pixels} —— 开局就被滚走这么多，判词没有起点了');
    expect(_insideCardViewport(tester, find.text('想要什么情绪基调？')), isTrue,
        reason: '前置：第一题必须在眼前，否则连"答前两题"都做不到');
    // 前置（真机帧 12/13/14 的形状）：动手之前第三题**答不了** —— 它的四个选项与
    // 「跳过这题」都在裁切线以下（题面露出一点点不算数：露出来的那几行既点不到也给不出答案）。
    // 这一条不许省：它们看不见，「还有 1 题没答」才解不开；看得见，这条判词就只是在演一场戏。
    for (final t in ['Lo-fi', '氛围电子', '轻爵士', '钢琴独奏']) {
      expect(_insideCardViewport(tester, _option(t)), isFalse,
          reason: '前置不成立：还没动手第三题的选项「$t」就已经在视口里了 —— 这一屏根本是够得着的，'
              '判词判不到"装不下时该谁负责滚"');
    }
    expect(_insideCardViewport(tester, semNode('跳过这题：曲风偏哪边？')), isFalse,
        reason: '前置：那句锁的唯一出路（跳过钮）在动手之前也必须看不见');

    final p0 = scroll.position.pixels; // ← 必须在动手**之前**取值：ScrollPosition 是活对象，晚读一步就废了

    // ── 全程零手动滚：只点前两题的选项（真机上是 (260,1232) 与 (225,1730) 两下） ──
    await _tapRaw(tester, _option('安静专注'));
    expect(c.state.answers[0], 0);
    expect(s.answered[0], 0, reason: '答案要照原样回到会话层，不许点了个空');
    await _tapRaw(tester, _option('纯音乐'));
    expect(c.state.answers[1], 0);
    expect(s.answered[1], 0);

    // 真机上答完题模型还在说（常驻条长高 → 两个区能分的总高变了）。带上它。
    s.toolAfterAnswers();
    await tester.pumpAndSettle();

    // 真机状态：CTA 上挂着那句锁（帧 16/17 读到「还有 1 题没答，可以点「跳过这题」」）。
    expect(c.state.unansweredCount, 1);
    expect(c.state.confirmGate.enabled, isFalse);
    expect(c.state.confirmGate.reason, '还有 1 题没答，可以点「跳过这题」',
        reason: '这句锁的原话一个字不许改（真机上它就是卡住主 CTA 的那句）');

    // ── 判据（lead 拍的）：该谁滚，谁就得滚 —— 而且必须是**卡区自己**那条 Scrollable ──
    expect(_cardScroll(tester).position.pixels, greaterThan(p0 + 100),
        reason: '卡区没自己往前滚（pixels 从 ${p0.toStringAsFixed(1)} 起没动够）就把第三题摆进视口 = '
            '这一屏其实装得下，这条判词就没判到"装不下时该谁负责滚"；'
            '而真机 00:19 那一屏（帧 14-r1-q2-answered.png）就是 pixels 没动、'
            '第三题整张在裁切线以下 —— 我手动在卡区 swipe 两次才够到（帧 15/16）。');
    expect(_insideCardViewport(tester, find.text('曲风偏哪边？')), isTrue,
        reason: '该答的第三题题面不在卡区视口里：版面没把该答的那一题带到眼前');
    for (final t in ['Lo-fi', '氛围电子', '轻爵士', '钢琴独奏']) {
      expect(_insideCardViewport(tester, _option(t)), isTrue,
          reason: '第三题的选项「$t」落在裁切线以下 = 真机那个「还有 1 题没答」永远解不开的成因');
    }
    expect(_insideCardViewport(tester, semNode('跳过这题：曲风偏哪边？')), isTrue,
        reason: '跳过钮是那句锁给我们的唯一出路，裁在视口外就等于没给出路');

    // 排掉 lead 列的第③种可能：**滚的是不是外层那条**。步骤流住在两个区外面、自己也是一条
    // SingleChildScrollView，聊天流是卡区的兄弟 —— 这两条谁动了都不算，都算"滚错了人"。
    double px(Finder f) => f.evaluate().isEmpty
        ? 0.0
        : tester.state<ScrollableState>(find.byWidget(f.evaluate().single.widget as Widget)).position.pixels;
    final stepScroll = find.ancestor(
        of: find.byKey(const ValueKey('agent-step-flow')), matching: find.byType(Scrollable));
    final chatScroll = find.descendant(
        of: find.byKey(const ValueKey('agent-chat-stream')), matching: find.byType(Scrollable));
    expect(px(stepScroll), 0.0,
        reason: '步骤流那条 SingleChildScrollView 动了 ${px(stepScroll)}px：滚错了人 —— '
            '常驻状态条被滚走正是缺陷 C 当年那一屏的毛病之一');
    expect(px(chatScroll), 0.0,
        reason: '聊天流被替用户滚了 ${px(chatScroll)}px：判词要求"零手动滚"，版面也不许去动它 —— '
            '要滚只许卡区自己滚');

    // ── 真点第三题（不滚、不 ensureVisible）→ 锁当场解开、主 CTA 当场可点 ──────
    await _tapRaw(tester, _option('钢琴独奏'));
    expect(c.state.answers[2], 3, reason: '点「钢琴独奏」没落到第三题上：那个位置根本没被点到');
    expect(s.answered[2], 3, reason: '答案必须回到会话层');
    expect(find.text('你选了「钢琴独奏」'), findsOneWidget,
        reason: '点完要当场看见自己的选择（回显是既有验收，不许为省地方砍掉）');
    expect(find.text('还有 1 题没答，可以点「跳过这题」'), findsNothing,
        reason: 'H 的第二半：三题都齐了那句锁必须当场消失（帧 17 上真机做到了）');
    expect(c.state.confirmGate.enabled, isTrue,
        reason: 'H 的第二半：「就用这些，开始做」当场变可点');
    expect(semNode('就用这些，开始做（待你确认）', enabled: true), findsOneWidget,
        reason: '主 CTA 必须从 disabled 翻成 enabled=true（语义节点上说的可点才算数）');
  });

  // ── 第三条：真机的**时序**（不是形状）—— 答完第二题的那 220ms 滚动动画还在跑，
  //    模型那边又推来一步（常驻条长高）+ 简报在改字。真机上"第三题纹丝不动"最像被这一撞撞掉的：
  //    `Scrollable.ensureVisible(duration: 220ms)` 是个动画，不是瞬移。
  testWidgets('真机时序：滚动动画途中模型继续推步骤 ⇒ 该答的第三题仍然必须落进卡区视口',
      (tester) async {
    final s = _FakeSession();
    s.answerLatency = const Duration(milliseconds: 220); // 真机那一跳量级：两百多毫秒
    final c = await _pump(tester, s);
    await s.send('来一首深夜加班听的歌');
    s.tool('c1', '翻出《开场三问》这份做法');
    s.tool('c2', '翻出《曲风配方》这份做法');
    await tester.pumpAndSettle();
    s.ask(lead: '先定这三件事，之后就不用再问了');
    s.tool('c3', '我把要问你的事列成了选项');
    s.ticket();
    await tester.pumpAndSettle();

    final p0 = _cardScroll(tester).position.pixels;
    for (final t in ['Lo-fi', '氛围电子', '轻爵士', '钢琴独奏']) {
      expect(_insideCardViewport(tester, _option(t)), isFalse, reason: '前置：「$t」动手前必须看不见');
    }

    await tester.tap(_option('安静专注'));
    await tester.pumpAndSettle();
    // 第二下：点完**只走一帧**（真机上这里根本不等 settle），让那次 220ms 的滚动动画还没跑完，
    // 就撞上模型推来的新一步与简报改字 —— 这就是真机那一屏的时间线。
    await tester.tap(_option('纯音乐'));
    await tester.pump();
    s.tool('c4', '我把这张任务单整理好了', name: 'music.propose_card_patch');
    await tester.pump(const Duration(milliseconds: 60));
    s.ticket(); // 简报卡再刷一次（真机上票面文案这时还在变）
    await tester.pumpAndSettle();

    expect(c.state.answers[2], isNull, reason: '前置：第三题此时就该还没答');
    expect(c.state.confirmGate.reason, '还有 1 题没答，可以点「跳过这题」');
    expect(_cardScroll(tester).position.pixels, greaterThan(p0 + 100),
        reason: '滚动动画被后来的重建撞掉 ⇒ pixels 停在 ${_cardScroll(tester).position.pixels.toStringAsFixed(1)}'
            '（起点 $p0）。真机 00:19 那一屏就是这个样子：第三题纹丝不动，只能靠用户自己滚。');
    expect(_insideCardViewport(tester, find.text('曲风偏哪边？')), isTrue);
    for (final t in ['Lo-fi', '氛围电子', '轻爵士', '钢琴独奏']) {
      expect(_insideCardViewport(tester, _option(t)), isTrue,
          reason: '第三题选项「$t」没进视口：动画被撞掉之后没人再把它补回来');
    }
    expect(_insideCardViewport(tester, semNode('跳过这题：曲风偏哪边？')), isTrue);
    await _tapRaw(tester, _option('Lo-fi'));
    expect(c.state.answers[2], 0);
    expect(find.text('还有 1 题没答，可以点「跳过这题」'), findsNothing);
    expect(c.state.confirmGate.enabled, isTrue);
  });

  // ── 记录条（不是判词，不为了绿去断言）：最坏内容下主 CTA 到底在不在视口里 ──────
  // lead 2026-11-30：「诚实做法是把简报卡做成可折叠，而不是再动天花板」，
  // 所以这条只**量**、不逼现在的版面变绿；真机坐标证据在帧 19/20/21（被输入区裁掉一半）。
  testWidgets('记录：同一屏上第三题进视口时，主 CTA「就用这些，开始做」在不在卡区视口里',
      (tester) async {
    final s = _FakeSession();
    final c = await _pump(tester, s);
    await s.send('来一首深夜加班听的歌');
    s.tool('c1', '翻出《开场三问》这份做法');
    s.tool('c2', '翻出《曲风配方》这份做法');
    await tester.pumpAndSettle();
    s.ask(lead: '先定这三件事，之后就不用再问了');
    s.tool('c3', '我把要问你的事列成了选项');
    s.ticket();
    await tester.pumpAndSettle();
    await _tapRaw(tester, _option('安静专注'));
    await _tapRaw(tester, _option('纯音乐'));
    s.toolAfterAnswers();
    await tester.pumpAndSettle();

    final v = tester.getRect(_cardArea);
    final contentH = _contentHeight(tester);
    final ctaRect = tester.getRect(semNode('就用这些，开始做（待你确认）'));
    final q3Rect = tester.getRect(find.text('曲风偏哪边？'));
    // 这条记录平时不外泄（不往测试输出里灌 print）：第三题正好进视口那一刻，主 CTA 落在
    // 898.3..954.3 而卡区视口下沿只有 797.7 —— 整颗在视口外，与真机帧 20_b「紫色按钮从
    // y≈1960 起被输入区裁掉一半」是同一件事。它一旦翻脸（那颗钮的可点性被看不见吞掉），
    // 下面那条 expect 的 reason 就把这几个数原样吐给你。
    String hRecord() => '卡区视口高=${v.height.toStringAsFixed(1)} 内容高=${contentH.toStringAsFixed(1)} '
        'pixels=${_cardScroll(tester).position.pixels.toStringAsFixed(1)} '
        'Q3.top=${q3Rect.top.toStringAsFixed(1)} '
        'CTA.top=${ctaRect.top.toStringAsFixed(1)} CTA.bottom=${ctaRect.bottom.toStringAsFixed(1)} '
        'CTA 整颗在视口内=${ctaRect.top >= v.top - 1 && ctaRect.bottom <= v.bottom + 1} '
        'state.confirmGate.enabled=${c.state.confirmGate.enabled}';
    // 唯一硬要求：那颗钮的**可点性**不许因为看不见而被吞掉（看得见与否由上面那条记录 + 真机帧说话）。
    expect(c.state.confirmGate.enabled, isFalse,
        reason: '记录条的前置：此时还剩第三题没答，主 CTA 就该是锁着的。当下读数：${hRecord()}');
  });
}
