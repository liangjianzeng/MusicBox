// 「翻手册」那张卡的**三处展示位必须同源**：卡面（新取 / 已翻过）、屏上「（第 N 份）」那个号、
// 右侧那几个状态字 —— 三处都只许认**工具自己交出的那两份事实**
// （`ToolResult.data['deduped']` / `data['remote']`，`tools/load_skill_tool.dart:124` 与 `:151`），
// 引擎那份「台账长度没变 = 去重命中」的长度推断（`engine/agent_runner.dart` 的
// `deduped = now.length == skillsBefore`）今天降级成**兜底**：只在工具没交事实时才用，
// 而且用了必须能在 `[MB-STREAM]` 里看出来（2026-12-02，lead 拍板；上一轮我判它"结论一致、
// 改动无收益"，被 K40 实测推翻）。
//
// 真机那一帧（K40，`tmp/evidence/k40-*`）：卡念「翻出一份服务端给的做法**（第 2 份）**」+ 灰点
// 右侧**无状态字**。对着 `load_skill_tool.dart:120-124 / 148-151` 念这三样，只有一种事实组合
// 说得出这句话：**`deduped=false` 且 `remote=false`** —— 正文这一趟没出网（`skillTextOutcome`
// 第①支：下发那份上一次取回后已回填进目录集，`skills/skill_provider.dart:192-195`），
// 而台账此刻并**没**把这份认成"本会话已装载"（作用域换了：服务端建完会话后端侧才回传
// `session_id`，`agent_bootstrap.dart:728` 存下、下一回合才带上 ⇒ 台账按新作用域从头数）。
// 三处里"右侧无状态字"走的是**工具那份** `remote`，而"卡面 + 份数"走的是**引擎那份猜测** ——
// 同一趟，一半按工具说、一半按猜测说，这就是"一半像去重一半像新取"的病根。
//
// 判词纪律（§6.3）：跑**真装配**（真 `buildAgentEngine` + 真 `SkillProvider` + 真
// `RemoteSkillSource` 走假 HTTP 出口 + 真 `AgentBridgeSession` + 真 `AgentUiController`），
// 只把「模型回包」与「HTTP 出口」换成假的。
//  · **回合**跑在真时钟 `test()` 里，收口 `pumpEventQueue()`；**渲染**跑 `testWidgets` +
//    `tester.pump()` **定帧**（`pumpEventQueue()` 放进 `testWidgets` 会挂死，前人踩过）；
//  · 比的是我们自己的常量与"屏上字符串集合"，**不断模型生成的字面串**。
//  · 唯一一处非真装配：要判"两份事实不一致时引擎认哪一份"，就得能把工具那份事实摆成与台账长度
//    相反的形状 —— 那里把 `load_skill` 换成一份**只回事实、不动台账**的桩（`_stubLoadSkill`）。
//    桩那份 `data` 的形状与字面**逐字照抄真工具那两行**，并且有一条判词（J2）用真工具 + 真技能层
//    + 假 HTTP 证明那两份事实确实是真工具交出来的 —— 桩不是编的，是拿真工具的嘴说话。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_memory.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_tool.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/skills/skill_provider.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart' show AgentStepTile;
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// 白名单**借**那一侧的原件，不在这里另抄一份（那条判词的 diff 必须是 0）。
import 'agent_layout_compact_test.dart' show kAllowedStatusWords;

/// 下发两份（`body` 恒空：目录不带正文，V35-⑧⑨）。名字刻意都不在内置点名表里 ——
/// 它们走的正是真机上 `create-pipeline` 那一档"认不出名字、卡面只念得来路"的卡。
const AgentSkill _alpha = AgentSkill(
    name: 'alpha-flow',
    description: '服务端下发的编排手册：先问齐、再一次总确认',
    whenToUse: '要把整条流程推进下去时',
    body: '',
    rank: 150,
    kind: 'orchestrator');
const AgentSkill _beta = AgentSkill(
    name: 'beta-method',
    description: '服务端下发的方法册：情绪词落到参数',
    whenToUse: '用户只说了个情绪词时',
    body: '',
    rank: 150,
    kind: 'method');

/// 卡面那四句的唯一真源在 `ui/agent_view_model.dart`（私有常量）；这里**照字面抄一份**当判据 ——
/// 判"卡面走哪一套"必须钉字面，不能拿产出它的函数自己证明自己（那等于没判）。
const String _freshLabel = '翻出一份服务端给的做法';
const String _dedupLabel = '这份服务端给的做法刚才已翻过';
const String _freshDetail = '这份做法没带给人看的名字，按它写的步骤往下做';
const String _dedupDetail = '这一趟没取新东西，照上文那份做';

/// 兜底那一行的日志字面（`engine/agent_runner.dart`）—— 只进 `[MB-STREAM]`，永不上屏。
const String _fallbackTraceKind = '手册留痕兜底';

/// 定帧渲染用的真卡片（不可变数据，不是第二份判据）。
final Map<String, List<ui.AgentStep>> _captured = <String, List<ui.AgentStep>>{};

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

  /// 最后一次请求里真出现过的 `<skill name="X">` 名字集 = 真进了模型上下文的那些手册。
  Set<String> get injectedSkillNames {
    if (requests.isEmpty) return const {};
    final joined = StringBuffer();
    for (final m in requests.last.messages) {
      joined.write('${m.content}\n');
    }
    final out = <String>{};
    for (final m in RegExp(r'<skill name="([^"]+)"').allMatches(joined.toString())) {
      out.add(m.group(1)!);
    }
    return out;
  }
}

AgentLlmReply _loadReply(List<String> names, {required String idPrefix, String? sessionId}) =>
    AgentLlmReply(
      content: '',
      toolCalls: [
        for (final (i, n) in names.indexed)
          AgentToolCallDto(
              id: '$idPrefix-$i', name: kLoadSkillToolName, argumentsJson: '{"name":"$n"}'),
      ],
      finishReason: AgentFinishReason.toolCalls,
      usage: const AgentUsage(promptTokens: 100, completionTokens: 20),
      sessionId: sessionId,
    );

AgentLlmReply _textReply(String t, {String? sessionId}) => AgentLlmReply(
      content: t,
      finishReason: AgentFinishReason.stop,
      usage: const AgentUsage(promptTokens: 120, completionTokens: 40),
      sessionId: sessionId,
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

/// 把 `load_skill` 换成一份"只回事实、不动台账"的桩，用来把**工具那份事实**摆成与台账长度相反的
/// 形状（这才是"两份事实不一致"的现场）。`data` 的键与值照抄真工具 `:124` / `:151`。
///
/// [marksLedger] 用来造反方向那一档：工具说"这趟是去重命中"，台账长度却动了 ——
/// 引擎那份猜测与工具那份事实**双向**都可能不一致，只修一个方向等于没修。
AgentTool _stubLoadSkill({
  required Map<String, dynamic> facts,
  SkillLoadLedger? ledger,
  bool marksLedger = false,
  List<AgentToolResult>? results,
}) {
  return AgentTool(
    name: kLoadSkillToolName,
    activityLabel: kLoadSkillActivityLabel,
    rank: 900, // 高过真工具（120），`registry.replace` 才认后来者。
    kind: AgentToolKind.readOnly,
    description: '桩：把工具那份事实原样交出去（形状照抄 tools/load_skill_tool.dart:124/:151）。',
    parameters: const {
      'type': 'object',
      'properties': {
        'name': {'type': 'string', 'description': '技能名（必须来自 <available_skills> 目录）'},
      },
      'required': ['name'],
    },
    execute: (ctx) async {
      final name = ctx.stringArg('name');
      if (marksLedger) ledger?.markLoaded(AgentToolCallContext.scopeKeyOf(ctx.sessionId), name);
      final r = AgentToolResult(
        content: '<skill name="$name" kind="method">\n桩给的步骤正文（$name）。\n</skill>',
        data: {'name': name, ...facts},
      );
      results?.add(r);
      return r;
    },
  );
}

/// 真装配：真引擎 + 真技能层 + 真下发源 + 真防腐层 + 真控制器（只有模型回包与 HTTP 出口是假的）。
class _Harness {
  _Harness({
    required List<List<String>> trips,
    List<List<String>> secondSendTrips = const [],
    String? sessionIdAfterFirstTurn,
    AgentTool Function(_Harness h)? stub,
    List<AgentSkill> serverSkills = const [_alpha, _beta],
  })  : transport = _ScriptedTransport([
          for (final (i, t) in trips.indexed) _loadReply(t, idPrefix: 'c$i'),
          _textReply('好，就按这个来。', sessionId: sessionIdAfterFirstTurn),
          for (final (i, t) in secondSendTrips.indexed) _loadReply(t, idPrefix: 'd$i'),
          if (secondSendTrips.isNotEmpty) _textReply('这一版先这样。'),
        ]),
        _serverSkills = serverSkills {
    httpPath = <String>[];
    source = RemoteSkillSource(
      get: (path) async {
        httpPath.add(path);
        if (path == kSkillsCatalogPath) {
          return {
            'rank': 150,
            'skills': [
              for (final s in _serverSkills)
                {'name': s.name, 'description': s.description, 'rank': 150, 'kind': s.kind},
            ],
          };
        }
        if (path.startsWith(kSkillsBodyPathPrefix)) {
          final name = Uri.decodeComponent(path.substring(kSkillsBodyPathPrefix.length));
          if (!_serverSkills.any((s) => s.name == name) &&
              !kBuiltinSkills.any((s) => s.name == name)) {
            throw Exception('没有这个技能：$name');
          }
          return {
            'name': name,
            'description': '',
            'body': '这一份的步骤正文（$name）：第一步问齐，第二步一次总确认。',
            'rank': 150,
            'kind': 'method',
          };
        }
        throw Exception('这条路 App 不该打：$path');
      },
    );
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(maxStepsPerTurn: 8, maxWrapups: 0),
      builtinSkills: kBuiltinSkills,
      serverSkills: _serverSkills,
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
    if (stub != null) engine.registry.replace(stub(this));
  }

  final List<AgentSkill> _serverSkills;
  final _ScriptedTransport transport;
  late final RemoteSkillSource source;
  late final List<String> httpPath;
  final engineEvents = <AgentEvent>[];
  final ctl = StreamController<AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  bootstrap.AgentBridgeSession? session;
  ui.AgentUiController? vm;

  /// 正文那一跳真打了几次（"这一趟出过网"的可数凭据）。
  int get bodyFetches => httpPath.where((p) => p.startsWith(kSkillsBodyPathPrefix)).length;

  Future<void> send([String text = '随便来一首']) async {
    await vm!.send(text);
    await pumpEventQueue();
  }

  /// 步骤流里所有"翻手册"的卡（按出现顺序）。
  List<ui.AgentStep> get manualSteps =>
      vm!.snapshot.steps.where((s) => s.toolName == kLoadSkillToolName).toList();

  List<String> get manualLabels => manualSteps.map((s) => s.label).toList();

  List<String> get notices => vm!.snapshot.entries
      .where((e) => e.role == ui.AgentEntryRole.notice)
      .map((e) => e.text)
      .toList();

  Future<void> dispose() async {
    // ignore: invalid_use_of_visible_for_testing_member
    vm?.dispose();
    await session?.dispose();
    await ctl.close();
  }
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

Future<List<String>> _renderSteps(WidgetTester tester, List<ui.AgentStep> steps) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: Column(children: [for (final s in steps) AgentStepTile(step: s)]),
      ),
    ),
  ));
  await tester.pump(const Duration(milliseconds: 50));
  return _screenTexts(tester);
}

/// 换掉全局 trace 通道，收回这一轮念出来的所有行（`agent_transport.dart:50` 那个全局函数）。
List<String> captureTrace() {
  final lines = <String>[];
  final outer = agentStreamTrace;
  agentStreamTrace = (msg) => lines.add(msg);
  addTearDown(() => agentStreamTrace = outer);
  return lines;
}

/// 三处同源的总判据：一张"翻手册"的卡，卡面 / 序号 / 状态字必须都由**工具那两份事实**说得出。
///
/// 说穿了是一条很朴素的等价：`deduped` 与 `AgentStep.manualFetched` 必须互为反面（占号资格 =
/// 真取到正文 = 卡面走"翻出一份…"那一套），状态字必须只由 `remote` 点档。
/// 这里把它写成"给一张卡 + 工具那两份事实，三处一起核"，任何一处跟着别的来源走就红。
void _expectThreePlacesAgree(
  ui.AgentStep step, {
  required bool deduped,
  required bool remote,
  required String scenario,
}) {
  final truth = agentManualStepTruth(remoteFetched: remote, source: AgentSkillSource.server);
  final wordsOnCard = step.label + (step.detail ?? '');
  expect(
    deduped,
    isNot(step.manualFetched),
    reason: '[$scenario] 卡面说「${step.label}」是${deduped ? "已翻过" : "新取"}那一套，'
        '占号资格（manualFetched=${step.manualFetched}）却跟着别的来源走 —— '
        '同一趟一半像去重一半像新取：$wordsOnCard',
  );
  if (deduped) {
    expect(step.label, startsWith(_dedupLabel),
        reason: '[$scenario] 工具说这一趟是去重命中（没取新东西），卡面却不念「$_dedupLabel」：'
            '${step.label}');
    expect(step.detail, _dedupDetail, reason: '[$scenario] 去重那一档的结果行被换了：${step.detail}');
    expect(step.manualFetched, isFalse,
        reason: '[$scenario] 去重命中那一趟一个字节都没新取，不许占号：ordinal=${step.manualOrdinal}');
  } else {
    expect(step.label, startsWith(_freshLabel),
        reason: '[$scenario] 工具说这一趟真把正文取回来了（deduped=false），卡面却念成「已翻过」那一套：'
            '${step.label} —— 屏上于是把"真取到过正文的一份"藏掉了');
    expect(step.detail, _freshDetail, reason: '[$scenario] 新取那一档的结果行被换了：${step.detail}');
    expect(step.manualFetched, isTrue,
        reason: '[$scenario] 正文真进了模型上下文却不占号，份数就少算一份：${step.label}');
  }
  expect(step.truth, truth,
      reason: '[$scenario] 右侧那几个字必须只由工具那份 remote（=$remote）点档：'
          '期望 ${agentStepTruthLabel(truth)}（${truth.name}），实点 ${step.truth.name}'
          '「${agentStepTruthLabel(step.truth)}」');
  final word = agentStepTruthLabel(step.truth);
  if (word.isNotEmpty) {
    // 空串 = `AgentStepTruth.none` 那一档（灰点，不给状态字）—— 它本来就不在六档名单里，
    // "宁可不给状态字，也不编一个办好了"是既有语义（`ui/agent_step_tile.dart:281-283`）。
    expect(kAllowedStatusWords, contains(word),
        reason: '[$scenario] 状态字冒出白名单以外的字：「$word」');
  }
}

void main() {
  // ═══════════════ 真装配 · 真机那一帧（端到端，真工具真技能层，只假模型回包与 HTTP） ═══════════════

  test('真装配 · 真机那一帧：换作用域后重翻同一份 ⇒ 卡面新取 + 复用原号 + 右侧无状态字（三处同源）',
      () async {
    // 形状照真机：第一个回合真取了两份（各占 1、2 号），第二个回合服务端已建完会话、
    // 端侧带着 `session_id` 开口 ⇒ 台账按新作用域从头数 ⇒ 同一份再翻一次时工具交出
    // `deduped=false`（它真走了一遍装载）且 `remote=false`（正文命中了目录集里回填的那份，没出网）。
    final trace = captureTrace();
    final h = _Harness(
      trips: const [
        ['alpha-flow'],
        ['beta-method'],
      ],
      secondSendTrips: const [
        ['beta-method'],
      ],
      sessionIdAfterFirstTurn: 'sess-77',
    );
    addTearDown(h.dispose);
    await h.send();
    await h.send('再来一版');

    // 前置（真凭据，不是推断）：正文那一跳只打了 **2** 次 —— 第二次翻 beta 没再打 GET，
    // 所以那一趟的 `remote` 必须是 false；而台账（新作用域）没认它 ⇒ 工具那份 `deduped` 是 false。
    expect(h.bodyFetches, 2, reason: '前置：beta 第二趟该命中目录集里回填的正文，不该再打 GET');
    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded, hasLength(3), reason: '前置：三趟装载都留了痕：${loaded.map((e) => e.skillName)}');
    final third = loaded.last;
    expect(third.skillName, 'beta-method');
    expect(third.deduped, isFalse, reason: '前置：那一趟工具说没去重（真走了一遍装载）');
    expect(third.remote, isFalse, reason: '前置：那一趟一个字没出网');
    expect(h.transport.injectedSkillNames, {'alpha-flow', 'beta-method'},
        reason: '前置：真进过上下文的还是这两份（同一份进两次也还是一份）');

    final steps = h.manualSteps;
    _captured['deviceFrame'] = steps; // 先抓证据再判
    expect(steps, hasLength(3), reason: '前置：三张卡都在步骤流里：${h.manualLabels}');
    _expectThreePlacesAgree(steps[0], deduped: false, remote: true, scenario: '第一份');
    _expectThreePlacesAgree(steps[1], deduped: false, remote: true, scenario: '第二份');
    _expectThreePlacesAgree(steps[2], deduped: false, remote: false, scenario: '真机那一帧');
    // 真机那帧屏上念的是「（第 2 份）」—— 号是**复用**那份原来的号，不是又数出一张新份。
    expect(steps[2].manualName, 'beta-method');
    expect(steps[2].manualOrdinal, 2,
        reason: '同一份手册只许有那一个号（复用），不许数出「第 3 份」：${h.manualLabels}');
    expect(steps[2].label, '$_freshLabel（第 2 份）', reason: '真机那一帧的卡面逐字');
    expect(steps[2].truth, AgentStepTruth.none,
        reason: '这一趟没出网、正文又不是 APK 里带着的 ⇒ 宁可不给状态字（灰点），'
            '既不演「服务器已回话」也不念「本机自带」');
    // 正常路径不许刷兜底日志（工具交了两份事实，用不着猜）。
    expect(trace.where((l) => l.contains(_fallbackTraceKind)), isEmpty,
        reason: '工具把事实交齐了还走兜底，等于把猜测重新端上桌：$trace');
  });

  // ═══════════════ 真工具那份事实的契约（桩不是编的） ═══════════════

  test('真工具契约 · data[deduped]/data[remote] 确实是 load_skill 交出来的两份事实（桩照抄的就是它）',
      () async {
    final h = _Harness(trips: const []);
    addTearDown(h.dispose);
    final tool = buildLoadSkillTool(skills: h.engine.skills, ledger: h.engine.ledger);
    const ctx = AgentToolCallContext(
        sessionId: 'sess-contract', turnIndex: 0, callId: 'x0', args: {'name': 'alpha-flow'});

    final first = await tool.execute(ctx);
    expect(first.isError, isFalse, reason: '前置：第一趟真取到了正文：${first.content}');
    expect(first.data, {'name': 'alpha-flow', 'deduped': false, 'remote': true},
        reason: '第一趟：真打了 GET ⇒ 工具该交出 deduped=false / remote=true'
            '（`tools/load_skill_tool.dart:151`）：${first.data}');

    final second = await tool.execute(ctx);
    expect(second.data, {'name': 'alpha-flow', 'deduped': true, 'remote': false},
        reason: '同会话第二趟：台账命中那一支（`tools/load_skill_tool.dart:124`）该交出 '
            'deduped=true / remote=false —— 引擎要采信的就是这份，别拿长度推断替它说话：${second.data}');
    expect(second.content, contains(kAlreadyLoadedHint), reason: '去重那一趟只回摘要，不许再灌全文');
  });

  // ═══════════════ 两份事实不一致时，引擎必须认工具那一份（先红后修） ═══════════════

  test('桩 · 工具说没去重而出过网、台账长度却没动 ⇒ 三处必须跟着工具走（不许一半像去重）', () async {
    final stubFacts = <AgentToolResult>[];
    // 这是"三处不同源"最刺眼的一档：修复前引擎按长度推断判成去重命中 ⇒ 卡面念「刚才已翻过」
    // （一句"这趟什么都没取"）而右侧念「服务器已回话」（一句"这趟真出过网"）—— 同一张卡自己打自己。
    final h = _Harness(
      trips: const [
        ['alpha-flow'],
      ],
      stub: (self) => _stubLoadSkill(
          facts: const {'deduped': false, 'remote': true},
          results: stubFacts,
        ),
    );
    addTearDown(h.dispose);
    await h.send();

    final steps = h.manualSteps;
    expect(steps, hasLength(1), reason: '前置：那张卡该在步骤流里：${h.manualLabels}');
    expect(h.engine.ledger.loadedIn('session:pending'), isEmpty,
        reason: '前置：桩没动台账 ⇒ 引擎那份长度推断此刻必然得出"去重命中"（这才是本轮要判的形状）');
    // 前置（输入侧真凭据）：桩**确实**把这两份事实交上来了 —— 与真工具 `:151` 那一行同形状。
    expect(stubFacts.single.data, {'name': 'alpha-flow', 'deduped': false, 'remote': true},
        reason: '前置：工具那份事实没交上来，这一条判的就不是"两份事实不一致"了');
    // 判词：引擎发出去的那条事件必须带的是**工具那份**，不许是台账长度猜的。
    final e = h.engineEvents.whereType<AgentSkillLoaded>().single;
    expect(e.deduped, isFalse,
        reason: '工具说这一趟真取了正文（deduped=false），引擎却把台账长度猜的"去重命中"发了出去 —— '
            '卡面与份数接下来就都跟着猜走：deduped=${e.deduped}');
    expect(e.remote, isTrue, reason: '工具那份 remote 不许在搬运路上丢：${e.remote}');

    _expectThreePlacesAgree(steps.first, deduped: false, remote: true, scenario: '工具说没去重');
    expect(steps.first.manualOrdinal, isNotNull,
        reason: '真取到正文就得占号（屏上「第 N 份」的 N 由它来），否则份数少算一份：${steps.first.label}');
    expect(h.transport.injectedSkillNames, {'alpha-flow'}, reason: '正文确实进了模型上下文');
  });

  test('桩 · 真机那一形状（deduped=false 且 remote=false）+ 台账没动 ⇒ 三处一致（不占号就是少算一份）',
      () async {
    final stubFacts = <AgentToolResult>[];
    final h = _Harness(
      trips: const [
        ['beta-method'],
      ],
      stub: (self) => _stubLoadSkill(
            facts: const {'deduped': false, 'remote': false}, results: stubFacts),
    );
    addTearDown(h.dispose);
    await h.send();

    final steps = h.manualSteps;
    _captured['stubFrame'] = steps; // 先抓证据再判（判词红了也不许把卡片一起带走）
    expect(steps, hasLength(1), reason: '前置：那张卡该在步骤流里：${h.manualLabels}');
    expect(stubFacts.single.data, {'name': 'beta-method', 'deduped': false, 'remote': false},
        reason: '前置：这就是 K40 那一帧的事实组合（正文没出网、台账也没认成已装载），'
            '桩得先把它交出来：${stubFacts.single.data}');
    final e = h.engineEvents.whereType<AgentSkillLoaded>().single;
    expect(e.deduped, isFalse,
        reason: '真机那一帧的事实是 deduped=false，引擎发出去的却是台账长度猜的那份：${e.deduped}');
    expect(e.remote, isFalse, reason: '工具那份 remote 不许在搬运路上丢：${e.remote}');
    _expectThreePlacesAgree(steps.first, deduped: false, remote: false, scenario: '真机形状（桩）');
    expect(steps.first.truth, AgentStepTruth.none, reason: '真机那帧右侧是灰点，不给状态字');
  });

  test('桩 · 反方向：工具说是去重命中、台账长度却动了 ⇒ 三处必须跟着工具走（不许一半像新取）', () async {
    // 只修一个方向等于没修：长度推断说"台账长了 = 真取到"，工具却说这趟什么都没取。
    // 修复前 ⇒ 卡面念「翻出一份服务端给的做法」+ 占号（凭空多出一份没取到正文的手册）。
    late _Harness h;
    final stubFacts = <AgentToolResult>[];
    final ledgerBox = <SkillLoadLedger>[];
    h = _Harness(
      trips: const [
        ['alpha-flow'],
      ],
      stub: (self) {
        ledgerBox.add(self.engine.ledger);
        return _stubLoadSkill(
          facts: const {'deduped': true, 'remote': false},
          ledger: self.engine.ledger,
          marksLedger: true,
          results: stubFacts,
        );
      },
    );
    addTearDown(h.dispose);
    await h.send();

    final steps = h.manualSteps;
    expect(steps, hasLength(1), reason: '前置：那张卡该在步骤流里：${h.manualLabels}');
    expect(ledgerBox.single.loadedIn('session:pending'), isNotEmpty,
        reason: '前置：台账确实长了 ⇒ 引擎那份长度推断此刻会判成"真取到"（要判的就是它别抢话）');
    expect(stubFacts.single.data, {'name': 'alpha-flow', 'deduped': true, 'remote': false},
        reason: '前置：工具那份事实没交上来');
    final e = h.engineEvents.whereType<AgentSkillLoaded>().single;
    expect(e.deduped, isTrue,
        reason: '工具说这一趟什么都没取（去重命中），引擎却按"台账长了"把它发成了真取到 —— '
            '卡面于是念「翻出一份…」、还凭空占一个号：deduped=${e.deduped}');

    _expectThreePlacesAgree(steps.first, deduped: true, remote: false, scenario: '工具说是去重');
    expect(steps.first.manualOrdinal, isNull,
        reason: '工具说这一趟什么都没取，不许占号（占号=给用户多出一份没进过上下文的手册）：'
            '${steps.first.label}');
    expect(h.transport.injectedSkillNames, {'alpha-flow'}, reason: '桩给的正文确实回填给了模型');
  });

  // ═══════════════ 兜底那一档：可以猜，但必须看得见在猜 ═══════════════

  test('桩 · 工具没交事实 ⇒ 才许用长度兜底，且 `[MB-STREAM]` 里必须看得出来在兜底', () async {
    final trace = captureTrace();
    final h = _Harness(
      trips: const [
        ['alpha-flow'],
      ],
      // 只交 name，不交 deduped / remote（= 一个没交事实的工具，兜底那一档的唯一入口）。
      stub: (self) => _stubLoadSkill(facts: const {}),
    );
    addTearDown(h.dispose);
    await h.send();

    final steps = h.manualSteps;
    expect(steps, hasLength(1), reason: '前置：那张卡该在步骤流里：${h.manualLabels}');
    // 兜底的结果本身：桩没动台账 ⇒ 长度没变 ⇒ 按"去重命中"那一套（老语义，别偷偷改判据）。
    _expectThreePlacesAgree(steps.first, deduped: true, remote: false, scenario: '长度兜底');

    final lines = trace.where((l) => l.contains(_fallbackTraceKind)).toList();
    expect(lines, isNotEmpty,
        reason: '工具没交事实时引擎在猜，而猜是**看不见的** —— 排障时只会看到一张"已翻过"的卡，'
            '没有任何一行日志说"这是长度推断出来的，不是工具给的"。兜底必须留痕。trace：$trace');
    expect(lines.single, contains('alpha-flow'),
        reason: '兜底那一行得说清是哪一份手册在兜底，否则同一次 run 里几条归不到一处：${lines.single}');
    expect(lines.single, contains('deduped'),
        reason: '兜底那一行要念得出兜底出来的结论：${lines.single}');
    // 只进日志，不上屏。
    for (final s in steps) {
      for (final v in <String?>[s.label, s.detail]) {
        expect(v ?? '', isNot(contains(_fallbackTraceKind)),
            reason: '兜底审计递到界面了（§11.5）：$v');
      }
    }
    for (final n in h.notices) {
      expect(n, isNot(contains(_fallbackTraceKind)), reason: '兜底审计上了屏：$n');
    }
  });

  // ═════════════════════ 定帧渲染：屏上真念得出 / 念不出这些字 ═════════════════════

  testWidgets('定帧渲染 · 真机那一屏：卡面念得出「翻出一份…（第 2 份）」，右侧灰点无状态字，零内部名',
      (tester) async {
    final steps = _captured['deviceFrame'];
    expect(steps, isNotNull, reason: '前置：上面那条真装配判词没把卡交出来');
    final onScreen = await _renderSteps(tester, steps!);
    final joined = onScreen.join('\n');
    expect(joined, contains('$_freshLabel（第 2 份）'), reason: '屏上没念出真机那帧的卡面：$onScreen');
    expect(joined, contains('服务器已回话'), reason: '真出过网的那两张该念这句：$onScreen');
    for (final bad in ['alpha-flow', 'beta-method', kLoadSkillToolName, _fallbackTraceKind]) {
      for (final l in onScreen) {
        expect(l, isNot(contains(bad)), reason: '屏上念了内部名/审计字面「$bad」：$l');
      }
    }
    // 屏上那几行过一遍 `agentHuman` 必须一字不变（干净是产生处就干净，不是洗出来的）。
    expect(ui.agentHuman(joined), joined, reason: '屏上文本靠洗字才干净（禁词表在替产生处擦屁股）');

    // 真机那一趟那张卡**单独**定帧：屏上一个状态字都不许有（灰点）。整屏一起渲染时
    // 「服务器已回话」是前两张念的，分不出是谁念的 —— 单独摆一张才是"灰点"的真凭据。
    final alone = await _renderSteps(tester, [steps.last]);
    for (final w in kAllowedStatusWords) {
      for (final l in alone) {
        expect(l, isNot(contains(w)),
            reason: '这一趟没出网、正文也不是 APK 里带着的 ⇒ 该是灰点，屏上却念了「$w」：$alone');
      }
    }
  });

  testWidgets('定帧渲染 · 桩那一屏（deduped=false 且 remote=false）：念新取那一套、占号、无状态字',
      (tester) async {
    final steps = _captured['stubFrame'];
    expect(steps, isNotNull, reason: '前置：上面那条判词没把卡交出来');
    final onScreen = await _renderSteps(tester, steps!);
    final joined = onScreen.join('\n');
    expect(joined, contains(_freshLabel), reason: '卡面没走"新取"那一套：$onScreen');
    expect(joined, isNot(contains('已翻过')), reason: '屏上把真取到正文的一趟说成了"已翻过"：$onScreen');
    for (final l in onScreen) {
      expect(l, isNot(contains('本机自带')), reason: '这一趟没出网、正文也不是 APK 里带的：$l');
    }
  });
}
