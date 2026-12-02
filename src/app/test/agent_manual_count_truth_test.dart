// 「（第 N 份）」这个数，只许数**真拿到正文、真进了模型上下文**的那些手册
// （2026-12-02，lead 拍板。真机 K40 帧 `tmp/evidence/k40-0d96851/crops/I1-2.png`：
//  屏上念「这份服务端给的做法刚才已翻过（第 3 份）」，而那一轮**真取到正文的手册只有两份** ——
//  第三份正是同一屏上 `body` 为空、右侧念「没办成」的那张 `create-pipeline`（`crops/F4-1.png`：
//  「那份服务端给的做法：正文这次没取到，这一趟先按现有信息继续。」）。
//  于是屏上给用户数了一个**不存在的东西**：一份根本没拿到正文、当场降级的手册被算成了
//  「已就范的一份做法」，后面再翻同一份时份数继续往上爬。
//
// 规矩（本文件逐条钉住，一条判词对应一条）：
//  ① 一次降级趟（正文取用失败 / 取回空）⇒ **不占号，也不许把后面的号顶上去**。
//     构造：先一次 body 空、再两次成功 ⇒ 成功那两张占 1、2（屏上「第 2 份」），降级那张无序号。
//  ② 同一份**先失败后成功** ⇒ 只占**一个**号（不许失败占一次、成功再占一次）。
//  ③ 去重命中那一趟（连正文都没去取，只回一行摘要）⇒ **不许新占一个号**；
//     「刚才已翻过」只许说给**真翻到过**（正文进过上下文）的那一份。
//  ④ 同一条模型回复里并排喊同一份两次（`load_skill` 是 concurrencySafe ⇒ 同批 `Future.wait`）：
//     一份手册只许有**一个**号 ⇒ 屏上连「第 2 份」都不许出现（两趟都真打了 GET 也一样，
//     进上下文的是同一份正文；号码按名字分配，不按趟次）。
//  ⑤ 从没成功过的名字第二次装载 ⇒ 不许念「刚才已翻过」，要念「这一趟还是没取到」那一族**既有**话。
//     **不新造第七档状态字**：`AgentStepTruth` 与 `kAllowedStatusWords` 一个字都不许动（末条闸门判它）。
//
// 判据的**真凭据**（谁占号、谁不占号，不靠名字猜、也不靠"屏上有几张卡"数）：
//  · 「这一趟真拿到正文」= 工具真把 `<skill name="…">` 正文回填给了模型 —— 本文件直接数
//    **模型最后一次看见的那份 messages**（`_ScriptedTransport` 把每次 `complete()` 收到的
//    `AgentLlmRequest` 原样记下来）里 `<skill name="…"` 的**去重名字数**。那是"进了上下文"的实物，
//    不是我们对它的推断（同一份正文进两次也只算一份）。
//  · 「这一趟出过网没有」另有其人（`remoteFetched`，判词在 `test/agent_manual_card_status_truth_test.dart`），
//    两个展示位各认各的凭据，本文件不替状态字代言。
//
// 纪律（§6.3）：跑**真装配**（真 `buildAgentEngine` + 真 `SkillProvider` + 真 `RemoteSkillSource`
// 走假 HTTP 出口 + 真 `AgentBridgeSession` + 真 `AgentUiController`），只把「模型回包」与
// 「HTTP 出口」换成假的。
//  · **回合**一律跑在真时钟 `test()` 里，收口用 `pumpEventQueue()`；
//  · **渲染**一律 `testWidgets` + `tester.pump()` **定帧** —— `pumpEventQueue()` 放进
//    `testWidgets` 会抽不干净真异步、引擎的回合挂死十分钟（前人踩过，已写进同类文件顶注）；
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
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart';
import 'package:musicbox/features/agent/engine/agent_tool.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart' show AgentChatBubble, AgentStepTile;
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// 白名单**借**那一侧的原件，不在这里另抄一份（这一轮的闸门要求那份 diff 为 0）。
import 'agent_layout_compact_test.dart' show kAllowedStatusWords;

/// 六档状态字的唯一真源（枚举 + `agentStepTruthLabel`）—— 判"没造第七个字"用它。
final List<String> _sixStatusWords =
    AgentStepTruth.values.map(agentStepTruthLabel).toList(growable: false);

/// 屏上不许出现的内部名（§11.5）。含本文件自己造的那三份下发手册名。
const List<String> _internalNames = [
  'alpha-flow',
  'beta-method',
  'gamma-method',
  'create-pipeline',
  'load_skill',
  'body',
  'session_id',
];

/// 钱字表（`scripts/verify_agent_ui.mjs` 同口径）。
const List<String> _moneyWords = [
  '钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣'
];

/// 屏上那份「第 N 份」的唯一形状（`ui/agent_view_model.dart:agentManualCardText`）。
final RegExp _ordinal = RegExp(r'第 (\d+) 份');

/// 真装配判词跑完存下来的**真卡片**，只给下面的 `testWidgets` 定帧用（不可变数据，不是第二份判据）。
final Map<String, List<ui.AgentStep>> _captured = <String, List<ui.AgentStep>>{};
List<String> _capturedNotices = const [];

/// 服务端下发的三份（`body` 恒空：目录不带正文，正文只能走 `GET /v1/agent/skills/:name`，
/// V35-⑧⑨）。名字刻意全都不是内置点名表里的（`ui/agent_view_model.dart:_kAgentBuiltinManuals`）
/// —— 它们走的正是真机上 `create-pipeline` 那一档"认不出名字、卡面只念得来路"的卡。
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
const AgentSkill _gamma = AgentSkill(
    name: 'gamma-method',
    description: '服务端下发的方法册：人声与性别单独落位',
    whenToUse: '要定人声时',
    body: '',
    rank: 150,
    kind: 'method');

/// 一次 `load_skill` 的脚本项：一条模型回复里要并排点名的几个 `load_skill` 调用。
class _Trip {
  const _Trip(this.names, {this.failFirst = 0});
  final List<String> names;

  /// 这个名字**前 N 次**取正文返回空串（= 服务端没把 body 送达 ⇒ 当场降级那一档）。
  final int failFirst;
}

class _ScriptedTransport implements AgentTransport {
  _ScriptedTransport(this.replies);
  final List<AgentLlmReply> replies;
  int calls = 0;

  /// 模型**每次看见的**那份 messages（"真进了上下文"的实物凭据就从这里数）。
  final requests = <AgentLlmRequest>[];

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest r) async {
    requests.add(r);
    final i = calls++;
    return i < replies.length ? replies[i] : replies.last;
  }

  /// 最后一次请求里真出现过的 `<skill name="X">` 名字集合 = **真进了模型上下文的那些手册**。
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

AgentLlmReply _loadReply(List<String> names, {required String idPrefix}) => AgentLlmReply(
      content: '',
      toolCalls: [
        for (final (i, n) in names.indexed)
          AgentToolCallDto(
              id: '$idPrefix-$i', name: kLoadSkillToolName, argumentsJson: '{"name":"$n"}'),
      ],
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

/// 真装配：真引擎 + 真技能层 + 真下发源 + 真防腐层 + 真控制器（只有模型回包与 HTTP 出口是假的）。
class _Harness {
  _Harness({
    required List<_Trip> trips,
    List<_Trip> secondSendTrips = const [],
    List<AgentSkill> serverSkills = const [_alpha, _beta, _gamma],
    List<AgentSkill> builtinSkills = kBuiltinSkills,
  })  : transport = _ScriptedTransport([
          for (final (i, t) in trips.indexed) _loadReply(t.names, idPrefix: 'c$i'),
          _textReply('好，就按这个来。'),
          // 第二次开口（真机那轮就是跨回合的：上一回合翻过的那一份，这一回合又翻了一次）。
          for (final (i, t) in secondSendTrips.indexed)
            _loadReply(t.names, idPrefix: 'd$i'),
          if (secondSendTrips.isNotEmpty) _textReply('这一版先这样。'),
        ]),
        _serverSkills = serverSkills {
    // 每个名字还剩几次"取正文给空串"（真装配里等价于服务端那次没把 body 送达）。
    for (final t in trips) {
      for (final n in t.names) {
        failLeft[n] = (failLeft[n] ?? 0) + t.failFirst;
      }
    }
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
              !builtinSkills.any((s) => s.name == name)) {
            throw Exception('没有这个技能：$name');
          }
          final left = failLeft[name] ?? 0;
          if (left > 0) {
            failLeft[name] = left - 1;
            // 服务端活着、这一份的 body 就是没送达 ⇒ `skillTextOutcome` 第③支取回空 ⇒ 如实降级。
            return {'name': name, 'description': '', 'body': '', 'rank': 150, 'kind': 'method'};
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
      builtinSkills: builtinSkills,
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
  }

  final List<AgentSkill> _serverSkills;
  final _ScriptedTransport transport;
  final Map<String, int> failLeft = <String, int>{};
  late final RemoteSkillSource source;
  late final List<String> httpPath;
  final engineEvents = <AgentEvent>[];
  final ctl = StreamController<AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  bootstrap.AgentBridgeSession? session;
  ui.AgentUiController? vm;

  /// 正文那一跳真打了几次（"这一趟出过网"的可数凭据，与份数判据互相印证用）。
  int get bodyFetches => httpPath.where((p) => p.startsWith(kSkillsBodyPathPrefix)).length;

  Future<void> send([String text = '随便来一首']) async {
    await vm!.send(text);
    await pumpEventQueue();
  }

  /// 步骤流里所有"翻手册"的卡（按出现顺序）。
  List<ui.AgentStep> get manualSteps =>
      vm!.snapshot.steps.where((s) => s.toolName == kLoadSkillToolName).toList();

  List<String> get manualLabels => manualSteps.map((s) => s.label).toList();

  /// 屏上真念出来的所有序号（「第 N 份」的 N）。
  List<int> get printedOrdinals => manualLabels
      .map((l) => _ordinal.firstMatch(l)?.group(1))
      .whereType<String>()
      .map(int.parse)
      .toList();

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

/// 定帧渲染一串真步骤卡（**只 `pump()`**：步骤流里有转个不停的进度动画，`pumpAndSettle` 会挂死）。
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

Future<List<String>> _renderNotice(WidgetTester tester, String text) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: AgentChatBubble(
            entry: ui.AgentChatEntry(id: 'n1', role: ui.AgentEntryRole.notice, text: text)),
      ),
    ),
  ));
  await tester.pump(const Duration(milliseconds: 50));
  return _screenTexts(tester);
}

void _expectNoInternalName(String text, {required String where}) {
  for (final leak in _internalNames) {
    expect(text, isNot(contains(leak)), reason: '$where念了内部名「$leak」：$text');
  }
  for (final w in _moneyWords) {
    expect(text, isNot(contains(w)), reason: '$where出现钱字样「$w」：$text');
  }
}

/// 通用的一条硬账：屏上出现的每个序号都必须是"真存在的一份"，且占号的手册名 ⊆ 真进过上下文的那些。
void _expectOrdinalsReal(_Harness h, {required String scenario}) {
  final injected = h.transport.injectedSkillNames;
  final steps = h.manualSteps;
  final nums = h.printedOrdinals;
  final maxPrinted = nums.isEmpty ? '（屏上没有序号）' : '「第 ${nums.reduce((a, b) => a > b ? a : b)} 份」';
  expect(nums.every((n) => n >= 1 && n <= (injected.isEmpty ? 1 : injected.length)), isTrue,
      reason: '$scenario：真进过模型上下文的手册一共 ${injected.length} 份（$injected），'
          '屏上却念出了$maxPrinted —— '
          '那是给用户数一个不存在的东西。卡面：${h.manualLabels}');
  // 序号不许重复占号：同一个 N 不许被两张**不同名字**的卡占走（同名两趟当然同一个人，允许）。
  final byNumber = <int, Set<String>>{};
  for (final s in steps) {
    final m = _ordinal.firstMatch(s.label);
    if (m == null) continue;
    (byNumber[int.parse(m.group(1)!)] ??= <String>{}).add(s.id);
  }
  for (final e in byNumber.entries) {
    expect(e.value.length, 1,
        reason: '$scenario：第 ${e.key} 份被 ${e.value.length} 张卡同时占走（${e.value}）—— '
            '一个号同时是两份手册，屏上就是两个数对不上一次事实。卡面：${h.manualLabels}');
  }
}

void main() {
  // ═════════════════ ① 降级趟不许占号、也不许把后面的号顶上去 ═════════════════

  test('真装配 · 一次降级趟不占号：后面两次成功必须是「第 1 份」「第 2 份」（①）', () async {
    final h = _Harness(trips: const [
      _Trip(['alpha-flow'], failFirst: 1), // 正文没取到 ⇒ 当场降级，这一趟什么新东西都没给用户
      _Trip(['beta-method']),
      _Trip(['gamma-method']),
    ]);
    addTearDown(h.dispose);
    await h.send();

    // 前置（真凭据）：正文那一跳打了 3 次，但只有 2 份真带回了正文。
    expect(h.bodyFetches, 3, reason: '前置：三次都真打了 GET /v1/agent/skills/:name');
    expect(h.transport.injectedSkillNames, {'beta-method', 'gamma-method'},
        reason: '前置：真进了模型上下文的只有这两份（alpha 那次 body 是空的）');
    expect(h.engineEvents.whereType<AgentSkillLoaded>(), hasLength(2),
        reason: '前置：降级那一趟根本不该发"翻到了哪一份"这条事实');

    final labels = h.manualLabels;
    expect(labels, hasLength(3), reason: '前置：三趟都在步骤流里留了卡，屏上就该有三张：$labels');
    // 降级那张：不许有序号（它一份都没取到），也不许被说成"已翻过"。
    expect(labels[0], isNot(contains('第')), reason: '降级那张卡占了一个号：$labels');
    expect(labels[0], isNot(contains('已翻过')), reason: '没取到正文的那份被说成"已翻过"：$labels');
    // 成功那两张占 1、2：第一张光秃秃（n>1 才念序号），第二张念「第 2 份」，全程不许冒出「第 3 份」。
    expect(labels[1], isNot(contains('第')),
        reason: '它是这份会话里真取到正文的**第一**份，屏上不许给它排到别人后面：$labels');
    expect(labels[2], contains('第 2 份'),
        reason: '它是真取到正文的第二份，屏上就该念「第 2 份」—— 降级那一趟不许把它顶到第 3：$labels');
    expect(labels.any((l) => l.contains('第 3 份')), isFalse,
        reason: '屏上给用户数了一个不存在的第三份：$labels');
    _expectOrdinalsReal(h, scenario: '降级趟');
    _captured['degraded'] = h.manualSteps;
  });

  // ═════════════════ ② 同一份先失败后成功：只占一个号 ═════════════════

  test('真装配 · 同一份先失败后成功只占一个号（②）', () async {
    final h = _Harness(trips: const [
      _Trip(['alpha-flow'], failFirst: 1), // 第一次：正文没取到
      _Trip(['beta-method']), // 别的册子先成功一份
      _Trip(['alpha-flow']), // 同一份第二次取到了正文
    ]);
    addTearDown(h.dispose);
    await h.send();

    expect(h.bodyFetches, 3, reason: '前置：三次都真打了 GET（第二次那份取到了）');
    expect(h.transport.injectedSkillNames, {'alpha-flow', 'beta-method'},
        reason: '前置：真进过上下文的只有这两份');
    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded.map((e) => e.skillName), ['beta-method', 'alpha-flow'],
        reason: '前置：alpha 只有成功那一趟配发这条事实');

    final labels = h.manualLabels;
    expect(labels, hasLength(3));
    // 同一份（alpha）的两张卡里，只许**一张**带序号（失败那张一份都没取到 ⇒ 不占号）。
    final alphaNumbered = [labels[0], labels[2]].where((l) => _ordinal.hasMatch(l)).toList();
    expect(alphaNumbered, hasLength(1),
        reason: '同一份先失败后成功，占号必须只有一个：$labels');
    expect(h.printedOrdinals.every((n) => n <= 2), isTrue,
        reason: '真进过上下文的只有两份，屏上不许念出更大的号'
            '（实际念了 ${h.printedOrdinals}）：$labels');
    expect(labels.any((l) => l.contains('第 3 份')), isFalse,
        reason: '失败那一趟把号占了 ⇒ 成功那张被顶到第 3 份：$labels');
    _expectOrdinalsReal(h, scenario: '先败后成');
    _captured['failthen'] = h.manualSteps;
  });

  // ═══════════════ ③ 去重命中那一趟不许新占号（真机那条「第 3 份」） ═══════════════

  test('真装配 · 去重命中那一趟不许新占号（真机念的「第 3 份」就是它）（③）', () async {
    final h = _Harness(trips: const [
      _Trip(['alpha-flow']),
      _Trip(['beta-method']),
      _Trip(['alpha-flow']), // 台账命中 ⇒ 连正文都没去取，只回一行摘要
    ]);
    addTearDown(h.dispose);
    await h.send();

    expect(h.bodyFetches, 2, reason: '前置：第三趟不许再打 GET（打了就不叫去重命中）');
    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded, hasLength(3), reason: '前置：三趟都发了事实（第三趟是去重那一档）');
    expect(loaded.last.deduped, isTrue, reason: '前置：第三趟确实是去重命中');
    expect(h.transport.injectedSkillNames, {'alpha-flow', 'beta-method'},
        reason: '前置：真进了上下文的只有两份 —— 屏上最多只许数到 2');

    final labels = h.manualLabels;
    expect(labels.last, contains('已翻过'),
        reason: '这一份真翻到过（正文进过上下文），卡上就该说"已翻过"：$labels');
    expect(labels.any((l) => l.contains('第 3 份')), isFalse,
        reason: '一共只有两份真取到正文的手册，去重那一趟不许再占一个号给用户数出"第三份"：$labels');
    _expectOrdinalsReal(h, scenario: '去重命中');
    _captured['dedup'] = h.manualSteps;
  });

  // ═══════════ ④ 同一条回复并排喊同一份两次：第二趟既不许说"翻出"也不许占号 ═══════════

  test('真装配 · 同一条回复里并排喊同一份两次 ⇒ 一份手册只许有一个号（屏上不许出现「第 N 份」）（④）',
      () async {
    final h = _Harness(trips: const [_Trip(['alpha-flow', 'alpha-flow'])]);
    addTearDown(h.dispose);
    await h.send();

    // 前置：`load_skill` 是只读并发安全的 ⇒ 这两条落在**同一批** `Future.wait` 里。
    // 两趟都可能在台账落笔之前各自打一次 GET（一次"缓存击穿"，回填给模型的是同一份正文），
    // 这一档我们不改它的取货策略（幂等读，少打一次不是本轮的题）；本轮要钉的是另一件事：
    // **真进了上下文的只有一份手册 ⇒ 屏上就不许出现任何「第 N 份」**。
    expect(h.bodyFetches, greaterThan(0), reason: '前置：至少有一趟真打了 GET');
    expect(h.transport.injectedSkillNames, {'alpha-flow'},
        reason: '前置：真进上下文的就一份（回填给模型的是同一份正文）');

    final labels = h.manualLabels;
    expect(labels, hasLength(2), reason: '前置：模型点了两次，两张卡都要留痕：$labels');
    expect(labels.any((l) => _ordinal.hasMatch(l)), isFalse,
        reason: '这份会话里真取到正文的手册只有一份，屏上不许出现任何「第 N 份」：$labels');
    _expectOrdinalsReal(h, scenario: '同批同名');
    _captured['parallel'] = h.manualSteps;
  });

  // ═══════════ ⑤ 从没成功过的名字第二次装载：不许念「刚才已翻过」 ═══════════

  test('真装配 · 没成功过的名字第二次装载不许念「刚才已翻过」，要念"还是没取到"那一族既有话（⑤）',
      () async {
    final h = _Harness(trips: const [
      _Trip(['alpha-flow'], failFirst: 2), // 两次都取回空 body
      _Trip(['alpha-flow']),
    ]);
    addTearDown(h.dispose);
    await h.send();

    expect(h.bodyFetches, 2, reason: '前置：两次都真打了 GET，两次都没取到正文');
    expect(h.transport.injectedSkillNames, isEmpty,
        reason: '前置：这份手册的正文一次都没进过模型上下文');
    expect(h.engineEvents.whereType<AgentSkillLoaded>(), isEmpty,
        reason: '一份都没取到过 ⇒ 一个"翻到了哪一份"的事实都不许发出去');
    expect(h.engine.ledger.loadedIn(AgentToolCallContext.scopeKeyOf(null)), isEmpty,
        reason: '前置：没成功过的名字不许进台账（进了台账，下一次就念得出"已翻过"了）');

    final labels = h.manualLabels;
    expect(labels, hasLength(2), reason: '前置：模型试了两次，两张卡都要留痕：$labels');
    for (final l in labels) {
      expect(l, isNot(contains('已翻过')), reason: '没取到正文过的那份被说成"已翻过"：$l');
      expect(l, isNot(contains('第')), reason: '没取到正文的那张卡占了一个号：$l');
    }
    // 要念的是**既有**那一族话（`agentSkillBodyMissingNotice` 那一句），不是新造的一句。
    // （两次降级 = 两行同样的实话，收口时被拼成一条 `TurnFinished.notice`，所以判"含"不判"等"。）
    expect(h.notices.any((n) => n.contains(agentSkillBodyMissingNotice(AgentSkillSource.server))),
        isTrue,
        reason: '屏上那行必须还是工具在产生处写好的那一句既有话：${h.notices}');
    _captured['neverfetched'] = h.manualSteps;
    _capturedNotices = h.notices;
  });

  // ═══════════ 内置点名表那三份：改了名的卡不参与份数，也不许被别人顶号 ═══════════

  test('真装配 · 内置点名表那三份不占号：它们与"没名字的"两份各数各的', () async {
    final h = _Harness(
      trips: const [_Trip(['genre-recipe']), _Trip(['alpha-flow']), _Trip(['beta-method'])],
      builtinSkills: kBuiltinSkills,
    );
    addTearDown(h.dispose);
    await h.send();

    expect(h.transport.injectedSkillNames,
        containsAll(<String>['alpha-flow', 'beta-method']));
    final labels = h.manualLabels;
    expect(labels[0], contains('曲风配方'), reason: '内置那份走点名表：$labels');
    expect(labels[0], isNot(contains('第')), reason: '点得出名字的卡不需要靠序号分辨：$labels');
    expect(labels[1], isNot(contains('第')),
        reason: '它是"没名字的"里真取到正文的第一份，内置那张点名的不许替它占掉一号：$labels');
    expect(labels[2], contains('第 2 份'), reason: '"没名字的"第二份才配念「第 2 份」：$labels');
    _expectOrdinalsReal(h, scenario: '内置点名混排');
  });

  // ═══════════════ 跨回合：真机那一屏就是跨回合的（序号是"这份会话"不是"这一轮"） ═══════════════

  test('真装配 · 跨两个回合：上一回合翻过的这一回合再翻 ⇒ 复用原号；新的一份才往后排（③的跨回合形）',
      () async {
    // 场景照真机那一轮的形状：第一个回合翻了两份，第二个回合既翻了其中一份（台账命中），
    // 又翻了一份新的。序号那句不许写"这一轮"（步骤流跨回合不清屏），所以：
    //  · 再翻的那一份**不许**多占一个号（它没取新东西）；
    //  · 新那一份接着往后排 —— 它是这份会话里的第三份，屏上就该念「第 3 份」。
    final h = _Harness(
      trips: const [_Trip(['alpha-flow']), _Trip(['beta-method'])],
      secondSendTrips: const [_Trip(['alpha-flow']), _Trip(['gamma-method'])],
    );
    addTearDown(h.dispose);
    await h.send();
    await h.send('再来一版');

    // 前置（真凭据）：正文那一跳只打了 3 次 —— 第二次开口翻 alpha 时不许再打 GET。
    expect(h.bodyFetches, 3, reason: '前置：alpha 在第二个回合是台账命中，不许再打 GET');
    expect(h.transport.injectedSkillNames, {'alpha-flow', 'beta-method', 'gamma-method'},
        reason: '前置：真进过上下文的是这三份（跨回合都还在模型的 messages 里）');

    final labels = h.manualLabels;
    expect(labels, hasLength(4), reason: '前置：四趟都在步骤流里留了卡：$labels');
    expect(labels[2], contains('已翻过'), reason: '第二个回合再翻 alpha：真翻到过 ⇒ 该说"已翻过"：$labels');
    expect(labels[2], isNot(contains('第 3 份')),
        reason: '它一份都没新取，不许把这份会话数到第三份：$labels');
    expect(labels[3], contains('第 3 份'),
        reason: 'gamma 是这份会话里真取到正文的第三份 ⇒ 屏上必须念得出「第 3 份」：$labels');
    _expectOrdinalsReal(h, scenario: '跨回合');
  });

  // ═════════════════════ 定帧渲染：屏上真的念得出/念不出这些字 ═════════════════════

  testWidgets('定帧渲染 · 去重命中那一屏：屏上没有一个「第 3 份」，也没有内部名', (tester) async {
    final steps = _captured['dedup'];
    expect(steps, isNotNull, reason: '前置：上面那条真装配判词没把卡交出来（它先红就修它）');
    final onScreen = await _renderSteps(tester, steps!);
    expect(onScreen, isNotEmpty);
    expect(onScreen.any((l) => l.contains('第 3 份')), isFalse,
        reason: '屏上给用户数了一个不存在的第三份：$onScreen');
    expect(onScreen.any((l) => l.contains('已翻过')), isTrue,
        reason: '真翻到过的那一份必须还在屏上说得出"已翻过"：$onScreen');
    for (final line in onScreen) {
      _expectNoInternalName(line, where: '屏上');
    }
  });

  testWidgets('定帧渲染 · 降级那一屏：降级那张卡没有序号，成功那两张念得出 1、2 号', (tester) async {
    final steps = _captured['degraded'];
    expect(steps, isNotNull, reason: '前置：上面那条①的判词没把卡交出来');
    final onScreen = await _renderSteps(tester, steps!);
    expect(onScreen.any((l) => l.contains('第 3 份')), isFalse,
        reason: '屏上数了一个不存在的第三份：$onScreen');
    // 同一张卡的标题会被 Text 与语义节点各报一遍（后者还带上了右侧那几个字），
    // 所以判**不同的序号**各有几个，不判行数。
    expect(
        onScreen
            .map((l) => _ordinal.firstMatch(l)?.group(1))
            .whereType<String>()
            .toSet()
            .length,
        1,
        reason: '只有真取到正文的第二份配念序号：$onScreen');
    expect(onScreen.any((l) => l.contains('第 2 份')), isTrue,
        reason: '第二份必须在屏上念得出「第 2 份」，只在代码里算对不算修好：$onScreen');
    for (final line in onScreen) {
      _expectNoInternalName(line, where: '屏上');
    }
  });

  testWidgets('定帧渲染 · 同批同名那一屏：两张卡都不许带序号', (tester) async {
    final steps = _captured['parallel'];
    expect(steps, isNotNull, reason: '前置：上面那条④的判词没把卡交出来');
    final onScreen = await _renderSteps(tester, steps!);
    expect(onScreen.any((l) => _ordinal.hasMatch(l)), isFalse,
        reason: '一份手册却念出了序号 = 数了一个不存在的第二份：$onScreen');
  });

  testWidgets('定帧渲染 · 一次都没取到那一屏：不许出现"已翻过"，且仍念得出既有那行告警',
      (tester) async {
    final steps = _captured['neverfetched'];
    expect(steps, isNotNull, reason: '前置：上面那条⑤的判词没把卡交出来');
    final onScreen = <String>[...await _renderSteps(tester, steps!)];
    expect(onScreen.any((l) => l.contains('已翻过')), isFalse,
        reason: '没取到正文过的那份被说成已翻过：$onScreen');
    expect(_capturedNotices, isNotEmpty, reason: '前置：降级必须让用户看见');
    for (final n in _capturedNotices) {
      final rendered = await _renderNotice(tester, n);
      expect(rendered, contains(n), reason: '这行告警压根没上屏，判它就只是判了个字符串：$n');
      for (final line in rendered) {
        _expectNoInternalName(line, where: '屏上');
      }
      onScreen.add(n);
    }
  });

  // ═════════════════════ 闸门：六档状态字与白名单一个字都不许动 ═════════════════════

  test('闸门 · 本轮没造第七档状态字，也没往白名单里塞字', () {
    final nonEmpty = _sixStatusWords.where((w) => w.isNotEmpty).toList();
    expect(_sixStatusWords.toSet().length, nonEmpty.length + 1,
        reason: '六档里出现了同义重复的字：$_sixStatusWords');
    expect(kAllowedStatusWords, containsAll(nonEmpty),
        reason: '状态字必须全部落在既有白名单内（这一轮它 diff 必须是 0）：$_sixStatusWords');
    // 份数改完之后，屏上出现的状态字也必须还是那几档 —— 不许为了"份数对了"另配一档新字。
    for (final steps in _captured.values) {
      for (final s in steps) {
        expect(_sixStatusWords, contains(agentStepTruthLabel(s.truth)),
            reason: '卡「${s.label}」右侧念了一个六档之外的新字：${agentStepTruthLabel(s.truth)}');
      }
    }
  });
}
