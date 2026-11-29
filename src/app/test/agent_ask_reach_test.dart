// V61-③ 缺陷 C：第三张提问卡必须**够得着**（2026-11-29 小米13 `98fc9410` / `.ag7` 真机）。
//
// 复现（「深夜加班的歌」那组三题，2/2 复现）：三题一次问齐时，主 CTA 一直停在
// 「还有 1 题没答，可以点「跳过这题」」—— 不是模型没出题，也不是答案没送回去，
// 是**第三张卡压在卡区视口下沿之外**：那一题用户压根点不到，于是那道锁永远解不开。
//
// 取证与结论（`tmp/evidence/mi13-ag7/defectC-01..08`，含 widget/render tree）：
// 卡片区 `agent-card-area` 与聊天流 `agent-chat-stream` 是**兄弟**（不是套在聊天 ListView 里），
// 内层滚动在测试里也证明吃得到拖拽 —— 所以病根不是"滚不动"，是**配额写死的 6:4**：
// 四成那点高度装不下"三张卡 + 区头"，而单题时那四成又空着（同一版版面被吐槽了两次）。
//
// 这一份钉五条，一条都不越界：
//  ① 真机尺寸（393×850）三题一次问齐：**一个字都没点过**，第三张卡的选项与跳过钮就在视口里，
//     而且**直接 tap 得到**（不许 `ensureVisible` 先把它们滚进来再点 —— 那是在替用户滚屏幕）；
//  ② 更矮的屏（393×620）：装不下时，**该答的那一题**必须自己出现在视口里（版面负责滚，不是用户）；
//  ③ 答完/跳过最后一题，「还有 N 题没答」那句锁必须当场解开（CTA 从结构上不再卡住）；
//  ④ (a) 最坏内容那一屏（三题 **+ 简报卡**，卡区里的东西比它能给的高还多）：该答的第三题
//     必须自己出现在卡区视口里（题面 + 选项 + 跳过钮），点完那句锁当场消失、主 CTA 当场可点 ——
//     "装不下"由版面自己滚解决，**不许靠压消息区**（那条地板在 `agent_layout_compact_test.dart`）；
//  ⑤ 反面（不许回退到旧病）：只有一题时卡区不许比它装的东西高（那半屏空白被吐槽过），
//     消息区仍有四成地板、输入框不许被顶出屏，题干 / 选项 / 「你选了「…」」回显 / 跳过钮
//     **一个字不许改**，引导语仍只念一遍（紧凑度不许倒退）。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/ui/agent_ask_panel.dart';
import 'package:musicbox/features/agent/ui/agent_cocreate_page.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:musicbox/features/agent/ui/ask_card.dart';
import 'package:musicbox/features/agent/ui/brief_card.dart';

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
  Future<void> answer(int qIdx, int? optionIdx) async => answered[qIdx] = optionIdx;

  @override
  Future<void> skipQuestion(int qIdx) async => skipped.add(qIdx);

  void ask({String? lead, List<Map<String, dynamic>>? questions}) =>
      _ctl.add(NeedsUserAnswer((questions ?? _questions3).toList(), lead: lead));

  /// 真机那一屏不是"空屏出题"：出题之前模型已经跑过几步（`library.search` 那几跳），
  /// 常驻状态条就住在消息区与卡区**外面**，也在抢同一屏的地方 —— 最坏内容必须带上它，
  /// 否则卡区给的配额虚高，"装不下"这个前提就没了。
  void tool(String id, String label, {String name = 'library.search'}) => _ctl.add(
      ToolCallRequested(AgentToolCall(
          id: id, name: name, arguments: const <String, dynamic>{}, label: label)));

  void ticket() => _ctl.add(const TicketIssued(AgentTicketInfo(
        id: 'tk_1',
        actionLabel: '出 3 条候选',
        diff: '深夜加班听的安静纯音乐 · 3 条 · 180 秒',
        minutes: 2,
        count: 3,
        sec: 180,
      )));

  Future<void> dispose() async => _ctl.close();
}

/// 真机那组三题（题干与选项**原话**照抄 `defectC-*` 取证，一个字不许改 —— 判词不许顺手改文案）。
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
  WidgetTester tester,
  _FakeSession s, {
  Size size = const Size(393, 850), // 真机 392.7×872.7 / dpr 2.8 的等效逻辑尺寸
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

/// 三题上屏（真机那段：说一句灵感 → 一次问齐三题）。
Future<AgentUiController> _threeQuestions(WidgetTester tester, _FakeSession s,
    {Size size = const Size(393, 850)}) async {
  final c = await _pump(tester, s, size: size);
  await s.send('来一首深夜加班听的安静纯音乐');
  s.ask(lead: '先定这三件事，之后就不用再问了');
  await tester.pumpAndSettle();
  return c;
}

Finder get _cardArea => find.byKey(const ValueKey('agent-card-area'));

/// 那个件是否**真的落在卡区视口里**（在屏幕上不算 —— 被卡区裁掉的那部分肉眼看不见，
/// 真机上第三张卡就是这么"在树里、屏上没有"的）。
bool _insideCardViewport(WidgetTester tester, Finder finder) {
  final r = tester.getRect(finder);
  final v = tester.getRect(_cardArea);
  return r.top >= v.top - 1 && r.bottom <= v.bottom + 1 && r.height > 0;
}

/// 卡区里**装了**多少东西（提问卡 + 简报卡，各自渲染出来的真实高度）。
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
  return h + (n > 1 ? 10 : 0); // 两堆之间那条 SizedBox(height: 10)
}

/// 直接点：不 `ensureVisible`、不加 `warnIfMissed:false`（§11.6：点不到就是要红）。
Future<void> _tapRaw(WidgetTester tester, Finder finder) async {
  expect(finder, findsOneWidget);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  group('V61-③ 缺陷 C：第三张提问卡必须够得着', () {
    testWidgets('真机尺寸三题一次问齐：第三张的选项与跳过钮就在视口里（一个字都没点过）',
        (tester) async {
      final s = _FakeSession();
      final c = await _threeQuestions(tester, s);
      expect(find.byType(AgentAskCard), findsNWidgets(3));

      // 三道题干 + 第三题的选项与跳过钮，全部要在卡区视口里。
      for (final t in ['想要什么情绪？', '谁来唱？', '曲风偏哪边？']) {
        expect(_insideCardViewport(tester, find.text(t)), isTrue,
            reason: '题干「$t」没落在卡区视口里 —— 用户看不见题面就等于没问');
      }
      for (final t in ['电子', '民谣']) {
        expect(_insideCardViewport(tester, find.text(t)), isTrue,
            reason: '第三张卡的选项「$t」落在卡区视口之外，就是真机那个"还有 1 题没答"的成因');
      }
      expect(
        _insideCardViewport(tester, semNode('跳过这题：曲风偏哪边？')),
        isTrue,
        reason: '第三题的跳过钮也得够得着 —— 它是那句锁里给我们的唯一出路，点不到就等于没有出路',
      );

      // 真点一下：点在**那个件**上才算数（点在别处 = 命中测试没打中，答案不会落进 state）。
      await _tapRaw(tester, find.text('民谣'));
      expect(c.state.answers[2], 1, reason: '点「民谣」没落到第三题上：那个位置根本没被点到');
      expect(s.answered[2], 1, reason: '答案必须照原样回到会话层，不许点了个空');
      expect(_insideCardViewport(tester, find.text('你选了「民谣」')), isTrue,
          reason: '点完要当场看见自己的选择（回显是既有验收，不许为省地方砍掉）');
    });

    testWidgets('更矮的屏（393×620）：装不下时，**该答的那一题**必须自己出现在视口里', (tester) async {
      final s = _FakeSession();
      final c = await _threeQuestions(tester, s, size: const Size(393, 620));
      final areaH = tester.getRect(_cardArea).height;
      expect(areaH, greaterThan(0));

      // 答完前两题 ⇒ 该答的换成第三题：版面必须自己把它带到眼前，不许要求用户先滚屏幕。
      await _tapRaw(tester, find.text('平静'));
      await _tapRaw(tester, find.text('女声'));
      expect(_insideCardViewport(tester, find.text('曲风偏哪边？')), isTrue,
          reason: '第三题该答了却不在视口里 —— 真机上用户不是不想答，是够不着，'
              '于是 CTA 永远停在「还有 1 题没答，可以点「跳过这题」」');
      await _tapRaw(tester, find.text('民谣'));
      expect(c.state.answers[2], 1);
      expect(s.answered[2], 1);
    });

    testWidgets('答完最后一题：「还有 N 题没答」那句锁必须当场解开', (tester) async {
      final s = _FakeSession();
      final c = await _threeQuestions(tester, s);
      s.ticket(); // 简报卡 + 主 CTA（真机上锁就挂在那颗钮下面）
      await tester.pumpAndSettle();

      // 真机现场：前两题答完、只剩第三题够不着 ⇒ 锁停在「还有 1 题没答」上解不开。
      await _tapRaw(tester, find.text('平静'));
      await _tapRaw(tester, find.text('女声'));
      expect(c.state.confirmGate.enabled, isFalse);
      expect(c.state.confirmGate.reason, '还有 1 题没答，可以点「跳过这题」',
          reason: '这句锁的原话一个字不许改（真机上它就是卡住主 CTA 的那句）');
      // 那句原话挂在简报卡主 CTA 下面。简报在长内容底下，先把它带到眼前再看 ——
      // "一个字都没点过就必须在视口里"要求的是**该答的题**（上面两条判词），不是这颗还点不动的钮。
      await tester.drag(_cardArea, const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(find.text('还有 1 题没答，可以点「跳过这题」'), findsOneWidget);
      await tester.drag(_cardArea, const Offset(0, 600));
      await tester.pumpAndSettle();

      await _tapRaw(tester, find.text('民谣'));

      expect(find.text('还有 1 题没答，可以点「跳过这题」'), findsNothing,
          reason: '三题都齐了还写着"还欠 1 题"= 把已经答过的问题说成没答');
      expect(c.state.confirmGate.enabled, isTrue,
          reason: '答完就得当场能拍板 —— 缺陷 C 的最终症状就是这颗钮永远点不动');
    });

    testWidgets('反面：卡区不许比它装的东西高（内容只有一张卡时也不许留半屏空白）', (tester) async {
      // 内容**确实短**的那一屏：只挂一张简报卡（没提问卡）—— 正是"内容只有一格、
      // 区却按配额摆出大半屏"的那个空白现场。
      final s = _FakeSession();
      // 屏越高，写死配额留下的空白越难看 —— 拿 393×950 判，红得清楚。
      await _pump(tester, s, size: const Size(393, 950));
      s.ticket();
      await tester.pumpAndSettle();
      expect(find.byType(AgentBriefCard), findsOneWidget, reason: '前置：这一屏就得只有简报卡');
      expect(find.byType(AgentAskCard), findsNothing);

      final cardRect = tester.getRect(_cardArea);
      final contentH = _contentHeight(tester);
      // 内容装得下时，主角必须回到消息区那边（老板 2026-11-28 那句「卡片提问占的位置太多」
      // 的另一半 —— 卡片只拿它需要的，剩下的全是话的地方）。
      final chatRect = tester.getRect(find.byKey(const ValueKey('agent-chat-stream')));
      expect(chatRect.height, greaterThan(cardRect.height),
          reason: '卡区内容只有一张卡，消息区却比它矮 —— 卡片又变成主角了');
      // 区内边距 6 + 10 = 16 是布局自带的（两堆之间那条 10 已算进 contentH），多给的都算空白。
      expect(cardRect.height - contentH, lessThanOrEqualTo(16 + 8),
          reason: '卡区比它装的东西高出 ${(cardRect.height - contentH).toStringAsFixed(0)}px：'
              '写死配额留下的半屏空白 —— 上面那半屏消息区本来能多喘一口气');
      expect(tester.getRect(find.byType(TextField)).bottom,
          lessThanOrEqualTo(tester.getRect(find.byType(MaterialApp)).bottom + 1),
          reason: '输入区永远在屏上（它是 Column 里的定高件，排在弹性区之外）');
    });

    testWidgets('反面：简报卡那颗主 CTA 不许压在卡区视口下沿之外', (tester) async {
      // 同一味病的另一处现场：简报卡渲染出来 339px 高，旧版面按写死的四成只给到 294px
      // （393×850）—— 于是那颗唯一能拍板的「就用这些，开始做」正好落在裁切线以下。
      // 配额改成按内容给之后它整张放得下；这条判词不许退回写死的百分比。
      final s = _FakeSession();
      await _pump(tester, s);
      s.ticket();
      await tester.pumpAndSettle();
      expect(find.byType(AgentBriefCard), findsOneWidget);
      expect(tester.getSize(find.byType(AgentBriefCard)).height,
          greaterThan(tester.getRect(_cardArea).height * .5),
          reason: '前置：这一屏的简报确实比半格还高（否则这条判词什么都没判）');
      expect(_insideCardViewport(tester, find.text('就用这些，开始做')), isTrue,
          reason: '出曲前只有这一次总确认：能把拍板的钮裁到视口外面，等于把整条路堵死');
    });

    testWidgets('反面：三题 + 简报同时挂着时，消息区仍有地板、输入框不许被顶出屏', (tester) async {
      final s = _FakeSession();
      await _threeQuestions(tester, s);
      s.ticket();
      await tester.pumpAndSettle();

      final chatRect = tester.getRect(find.byKey(const ValueKey('agent-chat-stream')));
      final cardRect = tester.getRect(_cardArea);
      final composerRect = tester.getRect(find.byType(TextField));
      final viewport = tester.getRect(find.byType(MaterialApp));
      final two = chatRect.height + cardRect.height;
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      expect(chatRect.height / two, greaterThanOrEqualTo(.40 - .02),
          reason: '卡片是问用户的话，不是主角：消息区这条地板 = 1 − 卡区天花板（`.60`）= **四成**。'
              '它是当年写死 6:4 里唯一值得留下的那半条（老板原话「卡片提问占的位置太多，'
              '智能体消息没啥位置看了」），配额换掉之后它必须在，也不许为了装卡片再往下改');
      expect(cardRect.bottom, lessThanOrEqualTo(composerRect.top + 1),
          reason: '卡片区不许盖到输入框下面');
      expect(composerRect.bottom, lessThanOrEqualTo(viewport.bottom + 1));
      // 内容装不下时卡区自己内部滚（不许把消息区顶没）。
      final pos = tester.state<ScrollableState>(
        find.descendant(of: _cardArea, matching: find.byType(Scrollable)).first,
      );
      expect(pos.widget.axis, isNotNull);
    });

    // ── (a) 最坏内容（三题 + 简报卡）：该答的那一题必须被带到眼前 ────────────────
    // 缺陷 C 的正解是**两半**：`_cardExtent` 管"装得下"，`_focusFirstUnanswered` 管
    // "装不下时也要把该答的那一题摆到眼前"。上面几条判的是没有简报卡时的形状；这一条判
    // 真机取证里最坏的那一屏 —— 三题 + 简报卡一起挂着，卡区里的东西（~590px）比卡区能给
    // 的高还多。这时候不许去压消息区（那条地板在 `agent_layout_compact_test.dart` 的 (b)），
    // 只许版面自己滚：谁该答，谁出现在视口里。
    testWidgets('最坏内容（三题 + 简报卡）：该答的第三题自己出现在视口里，点完锁当场解开、主 CTA 变可点',
        (tester) async {
      final s = _FakeSession();
      final c = await _threeQuestions(tester, s);
      // 出题之前真机上是跑过几步的（常驻状态条住在两个区外面，也在抢同一屏的地方）——
      // 不带上它，卡区配额虚高，"装不下"这个前提就是假的。
      for (final (id, label) in const [
        ('c1', '先把你要的三件事列清楚'),
        ('c2', '再挑几个能听的候选'),
        ('c3', '把内置的做法翻出来看看'),
      ]) {
        s.tool(id, label);
      }
      s.ticket(); // 简报卡进来 ⇒ 这一屏就是取证里"装不下"的那一屏
      await tester.pumpAndSettle();

      // 前置：这一屏确实装不下（内容真高 > 卡区能给的高）—— 否则"该答的题自己滚进来"
      // 这件事根本没被判到，绿得没有意义。
      final cardRect = tester.getRect(_cardArea);
      expect(find.byType(AgentAskCard), findsNWidgets(3));
      expect(find.byType(AgentBriefCard), findsOneWidget);
      expect(_contentHeight(tester), greaterThan(cardRect.height),
          reason: '前置：卡区里装的东西必须比卡区本身高（真机最坏那一屏的形状），'
              '否则这条判词判的是一个装得下的局面');

      // 前两题就在视口里 —— 一个字都没滚、没 ensureVisible，直接点得到。
      await _tapRaw(tester, _option('平静'));
      await _tapRaw(tester, _option('女声'));
      expect(c.state.answers[0], 0);
      expect(c.state.answers[1], 0);
      expect(s.answered[0], 0, reason: '答案要照原样回到会话层，不许点了个空');
      expect(s.answered[1], 0);
      expect(find.text('还有 1 题没答，可以点「跳过这题」'), findsOneWidget,
          reason: '前置：只剩第三题没答 —— 真机上主 CTA 就是被这一句永远锁住的');

      // 该答的换成第三题了：版面必须自己把它带到卡区视口里（题面 + 选项 + 跳过钮）。
      // 这一组就是缺陷 C 的原症状 —— 它们落在裁切线以下时，那一题用户压根点不到。
      //
      // 这条判词靠的是**版面自己滚**，不是"内容刚好还装得下"：下面这条先证明卡区确实
      // 自己滚过（`pixels > 0`），否则"第三题在视口里"可能只是运气好。
      final cardScroll = tester.state<ScrollableState>(
        find.descendant(of: _cardArea, matching: find.byType(Scrollable)).first,
      );
      expect(cardScroll.position.pixels, greaterThan(0),
          reason: '卡区没自己滚过就把第三题摆进了视口 = 这一屏其实装得下，'
              '这条判词就没判到"装不下时该谁负责滚"（前置的 _contentHeight > 卡区高 是同一件事的另一半）');
      expect(_insideCardViewport(tester, find.text('曲风偏哪边？')), isTrue,
          reason: '该答的第三题题面没在卡区视口里：版面没把该答的那一题带到眼前');
      for (final t in ['电子', '民谣']) {
        expect(_insideCardViewport(tester, _option(t)), isTrue,
            reason: '第三题的选项「$t」落在裁切线以下 = 真机那个「还有 1 题没答」的成因；'
                '装不下时该由版面自己滚（不靠抢消息区，那条地板在 compact 那份判着）');
      }
      expect(_insideCardViewport(tester, semNode('跳过这题：曲风偏哪边？')), isTrue,
          reason: '跳过钮是那句锁给我们的唯一出路，裁在视口外就等于没给出路');

      // 真点一下第三题：直接 tap，不 ensureVisible（替用户滚屏幕再点 = 没修）。
      await _tapRaw(tester, _option('民谣'));
      expect(c.state.answers[2], 1, reason: '点「民谣」没落到第三题上：那个位置根本没被点到');
      expect(s.answered[2], 1, reason: '答案必须回到会话层');
      expect(find.text('你选了「民谣」'), findsOneWidget,
          reason: '点完要当场看见自己的选择（回显是既有验收，不许为省地方砍掉）');

      // 锁当场解开 + 主 CTA 当场能拍板：出曲前唯一那次总确认不许永远灰着。
      expect(find.text('还有 1 题没答，可以点「跳过这题」'), findsNothing,
          reason: '三题都齐了还写着"还欠 1 题"= 把已经答过的问题说成没答（缺陷 C 的原症状）');
      expect(c.state.confirmGate.enabled, isTrue,
          reason: '答完就得当场能拍板 —— 缺陷 C 的最终症状就是那颗钮永远点不动');
      expect(semNode('就用这些，开始做（待你确认）', enabled: true), findsOneWidget,
          reason: '主 CTA 必须从 disabled 翻成 enabled=true（语义节点上说的可点才算数）');
    });

    testWidgets('反面：题干 / 选项 / 回显 / 跳过钮 一个字不许改，引导语仍只念一遍', (tester) async {
      final s = _FakeSession();
      final c = await _threeQuestions(tester, s);

      // 题干与选项：原话逐条点存在（改动一个字这条就红 —— 修版面不许顺手改文案）。
      for (final t in [
        '想要什么情绪？',
        '谁来唱？',
        '曲风偏哪边？',
        '平静',
        '热血',
        '微醺',
        '女声',
        '男声',
        '电子',
        '民谣',
      ]) {
        expect(find.text(t), findsOneWidget, reason: '原话「$t」不在了或被改了：修版面不许动文案');
      }
      for (final t in ['想要什么情绪？', '谁来唱？', '曲风偏哪边？']) {
        expect(semNode('跳过这题：$t'), findsOneWidget, reason: '「跳过这题：$t」这颗钮不许没');
      }
      // 紧凑度不许倒退（引导语只念一遍 + 区头计数行还在）。
      expect(find.text('先定这三件事，之后就不用再问了'), findsOneWidget,
          reason: '引导语在区头念一遍就够，卡里再念一遍就是"卡片占位置"的那几行');
      expect(find.text('还差 3 题'), findsOneWidget);

      await _tapRaw(tester, find.text('热血'));
      expect(c.state.answers[0], 1);
      expect(find.text('你选了「热血」'), findsOneWidget, reason: '回显必须是用户选中的**原话**');
    });
  });
}

Finder semNode(String label, {bool button = true, bool? enabled}) =>
    find.byWidgetPredicate((w) {
      if (w is! Semantics) return false;
      final p = w.properties;
      if (p.label != label) return false;
      if (button && p.button != true) return false;
      if (enabled != null && p.enabled != enabled) return false;
      return true;
    });

/// 某一题的选项那颗 chip（照语义节点找，不看屏幕位置 —— 判"够不够得着"要拿**这个件本身**
/// 的矩形量，`find.text` 那颗 Text 只是 chip 里的字）。
///
/// 为什么不 `find.text`：答完题之后简报卡里也会印出同一个词（「平静」「女声」…），
/// 拿文案找就撞成两个，命中的是哪一个全看运气。语义节点是唯一所指。
Finder _option(String label) => find.byWidgetPredicate((w) {
      if (w is! Semantics) return false;
      final l = w.properties.label;
      if (l == null) return false;
      return l == '选项：$label' || l.startsWith('选项：$label（'); // 「（AI 推荐）」是后缀
    });
