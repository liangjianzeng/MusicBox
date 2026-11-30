// 缺陷 H（真机定案 FAIL 的那一条）· 判词按**真机的时序**，不是按"再多加一次重建"的运气。
//
// 真机铁证（小米13 `98fc9410`，包 d9a49d8-202611301308，服务端 7955 我的克隆，2026-11-30 13:14–13:23，
// 帧 `tmp/evidence/mi13-hfix/`，logcat 原文见 `tmp/evidence/mi13-hfix/logcat-hfix-prefix.txt`）：
//
//   HFIX|settle.enter q=3 ans=0 skip=0 avail=555.7 cc=null ccKeyCtx=false
//   HFIX|settle.post  avail=555.7 measuredH=808.0 cc=null pixels=0.0 max=657.3 view=166.7
//   HFIX|focus.enter target=0 sig=0/3/0/0 prevSig=null keyInMap=false keyAttached=false keys=[]
//   HFIX|focus.return reason=noCtx target=0
//   ... 答完 Q1：
//   HFIX|settle.enter q=3 ans=1 skip=0 avail=555.7 cc=808.0 ccKeyCtx=true
//   HFIX|settle.post  avail=555.7 measuredH=808.0 cc=808.0 pixels=0.0 max=490.6 view=333.4
//   HFIX|focus.enter target=1 sig=1/3/1/0 prevSig=0/3/0/0 keyInMap=false keyAttached=false keys=[0]
//   HFIX|focus.return reason=noCtx target=1
//   ... 答完 Q2：
//   HFIX|focus.enter target=2 sig=2/3/2/0 prevSig=0/3/0/0 keyInMap=false keyAttached=false keys=[0, 1]
//   HFIX|focus.return reason=noCtx target=2
//
// 三个判决（其余两条被真机数据排掉）：
//  · 「该答的那一题」的 `GlobalKey` 是 `_focusFirstUnanswered` **自己**在 post-frame 里
//    `putIfAbsent` 出来的 —— 这一帧它还没挂上件（keyAttached=false），于是 `currentContext` 必是 null，
//    于是**永远差一次重建**：`_askKeys[qIdx]` 只在"下一次 build"才轮到挂上。
//  · 真机上答一题**只**改本地 answers（`agent_bootstrap._answerAsk`：「齐了才发」）⇒ 答完一题只有
//    一次 build；而真机那一屏答完题**内容高一个字没变**（`measuredH 808.0 → 808.0`，回显「你选了…」
//    与「跳过这题 ›」共用同一行）⇒ 没有"下一次 build"⇒ 卡区永远停在 pixels=0。
//  · 旧那份 `agent_ask_reach_mi13_test.dart` 之所以绿：它的夹具答完题内容高 933.0 → 956.0 → +23px
//    触发了一次 `setState(_cardContentHeight)` ⇒ 白送第二次 build ⇒ 把上面那个洞盖住了。
//    这一份把夹具换成真机那一屏（答完题内容高不变 + 答题期间不推任何别的事件），洞就露出来。
//
// 判词一律**按结构量**（第 N 题的卡 widget / 选项 widget / 跳过钮 widget / 锚点行相对位置）：
// 真机上题干与选项都是模型现场生成的（这轮是「想要什么情绪基调」「想要什么曲风」，夹具里写的是
// 「曲风偏哪边？」），按字面串断言在真机上不可靠。下面那些字符串只是复刻形状，不是判据。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/ui/agent_ask_panel.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:musicbox/features/agent/ui/ask_card.dart';
import 'package:musicbox/features/agent/ui/brief_card.dart';

/// 真机等效逻辑尺寸：`wm size` 1080×2400 / dpr 2.75 = 392.7×872.7，**再扣掉真机上真实存在的
/// 状态栏 + 手势条**（harness 里没有这两条，整屏高度直接给到页面，卡区会白拿一块地方 ——
/// 实测：不扣时页面给两个区的 avail=679.7 / 卡区视口 407.8，而真机 logcat 量到
/// `avail=555.7 / view=333.4`，差的 124 逻辑 px 就是这两条 bar）。
/// 判"够不够得着"必须拿真机那块地方量，否则 Q2 的选项是"白进视口"的。
const Size _mi13 = Size(392.7, 748.7);

class _FakeSession implements AgentSession {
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
    _ctl.add(const AssistantTextDelta('就按这三条来：安静专注 / 纯音乐 / 轻 Lo-fi。'));
    _ctl.add(const TurnFinished(
        reply: '就按这三条来：安静专注 / 纯音乐 / 轻 Lo-fi。',
        usedTool: true,
        mode: 'llm+rule'));
  }

  /// 真机口径：答一题只记一笔（`_answerAsk` 要**齐了才发**给模型）——
  /// 所以答完 Q1、Q2 各自只惊动一次重建，与 logcat 里"每次答题只出现一行 settle.enter"同形。
  @override
  Future<void> answer(int qIdx, int? optionIdx) async {
    answered[qIdx] = optionIdx;
  }

  @override
  Future<void> skipQuestion(int qIdx) async => skipped.add(qIdx);

  void ask({String? lead, List<Map<String, dynamic>>? questions}) =>
      _ctl.add(NeedsUserAnswer((questions ?? _questionsDevice).toList(), lead: lead));

  void tool(String id, String label, {String name = 'library.search'}) => _ctl.add(
      ToolCallRequested(AgentToolCall(
          id: id, name: name, arguments: const <String, dynamic>{}, label: label)));

  void ticket() => _ctl.add(const TicketIssued(AgentTicketInfo(
        id: 'mktick_hfix_9c0f79',
        actionLabel: '出 3 条候选',
        diff: '深夜加班听的安静纯音乐 · 3 条 · 180 秒',
        minutes: 0,
        count: 3,
        sec: 180,
      )));

  Future<void> dispose() async => _ctl.close();
}

/// 真机 2026-11-30 那一屏（模型现场生成的原话照抄，用于复刻**形状**：每题四个选项、
/// 推荐项的 label 里带「（推荐）」三个字 ⇒ 第一排挤三个、第二排一个）。
const List<Map<String, dynamic>> _questionsDevice = [
  {
    'q_idx': 0,
    'q': '想要什么情绪基调',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '安静专注（推荐）', 'set': {'mood_add': ['安静专注']}},
      {'idx': 1, 'label': '治愈温暖', 'set': {'mood_add': ['治愈温暖']}},
      {'idx': 2, 'label': '慵懒松弛', 'set': {'mood_add': ['慵懒松弛']}},
      {'idx': 3, 'label': '放空', 'set': {'mood_add': ['放空']}},
    ],
  },
  {
    'q_idx': 1,
    'q': '谁来唱',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '纯音乐（推荐）', 'set': {'vocal': 'instrumental'}},
      {'idx': 1, 'label': '女声', 'set': {'tags_add': ['female vocal']}},
      {'idx': 2, 'label': '男声', 'set': {'tags_add': ['male vocal']}},
      {'idx': 3, 'label': '都可以', 'set': {}},
    ],
  },
  {
    'q_idx': 2,
    'q': '想要什么曲风',
    'recommended_idx': 0,
    'options': [
      {'idx': 0, 'label': '轻 Lo-fi（推荐）', 'set': {'genre_add': ['Lo-fi']}},
      {'idx': 1, 'label': '氛围电子', 'set': {'genre_add': ['氛围电子']}},
      {'idx': 2, 'label': '民谣吉他', 'set': {'genre_add': ['民谣吉他']}},
      {'idx': 3, 'label': '钢琴', 'set': {'genre_add': ['钢琴独奏']}},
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

/// 真机那一屏：**答题进行中**的样子 —— 模型先跑两步（常驻条起来）→ 一次问齐三题。
/// 简报卡（带票面）此时**还没上屏**：真机 logcat 里答题全程 `measuredH=808.0` 一个字没变，
/// 那份内容就是"区头 + 三张卡"；票面是答完题、答案发回模型之后才来的（`_armTicket`）。
/// 把票面提前到这里挂，会让"答完 Q1 简报卡自己长高 23px"白送一次重建 —— 那正是旧判词绿着、
/// 真机却死了的那条运气（见文件头）。
Future<AgentUiController> _deviceScreen(WidgetTester tester, _FakeSession s) async {
  final c = await _pump(tester, s);
  await s.send('来一首深夜加班听的歌');
  s.tool('c1', '翻出《开场三问》这份做法');
  s.tool('c2', '翻出《曲风配方》这份做法');
  await tester.pumpAndSettle();
  s.ask(lead: '深夜加班的歌，我来帮你定几个关键方向，点上面的选项就行');
  s.tool('c3', '我把要问你的事列成了选项');
  await tester.pumpAndSettle();
  return c;
}

/// 答完题、答案回到模型之后才有的那一格：简报卡（带票面）。真机顺序如此。
Future<void> _armTicket(WidgetTester tester, _FakeSession s) async {
  s.ticket();
  await tester.pumpAndSettle();
}

Finder get _cardArea => find.byKey(const ValueKey('agent-card-area'));

// ── 结构 finder：一律"第 N 题的那张卡里的某某 widget"，不按模型生成的字面串 ──────────
Finder cardAt(int i) => find.byType(AgentAskCard).at(i);

/// 第 i 题的**选项 widget**（语义节点 label 以「选项：」开头；题面文字换了也不影响）。
Finder optionsOf(int i) => find.descendant(
      of: cardAt(i),
      matching: find.byWidgetPredicate(
          (w) => w is Semantics && (w.properties.label ?? '').startsWith('选项：')),
    );

/// 第 i 题的**跳过钮 widget**。
Finder skipOf(int i) => find.descendant(
      of: cardAt(i),
      matching: find.byWidgetPredicate(
          (w) => w is Semantics && (w.properties.label ?? '').startsWith('跳过这题')),
    );

/// 第 i 题的**题干那一行**（卡里第一个 Text 就是题干 —— 卡片本体结构，见 ask_card.dart）。
Finder titleOf(int i) =>
    find.descendant(of: cardAt(i), matching: find.byType(Text)).first;

/// 那个件是否**整颗**落在卡区视口里（露出一点点不算：露出来的那几行既点不到也给不出答案）。
bool _insideCardViewport(WidgetTester tester, Finder finder) {
  expect(finder, findsOneWidget, reason: '要量的件在树里必须唯一存在');
  final r = tester.getRect(finder);
  final v = tester.getRect(_cardArea);
  return r.top >= v.top - 1 && r.bottom <= v.bottom + 1 && r.height > 0;
}

/// 卡区**自己**那条 Scrollable（外层步骤流/聊天流滚了都不算）。
ScrollableState _cardScroll(WidgetTester tester) {
  final inCard = find.descendant(of: _cardArea, matching: find.byType(Scrollable));
  expect(inCard, findsWidgets, reason: '卡区里没有 Scrollable：内部自滚这条根本不存在了');
  final candidates = <ScrollableState>[];
  for (final e in inCard.evaluate()) {
    final st = tester.state<ScrollableState>(find.byWidget(e.widget as Widget));
    if (st.position.hasContentDimensions) candidates.add(st);
  }
  expect(candidates, isNotEmpty, reason: '卡区的 Scrollable 没有内容尺寸 —— 判不到"滚没滚"');
  return candidates.first;
}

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

String _readout(WidgetTester tester) {
  final v = tester.getRect(_cardArea);
  final p = _cardScroll(tester).position;
  String r(int i) {
    final t = tester.getRect(titleOf(i));
    return 'Q${i + 1}.top=${t.top.toStringAsFixed(1)}';
  }

  return '卡区视口 ${v.top.toStringAsFixed(1)}..${v.bottom.toStringAsFixed(1)}'
      '(高 ${v.height.toStringAsFixed(1)}) 内容高 ${_contentHeight(tester).toStringAsFixed(1)} '
      'pixels=${p.pixels.toStringAsFixed(1)} max=${p.maxScrollExtent.toStringAsFixed(1)} '
      '${r(0)} ${r(1)} ${r(2)}';
}

/// 直接点那个件本身：不 drag、不 ensureVisible、不 warnIfMissed —— 点不到就要红。
Future<void> _tapRaw(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  group('H：真机时序下版面必须自己把该答的那一题带到眼前（零 drag、不靠额外重建）', () {
    testWidgets('答完 Q1：卡区 pixels 必须自己变，该答的 Q2 的四个选项 + 跳过钮整颗进视口',
        (tester) async {
      final s = _FakeSession();
      final c = await _deviceScreen(tester, s);

      // ── 前置：这就是真机那一屏（三题 + 简报 + 常驻条），内容比卡区能给的高 ──
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      final cardRect = tester.getRect(_cardArea);
      expect(_contentHeight(tester), greaterThan(cardRect.height),
          reason: '前置：卡区装的东西必须比卡区能给的高，否则这条判词判的是一个装得下的局面。'
              '当下：${_readout(tester)}');
      expect(_insideCardViewport(tester, titleOf(0)), isTrue,
          reason: '前置：第一题得在眼前，否则连"答 Q1"都做不到。当下：${_readout(tester)}');
      // 真机：答完 Q1 之前，该答的 Q2 既没贴在卡区上沿、它自己的跳过钮也在裁切线以下
      // （帧 g01：Q2 题干在 y≈1650、第二排选项「都可以」只露半颗、跳过钮整张看不见）。
      // 这三条前置一个都不许省 —— 它们本来就够得着的话，这条判词判不到"该谁负责滚"。
      final v0 = tester.getRect(_cardArea);
      final p0pos = _cardScroll(tester).position;
      expect(p0pos.maxScrollExtent, greaterThan(150),
          reason: '前置：卡区必须有"滚得动的余地"（真机 max=490.6），否则"该谁滚"这件事根本不存在。'
              '当下：${_readout(tester)}');
      expect(
          tester.getRect(titleOf(1)).top,
          greaterThan(v0.top + v0.height * .20),
          reason: '前置不成立：动手之前 Q2 的题干就已经贴在卡区上沿了 —— 版面没什么可滚的，'
              '这条判词判的是一个已经摆好的局面。当下：${_readout(tester)}');
      expect(_insideCardViewport(tester, skipOf(1)), isFalse,
          reason: '前置不成立：动手之前 Q2 的跳过钮就整颗看得见 —— 这一屏根本够得着。'
              '当下：${_readout(tester)}');

      final p0 = _cardScroll(tester).position.pixels;
      final h0 = _contentHeight(tester);
      final q0Top0 = tester.getRect(titleOf(0)).top; // 锚点：动手之前 Q1 题干那一行的 y

      // ── 真机那一下：只点 Q1 的选项（帧序列 f05→g01，全程零 drag）──
      // 「放空」——短 label：真机上答完这一题卡区内容高一个字没变（measuredH 808.0 → 808.0）。
      // 这里**故意不 settle**：`pumpAndSettle` 会白送出后续帧，把"下一次 build 才挂上件"的旧逻辑喂活
      // —— 这条判词在旧代码里绿着、真机（小米13 98fc9410）却死了，就差在这几帧上。
      await tester.tap(optionsOf(0).at(3));
      await tester.pump(); // 答完题的那一帧：build + post-frame（`_settleCardArea`/`_focusFirstUnanswered`）都在这帧里
      expect(c.state.answers[0], 3);
      expect(s.answered[0], 3, reason: '答案要照原样回到会话层，不许点了个空');

      // ── 判据①（真机口径的那一帧）：答完题**只泵一帧**，卡区就必须已经在动 ──
      // 为什么卡这么死：真机上答完一题只改本地 answers（`_answerAsk`「齐了才发」），回显与
      // 「跳过这题」共用一行 ⇒ logcat 里 `measuredH 808.0 → 808.0`，**没有任何东西再排第二帧**。
      // harness 里 `pumpAndSettle` 会白送后续帧，把"下一次 build 才挂上件"的旧逻辑喂活 ——
      // 这正是这条判词在旧代码里绿着、真机却死了的原因。所以这里只泵一帧（60ms < 220ms 动画），
      // 要的就是"滚动请求必须在答完题的那一帧就被发出"。
      final act1 = _cardScroll(tester).position;
      expect(act1.isScrollingNotifier.value || act1.pixels > p0 + 8, isTrue,
          reason: '答完 Q1 的**那一帧**里，卡区既没开始滚、也没被要求滚（pixels 停在 '
              '${act1.pixels.toStringAsFixed(1)}，isScrolling=false）—— 也就是 `_focusFirstUnanswered` '
              '在这一帧没发出滚动请求：它拿到的把手还没挂上件（`currentContext` 为 null）就 return 了，'
              '而真机不会再有第二帧来救它（答一题只改本地 answers，`_answerAsk`「齐了才发」，'
              'logcat 里 `measuredH 808.0 → 808.0` ⇒ 没有第二次 build）。'
              '真机 13:20:59.193 那一屏正是 `focus.return reason=noCtx target=1` + pixels 停在 0.0。'
              '当下：${_readout(tester)}（答完 Q1 前后内容高 ${h0.toStringAsFixed(1)} → '
              '${_contentHeight(tester).toStringAsFixed(1)}）');
      await tester.pumpAndSettle();

      // ── 判据②：滚定了之后，该答的那一题必须整颗在视口里，而且只许卡区自己滚 ──
      final p1 = _cardScroll(tester).position.pixels;
      expect(p1, greaterThan(p0 + 20),
          reason: '答完 Q1 卡区没自己往前滚（pixels ${p0.toStringAsFixed(1)} → ${p1.toStringAsFixed(1)}）'
              '—— 真机 13:20:59 那一屏就是这个样子：focus 在 noCtx 上 return，pixels 停在 0.0，'
              '该答的 Q2 留在裁切线以下。当下：${_readout(tester)}');
      expect(_insideCardViewport(tester, titleOf(1)), isTrue,
          reason: '该答的 Q2 题干没进卡区视口：版面没把该答的那一题带到眼前。当下：${_readout(tester)}');
      for (var k = 0; k < 4; k++) {
        expect(_insideCardViewport(tester, optionsOf(1).at(k)), isTrue,
            reason: '该答的 Q2 的第 ${k + 1} 个选项落在裁切线以下 = 真机上那句「还差 N 题」永远解不开的成因。'
                '当下：${_readout(tester)}');
      }
      expect(_insideCardViewport(tester, skipOf(1)), isTrue,
          reason: '跳过钮是那句锁给我们的唯一出路，裁在视口外就等于没给出路。当下：${_readout(tester)}');

      // 锚点：Q1 题干那一行必须被**顶上去**（真机判据是"锚点 y 跟着移动"，这里是同一件事）。
      expect(tester.getRect(titleOf(0)).top, lessThan(q0Top0 - 20),
          reason: '答完 Q1 之后 Q1 题干那一行的 y 从 ${q0Top0.toStringAsFixed(1)} 只到 '
              '${tester.getRect(titleOf(0)).top.toStringAsFixed(1)} —— 锚点没跟着动 = 卡区压根没滚'
              '（真机帧 f01…k06 里锚点 y 恒定就是这个现象）。当下：${_readout(tester)}');
      final vNow = tester.getRect(_cardArea);
      expect(tester.getRect(titleOf(1)).top,
          lessThanOrEqualTo(vNow.top + vNow.height * .20),
          reason: '`_focusFirstUnanswered` 说的是把该答的那一题摆到视口**上沿**（alignment .02）；'
              'Q2 题干没贴到上沿（top=${tester.getRect(titleOf(1)).top.toStringAsFixed(1)}，'
              '视口 ${vNow.top.toStringAsFixed(1)}..${vNow.bottom.toStringAsFixed(1)}）'
              '⇒ 这次滚的不是"该答的那一题"。当下：${_readout(tester)}');

      // 只许卡区自己滚：外层两条一步都不许动。
      double px(Finder f) => f.evaluate().isEmpty
          ? 0.0
          : tester
              .state<ScrollableState>(find.byWidget(f.evaluate().single.widget as Widget))
              .position
              .pixels;
      final stepScroll = find.ancestor(
          of: find.byKey(const ValueKey('agent-step-flow')), matching: find.byType(Scrollable));
      final chatScroll = find.descendant(
          of: find.byKey(const ValueKey('agent-chat-stream')), matching: find.byType(Scrollable));
      expect(px(stepScroll), 0.0,
          reason: '步骤流那条 SingleChildScrollView 动了 ${px(stepScroll)}px：滚错了人');
      expect(px(chatScroll), 0.0,
          reason: '聊天流被替用户滚了 ${px(chatScroll)}px：要滚只许卡区自己滚');

      // 真点得到才算数（不 ensureVisible、不 drag 替用户滚）。
      await _tapRaw(tester, optionsOf(1).at(3)); // 「都可以」——短 label
      expect(c.state.answers[1], 3, reason: '点 Q2 的「都可以」没落上：那个位置根本没被点到（版面没把它摆到位）');
      expect(s.answered[1], 3, reason: '答案必须回到会话层');
    });

    testWidgets('答完 Q2：第三题的四个选项 + 跳过钮不靠人手自己进视口，点完锁当场解开', (tester) async {
      final s = _FakeSession();
      final c = await _deviceScreen(tester, s);
      // 动手之前第三题整张在裁切线以下（真机：不手动 swipe 就永远够不着）。
      for (var k = 0; k < 4; k++) {
        expect(_insideCardViewport(tester, optionsOf(2).at(k)), isFalse,
            reason: '前置不成立：没动手第三题的选项就已经在视口里了 —— 这一屏够得着，判词判不到东西。'
                '当下：${_readout(tester)}');
      }
      expect(_insideCardViewport(tester, skipOf(2)), isFalse,
          reason: '前置：第三题的跳过钮动手前也必须看不见。当下：${_readout(tester)}');

      final p0 = _cardScroll(tester).position.pixels;
      await _tapRaw(tester, optionsOf(0).at(3));
      final pQ2 = _cardScroll(tester).position.pixels; // 答 Q2 之前卡区停在哪
      await tester.tap(optionsOf(1).at(3)); // 「都可以」——短 label
      await tester.pump();
      expect(c.state.answers.length, 2, reason: '两次作答没都落到会话上');
      // 判据①（真机口径的那一帧）：答完 Q2 只泵一帧，卡区就必须已经朝第三题动起来。
      // 真机 13:23:22.642 那一下是 `focus.return reason=noCtx target=2` ⇒ 第三题整张压在裁切线以下。
      final act2 = _cardScroll(tester).position;
      expect(act2.isScrollingNotifier.value || act2.pixels > pQ2 + 8, isTrue,
          reason: '答完 Q2 的**那一帧**里，卡区既没开始滚、也没被要求滚（pixels 停在 '
              '${act2.pixels.toStringAsFixed(1)}，isScrolling=false）：`_focusFirstUnanswered` 没为第三题'
              '发出滚动请求 —— 把手没挂上件就 return，而真机不会再有第二帧来救它。'
              '真机 13:23:22.642 那一下正是 `focus.return reason=noCtx target=2` ⇒ 第三题整张压在裁切线以下。'
              '当下：${_readout(tester)}');
      await tester.pumpAndSettle();
      final qTick = _cardScroll(tester).position.pixels;
      expect(qTick, greaterThan(pQ2 + 20),
          reason: '答完 Q2 之后卡区一点没朝第三题挪（pixels ${pQ2.toStringAsFixed(1)} → '
              '${qTick.toStringAsFixed(1)}）—— 第三题整张还压在裁切线以下。当下：${_readout(tester)}');

      final p1 = _cardScroll(tester).position.pixels;
      expect(p1, greaterThan(p0 + 20),
          reason: '答完 Q2 卡区没自己滚（pixels ${p0.toStringAsFixed(1)} → ${p1.toStringAsFixed(1)}）：'
              '真机 13:23:22 那一屏 focus 在 noCtx 上 return，第三题纹丝不动。当下：${_readout(tester)}');
      expect(_insideCardViewport(tester, titleOf(2)), isTrue,
          reason: '该答的第三题题干没进视口。当下：${_readout(tester)}');
      for (var k = 0; k < 4; k++) {
        expect(_insideCardViewport(tester, optionsOf(2).at(k)), isTrue,
            reason: '第三题第 ${k + 1} 个选项落在裁切线以下：用户不是不想答，是够不着。当下：${_readout(tester)}');
      }
      expect(_insideCardViewport(tester, skipOf(2)), isTrue,
          reason: '跳过钮裁在视口外 = 那句锁没给出路。当下：${_readout(tester)}');

      await _tapRaw(tester, optionsOf(2).at(3)); // 「钢琴」——2 字短 label
      expect(c.state.answers[2], 3, reason: '点第三题的「钢琴」没落上：那个位置根本没被点到');
      expect(s.answered[2], 3);
      await _armTicket(tester, s); // 票面这时才来（真机顺序）
      expect(c.state.confirmGate.enabled, isTrue,
          reason: '答完就得当场能拍板 —— 缺陷 H 的最终症状就是那颗钮永远点不动');
      expect(c.state.unansweredCount, 0);
    });

    // H4：版面负责滚，但不许跟用户抢滚动条。
    testWidgets('用户自己拖过之后，版面不许把人拉回去（拖完停手，再惊动一次重建也不许动）',
        (tester) async {
      final s = _FakeSession();
      await _deviceScreen(tester, s);
      await _tapRaw(tester, optionsOf(0).at(3)); // 版面自己滚过一次（判据在上面两条里）
      await tester.drag(_cardArea, const Offset(0, 120)); // 用户自己往回拖
      await tester.pumpAndSettle();
      final pUser = _cardScroll(tester).position.pixels;

      // 用户停手：只惊动一次与"该答谁"无关的重建（模型又推来一步）。
      s.tool('c9', '顺手把候选池翻了一遍');
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10)); // 真机判据：停手等 10s 帧不许自己动
      await tester.pumpAndSettle();
      expect(_cardScroll(tester).position.pixels, pUser,
          reason: '用户手停之后版面又把他拉回去（${pUser.toStringAsFixed(1)} → '
              '${_cardScroll(tester).position.pixels.toStringAsFixed(1)}）：版面负责滚，不是抢用户的滚。');
    });
  });
}
