// 模型点了一个**不在册**的能力名时，日志必须念得出那个名字 —— 而屏上一个字都不许多
// （2026-12-02，lead 拍板。真机 K40 那轮 `tmp/evidence/k40-0d96851/`：屏上反复出现
//  「这条路现在走不通 / 有个我用不上的路子，我跳过了」（`engine/agent_runner.dart` 的未知工具卡），
//  而 `[MB-STREAM]` 里只有 `tools=0` / `tools=1` 这种计数，**看不到模型到底点了什么名字** ——
//  排障全靠猜。`unknownToolNames` 今天只在护栏里（`AgentRunResult.deprecatedTools`），不打 trace。）
//
// 这一轮只许做一件事：**加一行 trace 把那个名字念出来**，走仓库既有的 `agentStreamTrace(...)`
// 那条通道（`engine/agent_transport.dart:50`，默认 `print('[MB-STREAM] …')`，宿主再接一份到
// `code_cache/mb_stream.log`；取值命令的字面与路径判词见
// `test/agent_stream_trace_sink_test.dart`）。四条边界一起钉住：
//  ① 真装配里喂一个不在册的工具名 ⇒ trace 里出现那个名字；**屏上出现的字符串集合里不许有它**
//     （§11.5 屏上零内部名是刚定的规矩，`agentHuman` 的禁词表一个字没动 —— 也不许靠它洗，
//      那条通道压根就不该把这个名字递给屏幕）。
//  ② 在册工具名的正常路径 ⇒ trace 里**不许新增**这种行（不许把每一跳都刷成日志）。
//  ③ 屏上那两句人话与修复前**逐字不变**：`这条路现在走不通` / `有个我用不上的路子，我跳过了`
//     —— 钉成常量对照，防"顺手把文案改得更具体以致漏出内部名"。
//  ④ 名字要能对上审计（同一次 run 里可归因：调用 id / 步号 / 第几次点名），
//     而**同名多次不许把 trace 刷爆**（一个 run 里同一个名字最多两行：首次一行，
//     连续失败到熔断那一档再一行）。
//
// 另钉一条反向的：不许写端侧正则去删模型的话（老板死规矩）—— 屏上那两句必须是
// **产生处就写干净的那条数据**，过一遍 `agentHuman` 一个字都不该再变。
//
// 纪律（§6.3）：跑**真装配**（真 `buildAgentEngine` + 真 `AgentToolRegistry` + 真 `SkillProvider`
// + 真 `RemoteSkillSource` 走假 HTTP + 真 `AgentBridgeSession` + 真 `AgentUiController`），
// 只把「模型回包」与「HTTP 出口」换成假的。
//  · **回合**跑在真时钟 `test()` 里，收口用 `pumpEventQueue()`；
//  · **渲染**跑 `testWidgets` + `tester.pump()` **定帧**（`pumpEventQueue` 放进 `testWidgets`
//    会挂死十分钟 —— 已有人踩过并写进同类文件顶注）；
//  · 比的是我们自己的常量与"屏上出现的字符串集合"，**不断模型生成的字面串**。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_memory.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart' show AgentChatBubble, AgentStepTile;
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

/// 模型幻觉出来的那个名字。**不含点号** —— 含点号会被 `agentHuman()` 里那条
/// 「命名段.名字」的过滤咬掉，那样"屏上不含它"就测不出真东西（是被规矩挡住的，还是压根没递上来）。
const String _ghost = 'lyric-writer';

/// 屏上那两句人话 —— 与 `agent_bootstrap.dart:102` / `agent_runner.dart` 的
/// `AgentToolDeprecated.userLabel` 逐字对照（判词③：修复前后一个字都不许变）。
const String _screenHeadline = '这条路现在走不通';
const String _screenDetail = '有个我用不上的路子，我跳过了';

/// trace 里那一行的**档名**（`未知工具：…`）。判"有没有念出来"与"正常路径不许多出这种行"都认它。
const String _traceKind = '未知工具';

const AgentSkill _serverAlpha = AgentSkill(
    name: 'alpha-flow',
    description: '服务端下发的编排手册：先问齐、再一次总确认',
    whenToUse: '要把整条流程推进下去时',
    body: '',
    rank: 150,
    kind: 'orchestrator');

/// 真装配判词跑完存下来的**真卡片/真气泡**，只给下面的 `testWidgets` 定帧用。
List<ui.AgentStep> _ghostSteps = const [];
List<String> _ghostEntries = const [];
List<ui.AgentStep> _normalSteps = const [];

class _ScriptedTransport implements AgentTransport {
  _ScriptedTransport(this.replies);
  final List<AgentLlmReply> replies;
  int calls = 0;
  final requests = <AgentLlmRequest>[];

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest r) async {
    requests.add(r);
    final i = calls++;
    return i < replies.length ? replies[i] : replies.last;
  }

  /// 模型**最后一次**看见的全部内容（回填给它的东西都在这儿 —— 排障时"它被告诉了什么"的实物）。
  String get lastMessages =>
      requests.isEmpty ? '' : requests.last.messages.map((m) => m.content).join('\n');
}

AgentLlmReply _toolReply(String toolName, {required String id}) => AgentLlmReply(
      content: '',
      toolCalls: [AgentToolCallDto(id: id, name: toolName, argumentsJson: '{}')],
      finishReason: AgentFinishReason.toolCalls,
      usage: const AgentUsage(promptTokens: 100, completionTokens: 20),
    );

AgentLlmReply _textReply(String t) => AgentLlmReply(
      content: t,
      finishReason: AgentFinishReason.stop,
      usage: const AgentUsage(promptTokens: 120, completionTokens: 40),
    );

class _FakeMemory implements AgentMemoryStore {
  @override
  Future<List<AgentMemoryEntry>> load() async => const [];
  @override
  Future<MemoryWriteResult> write({
    required String key,
    required String value,
    String source = 'agent',
  }) async =>
      MemoryWriteResult(ok: true, key: key);
  @override
  Future<bool> remove(String key) async => true;
  @override
  bool get unreachable => false;
}

/// 真装配（模型回包与 HTTP 出口之外全是真的）。
class _Harness {
  _Harness({required List<String> toolNames, List<String> loadNames = const []})
      : transport = _ScriptedTransport([
          for (final (i, n) in toolNames.indexed) _toolReply(n, id: 'g$i'),
          for (final (i, n) in loadNames.indexed)
            AgentLlmReply(
              content: '',
              toolCalls: [
                AgentToolCallDto(
                    id: 'l$i', name: kLoadSkillToolName, argumentsJson: '{"name":"$n"}'),
              ],
              finishReason: AgentFinishReason.toolCalls,
              usage: const AgentUsage(promptTokens: 100, completionTokens: 20),
            ),
          _textReply('好，就按这个来。'),
        ]) {
    httpPath = <String>[];
    source = RemoteSkillSource(
      get: (path) async {
        httpPath.add(path);
        if (path == kSkillsCatalogPath) {
          return {
            'rank': 150,
            'skills': [
              {'name': _serverAlpha.name, 'description': _serverAlpha.description, 'rank': 150, 'kind': _serverAlpha.kind},
            ],
          };
        }
        if (path.startsWith(kSkillsBodyPathPrefix)) {
          final name = Uri.decodeComponent(path.substring(kSkillsBodyPathPrefix.length));
          if (name != _serverAlpha.name) throw Exception('没有这个技能：$name');
          return {'name': name, 'description': '', 'body': '第一步问齐，第二步一次总确认。', 'rank': 150, 'kind': 'method'};
        }
        throw Exception('这条路 App 不该打：$path');
      },
    );
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(maxStepsPerTurn: 8, maxWrapups: 0),
      builtinSkills: kBuiltinSkills,
      serverSkills: const [_serverAlpha],
      skillSource: source,
      memoryStore: _FakeMemory(),
      onEvent: (e) {
        engineEvents.add(e);
        if (!ctl.isClosed) ctl.add(e);
      },
    );
    final s = bootstrap.AgentBridgeSession(engine: engine, events: ctl.stream);
    session = s;
    vm = ui.AgentUiController(session: s);
  }

  final _ScriptedTransport transport;
  late final RemoteSkillSource source;
  late final List<String> httpPath;
  final engineEvents = <AgentEvent>[];
  final ctl = StreamController<AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  bootstrap.AgentBridgeSession? session;
  ui.AgentUiController? vm;

  Future<void> send([String text = '随便来一首']) async {
    await vm!.send(text);
    await pumpEventQueue();
  }

  /// 界面这一侧的**人话字段**：步骤卡标题/结果行、聊天气泡、顶部那一行、草稿。
  ///
  /// 刻意**不含 `AgentStep.id` 与 `AgentStep.toolName`**：未知工具那张卡的 id 是防腐层按
  /// `'gone:$toolName'` 造的（`agent_bootstrap.dart` 的 `AgentToolDeprecated` 那一档），
  /// 而 `toolName` / `manualName` 是 reducer 挑文案与判状态字用的内部键 —— 三个都与
  /// 「只当判据、永不上屏」是同一档待遇（§11.5，见 `ui/agent_view_model.dart` 的字段注释）。
  /// "上不上屏"由下面那条 `testWidgets` 定帧渲染判（那才是"屏上文本集合"的真凭据）；
  /// 这条只判"人话字段里没混进内部名"这条**源头**纪律。内部键本身由
  /// [internalKeys] 单独判（那边要求它们一个都不许带模型点的那个名字）。
  List<String> uiStrings() {
    final s = vm!.snapshot;
    final out = <String>[];
    for (final e in s.steps) {
      for (final v in <String?>[e.label, e.detail]) {
        if (v != null && v.isNotEmpty) out.add(v);
      }
    }
    out.addAll(s.entries.map((e) => e.text));
    out.add(s.activityLabel ?? '');
    out.add(s.draft?.content ?? '');
    return out;
  }

  /// 步骤卡上的**内部键**（永不上屏的那几个）—— 单独判：模型点的那个名字不许被停在任何键上。
  List<String> internalKeys() => [
        for (final e in vm!.snapshot.steps) ...[e.toolName, e.manualName ?? ''],
      ];

  Future<void> dispose() async {
    // ignore: invalid_use_of_visible_for_testing_member
    vm?.dispose();
    await session?.dispose();
    await ctl.close();
  }
}

// ---------------------------------------------------------------- trace 采集
// `agentStreamTrace` 是那条唯一留痕通道的去向（默认 `print('[MB-STREAM] …')`）。
// 换掉它就能拿到"日志里真念了什么"；每条判词都还原回去，不许污染别的文件。
final _traceSinks = <void Function()>[];

List<String> captureTrace() {
  final lines = <String>[];
  final outer = agentStreamTrace;
  agentStreamTrace = lines.add;
  _traceSinks.add(() => agentStreamTrace = outer);
  return lines;
}

/// 屏上出现的每一个字（Text 正文 + 语义节点）。
List<String> _screenTexts(WidgetTester tester) {
  final out = <String>[];
  for (final t in tester.widgetList<Text>(find.byType(Text))) {
    final s = t.data;
    if (s != null && s.isNotEmpty) out.add(s);
  }
  for (final e in tester.widgetList<Semantics>(find.byType(Semantics))) {
    final l = e.properties.label;
    if (l != null && l.isNotEmpty) out.add(l);
  }
  return out;
}

/// 定帧渲染整串步骤卡 + 聊天气泡（**只 `pump()`**，`pumpAndSettle` 会被进度动画挂死）。
Future<List<String>> _renderAll(
    WidgetTester tester, List<ui.AgentStep> steps, List<String> entries) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: Column(
          children: [
            for (final s in steps) AgentStepTile(step: s),
            for (final (i, t) in entries.indexed)
              AgentChatBubble(
                  entry: ui.AgentChatEntry(id: 'e$i', role: ui.AgentEntryRole.notice, text: t)),
          ],
        ),
      ),
    ),
  ));
  await tester.pump(const Duration(milliseconds: 50));
  return _screenTexts(tester);
}

void main() {
  tearDownAll(() {
    for (final restore in _traceSinks) {
      restore();
    }
    _traceSinks.clear();
  });

  // ══════════════════ ① 不在册的名字：日志念得出，屏上不许有它 ══════════════════

  test('真装配 · 模型点一个不在册的能力名：trace 念得出那个名字，界面那边一个字都不许有（①）', () async {
    final trace = captureTrace();
    final h = _Harness(toolNames: const [_ghost]);
    addTearDown(h.dispose);
    await h.send();

    // 先把**事实**抓走（屏上真念了什么、日志真念了什么），再判 —— 判词红了也不许把证据一起带走，
    // 否则下面那条定帧渲染只能报"前置没交卡"，看不出屏上到底念了什么。
    _ghostSteps = h.vm!.snapshot.steps;
    _ghostEntries = h.vm!.snapshot.entries.map((e) => e.text).toList();
    // 修复前/修复后的屏上文本对照就抓在这三个变量里（这条通道上的东西一个字都不该被"顺手优化"），
    // 由下面的 expect 的 reason 带出来 —— 测试不往 stdout 吐调试行，闸门输出必须是干净的。

    // 前置：这个名字**确实**不在册，而且引擎确实按"未知工具"那一档处理了（护栏③留痕）。
    expect(h.engine.registry.lookup(_ghost), isNull, reason: '前置：这个名字必须真不在册');
    expect(h.engineEvents.whereType<AgentToolDeprecated>().map((e) => e.toolName),
        contains(_ghost),
        reason: '前置：引擎真走了未知工具那一档（否则下面判的是别的东西）');
    expect(h.engine.guardrails.unknownToolNames, contains(_ghost),
        reason: '前置：护栏那边已经留了痕（今天全仓只有这一份，日志里没有）');

    // ① 判词本体（修复前红在这一条）：日志里必须念得出那个名字。
    final named = trace.where((l) => l.contains(_ghost)).toList();
    expect(named, isNotEmpty,
        reason: '模型点了「$_ghost」，`[MB-STREAM]` 里却只有 tools=0/tools=1 这种计数 —— '
            '排障全靠猜（真机 logcat `tmp/evidence/k40-0d96851/logcat-stream.log` 就是这现象）。'
            'trace 全文：$trace');
    expect(named.first, contains(_traceKind),
        reason: '这一行必须归到既有的「$_traceKind：…」那一档，别另起一路日志：${named.first}');

    // ④ 的前半：同一次 run 里可归因 —— 那一行得带得出能对上号的东西（调用 id / 步号）。
    expect(named.first, contains('g0'),
        reason: 'trace 那一行没带模型的调用 id，同一次 run 里几条同名日志就归不到一处：${named.first}');

    // ① 的后半：界面这一侧**一个字都不许多**。先判状态里的字符串（源头），
    // 再判屏上（定帧渲染另开一条，那才是"屏上文本集合"的判词）。
    // ⚠️ 这里刻意**不判 `AgentStep.id`**：未知工具那张卡的 id 是防腐层按 `'gone:$toolName'`
    // 造的（`agent_bootstrap.dart` 的 `AgentToolDeprecated` 那一档）—— id 是内部键，与
    // `AgentStep.toolName` 同一档待遇：只当判据、永不上屏（下面那条定帧渲染就是它的证明）。
    for (final s in h.uiStrings()) {
      expect(s, isNot(contains(_ghost)),
          reason: '内部名从防腐层/界面这条通道递出去了（屏上迟早念出来）：$s');
    }
    // 内部键也不许被它污染：`toolName` / `manualName` 是 reducer 挑文案与判状态字读的键，
    // 模型幻觉出来的名字停在上面，哪天多一条"按名字挑文案"的分支就上了屏。
    for (final k in h.internalKeys()) {
      expect(k, isNot(contains(_ghost)),
          reason: '模型点的名字被停进了步骤卡的内部键（今天不上屏，哪天就多一处会说谎的展示位）：$k');
    }
    // 屏上那两句人话必须还在（不许"为了不漏名字"把这张卡干脆不转发）。
    final step = h.vm!.snapshot.steps.where((s) => s.label == _screenHeadline).toList();
    expect(step, isNotEmpty,
        reason: '屏上那张卡整个没了 = 模型明明试过的事被抹掉：${h.uiStrings()}');
    expect(step.first.detail, _screenDetail,
        reason: '人话那行必须一字不变（判词③）：${step.first.detail}');
    _ghostSteps = h.vm!.snapshot.steps;
    _ghostEntries = h.vm!.snapshot.entries.map((e) => e.text).toList();
  });

  testWidgets('定帧渲染 · 未知工具那一屏：屏上文本集合里不含那个名字，两句人话逐字在（①③）',
      (tester) async {
    expect(_ghostSteps, isNotEmpty, reason: '前置：上面那条真装配判词没把卡交出来');
    final onScreen = await _renderAll(tester, _ghostSteps, _ghostEntries);
    expect(onScreen, isNotEmpty);
    for (final line in onScreen) {
      expect(line, isNot(contains(_ghost)),
          reason: '屏上念出了模型点的那个不在册的名字（§11.5 屏上零内部名）：$line');
    }
    // 判词③：修复前后逐字不变 —— 这两句是"人话那份"的唯一形状，不许被"顺手优化"。
    expect(onScreen.any((l) => l.contains(_screenHeadline)), isTrue,
        reason: '屏上必须还念得出「$_screenHeadline」：$onScreen');
    expect(onScreen.any((l) => l.contains(_screenDetail)), isTrue,
        reason: '屏上必须还念得出「$_screenDetail」：$onScreen');
    // 干净必须是"产生处就干净"，不是上屏前拿正则删出来的（老板死规矩）。
    final joined = onScreen.join('｜');
    expect(ui.agentHuman(joined), joined,
        reason: '这几行是靠上屏前删字才干净的：$joined');
  });

  // ══════════════════ ② 在册工具名的正常路径不许多出这种行 ══════════════════

  test('真装配 · 在册工具名的正常路径：trace 里不许新增这种行（②）', () async {
    final trace = captureTrace();
    final h = _Harness(toolNames: const [], loadNames: [_serverAlpha.name]);
    addTearDown(h.dispose);
    await h.send();

    // 前置：这一轮真跑了一次在册工具（`load_skill`），而且真取到了正文。
    expect(h.engineEvents.whereType<AgentToolStarted>().map((e) => e.toolName),
        contains(kLoadSkillToolName),
        reason: '前置：这一轮真调了一条在册能力');
    expect(h.httpPath.where((p) => p.startsWith(kSkillsBodyPathPrefix)), isNotEmpty,
        reason: '前置：正文那一跳真打了 GET');

    final kind = trace.where((l) => l.contains(_traceKind)).toList();
    expect(kind, isEmpty,
        reason: '在册能力的正常路径被刷进了日志：$kind —— 这条通道只在"模型点了不在册的名字"时说话');
    for (final s in h.uiStrings()) {
      expect(s, isNot(contains(kLoadSkillToolName)),
          reason: '在册能力的内部名同样不许上屏（§11.5）：$s');
    }
    _normalSteps = h.vm!.snapshot.steps;
  });

  testWidgets('定帧渲染 · 在册那一屏：屏上仍是点名那句人话，零个内部名', (tester) async {
    expect(_normalSteps, isNotEmpty, reason: '前置：上面那条判词没把卡交出来');
    final onScreen = await _renderAll(tester, _normalSteps, const []);
    for (final line in onScreen) {
      expect(line, isNot(contains(kLoadSkillToolName)), reason: '屏上念了工具名：$line');
      expect(line, isNot(contains(_serverAlpha.name)), reason: '屏上念了技能名：$line');
    }
    expect(onScreen.any((l) => l.contains('翻出一份服务端给的做法')), isTrue,
        reason: '在册那条的正常卡面不许被这次改动顺手改掉：$onScreen');
  });

  // ═════════════ ④ 同名多次：有条理地记，别把 trace 刷爆 ═════════════

  test('真装配 · 同一个不在册的名字连喊四次：trace 有条理，回填一次不少（④）', () async {
    final trace = captureTrace();
    final h = _Harness(toolNames: List.filled(4, _ghost));
    addTearDown(h.dispose);
    await h.send();

    // 前置：模型四次都真点了它，四次都被弃用并回填（一次都没执行）。
    expect(h.engineEvents.whereType<AgentToolDeprecated>(), hasLength(4),
        reason: '前置：四次都要有弃用留痕（"只在首次播报"是**屏上**的策略，不是回填的策略）');
    final backfills = RegExp(RegExp.escape('「$_ghost」')).allMatches(h.transport.lastMessages).length;
    expect(backfills, 4,
        reason: '每一次都要回填"没有这个能力"，模型才知道要换路子（不许为省日志把回填也省了）：'
            '实际 $backfills 次');

    final named = trace.where((l) => l.contains(_ghost)).toList();
    expect(named.length, greaterThan(0), reason: '至少得念得出一次名字，否则排障还是靠猜：$trace');
    expect(named.length, lessThanOrEqualTo(2),
        reason: '同一个名字在一个 run 里被念了 ${named.length} 行 —— 刷屏的日志等于没有日志：$named');
    // 可归因：那一行里要能看出"这是第几次点名 / 在第几步"，同一 run 里才归得到一处。
    expect(named.first, matches(RegExp(r'(第\s*\d+\s*次|步\s*\d+)')),
        reason: 'trace 那一行没有次数/步号，同一次 run 里对不上号：${named.first}');
  });

  test('真装配 · 两个不同的不在册名字 ⇒ 各自一行（一个名字一个事实，不许并成一句糊掉）', () async {
    final trace = captureTrace();
    const other = 'beat-maker';
    final h = _Harness(toolNames: const [_ghost, other]);
    addTearDown(h.dispose);
    await h.send();

    expect(h.engine.guardrails.unknownToolNames, containsAll(<String>[_ghost, other]),
        reason: '前置：两个名字都留了痕');
    expect(trace.any((l) => l.contains(_ghost)), isTrue, reason: '第一个名字没进日志：$trace');
    expect(trace.any((l) => l.contains(other)), isTrue, reason: '第二个名字没进日志：$trace');
    for (final s in h.uiStrings()) {
      expect(s, isNot(contains(other)), reason: '第二个名字递到界面这条通道了：$s');
    }
  });

  test('反向 · 这条改动不许往屏上递名字：护栏那份审计仍是唯一带着名字的产物', () async {
    final h = _Harness(toolNames: const [_ghost]);
    addTearDown(h.dispose);
    await h.send();

    // 审计那份（`AgentRunResult.deprecatedTools`）照旧带着名字 —— 别为了让屏上干净把它删了。
    final res = await h.engine.ask(
        sessionId: 'audit-scope', userText: '再来一首', history: const [], turnIndex: 1);
    expect(res.deprecatedTools, contains(_ghost),
        reason: '审计那份是查事故的凭据（`agent_runner.dart` 的 `deprecatedTools`），'
            '这一轮只加日志，一个字都不许从它身上少：${res.deprecatedTools}');
    // 屏上（事件流里引擎写死的那句人话）与状态里一切字符串都不含它 —— 上面已判，这里补一条
    // **引擎事件本身**不许把名字搬给界面（`AgentToolDeprecated.toolName` 上屏前必须被丢掉）。
    for (final e in h.engineEvents.whereType<AgentToolDeprecated>()) {
      expect(e.userLabel, isNot(contains(_ghost)),
          reason: '引擎那条事件的 `userLabel` 是要上屏的，名字混进去就是第二次说谎：${e.userLabel}');
    }
  });
}
