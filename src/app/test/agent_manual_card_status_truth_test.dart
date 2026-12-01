// 「翻出一份服务端给的做法」这张卡，右侧那几个字必须与它说的是同一件事
// （2026-12-02，lead 拍板；真机帧 `tmp/evidence/k40-labels/crops/AO0-1.png` 右侧念的是
//  「本机自带，没问过服务器」，而同一张卡左边念的是「服务端给的」—— 自相矛盾）。
//
// 上一手（`test/agent_manual_card_server_skill_test.dart`）把卡面上的 raw id 摘掉了，
// 但状态字仍由 reducer 硬写成 `truth: AgentStepTruth.localOnly`
// （`ui/agent_view_model.dart` 的 `StepManualLoaded` 那一档），于是：
//   · 卡念「翻出一份**服务端给**的做法」（正文确实是 `GET /v1/agent/skills/:name` 取回来的），
//   · 右侧念「**本机自带，没问过服务器**」（`engine/agent_offline_copy.dart:58`）——
//     而同一个文件 93-100 行的注释自己写着「服务端下发的手册正文要走网络，**不在**这一列」，
//     `kAgentLocalOnlyTools` 却把 `load_skill` **整体**算本机。
//
// 本文件钉的是 lead 拍下来的五条：
//  ① 下发技能这一趟**真打过** `GET /v1/agent/skills/:name` ⇒ 状态字**不是**「本机自带，没问过服务器」，
//     且仍是 `kAllowedStatusWords` 里的既有字（六档之内，一个新字都不造）；
//  ② 内置那三份手册（`skills/builtin_skills.dart:104/112/120`）⇒ 状态字**仍是**「本机自带，没问过服务器」
//     —— 这条被 `test/agent_offline_screen_test.dart:425-428` 钉着，为了"统一"把它改掉是错的；
//  ③ 缓存命中（这一趟没出网）⇒ 不许念「服务器已回话」（不许演在线），也不许念「本机自带」
//     （下发正文不是本机自带的）；
//  ④ 屏上那行降级告警**不含** `create-pipeline` 与 `load_skill`，审计那份**仍含**这两个（两条一起钉，
//     防"顺手把审计也删了"）；
//  ⑤ 卡与状态字不许自相矛盾：同一张卡上"服务端给的"与"本机自带"不许同时出现。
//
// 判据的**真凭据**（为什么不是"名字在内置表里就算本机"）见 `判据 · 状态字认的是"这一趟有没有出网"…`
// 与 `判据 · 同名技能挂在服务端那一层时…` 那两条：同一个名字 `genre-recipe` 挂在服务端那一层
// （rank 150 压过内置 100）时，卡面照旧点名《曲风配方》（那是内置点名表的话），右侧却必须改口
// 念"服务器回过话" —— 两个展示位各认各的凭据。
//
// 纪律（§6.3）：跑**真装配**（真 `buildAgentEngine` + 真 `SkillProvider` + 真 `RemoteSkillSource`
// 走假 HTTP 出口 + 真 `AgentBridgeSession` + 真 `AgentUiController`），只把最外层「模型回包」与
// 「HTTP 出口」换成假的。
//  · **回合**一律跑在真时钟 `test()` 里，收口用 `pumpEventQueue()`；
//  · **渲染**一律 `testWidgets` + `tester.pump()` 定帧（步骤流里有无限动画，`pumpAndSettle` 会挂死），
//    且**不在这个半边碰 pumpEventQueue** —— 假时钟里它抽不干净真异步，引擎的回合会挂死十分钟；
//    渲染要的卡片由上面那些真装配判词跑完存进 `_captured…`（不可变数据，不是第二份判据）。
// 比的是我们自己的常量与"屏上出现的字符串集合"，**不**断模型生成的字面串。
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
import 'package:musicbox/features/agent/engine/agent_runner.dart' show AgentRunResult;
import 'package:musicbox/features/agent/engine/agent_tool.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/skills/skill_provider.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart' show AgentChatBubble, AgentStepTile;
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// 白名单**借**那一侧的原件，不在这里另抄一份：本文件只判"有没有冒出名单外的字"，
// 名单本身归 `agent_layout_compact_test.dart` 管（这一轮的闸门要求它 diff 为空）。
import 'agent_layout_compact_test.dart' show kAllowedStatusWords;

/// 六档状态字的**唯一来源**（枚举 + `agentStepTruthLabel`）。判"没造新字"就用它，
/// 不在测试里另写一份字面串清单 —— 那份清单本身会长成第二个会说谎的展示位。
final List<String> _sixStatusWords =
    AgentStepTruth.values.map(agentStepTruthLabel).toList(growable: false);

const String _localOnlyWord = '本机自带，没问过服务器';
const String _serverDoneWord = '服务器已回话';

/// 屏上不许出现的内部名（§11.5 黑话纪律 + lead 的④）。
const List<String> _internalNames = [
  'create-pipeline',
  'mood-to-params',
  'genre-recipe',
  'interview-opening',
  'voice-casting',
  'load_skill',
  'body',
  'session_id',
];

/// 钱字表（`scripts/verify_agent_ui.mjs` 与 `test/agent_offline_screen_test.dart` 同一口径）。
const List<String> _moneyWords = ['钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣'];

/// 服务端下发的两份手册（名字照服务端种子原文）。目录 `body` 恒空 —— 正文只能从
/// `GET /v1/agent/skills/:name` 取（V35-⑧⑨），于是"这一趟有没有出网"是个可数的事实。
const AgentSkill _serverCreatePipeline = AgentSkill(
  name: 'create-pipeline',
  description: '编排整条创作流程：意图→简报卡→一次总确认→出曲→可选 MV，何时停在人面前',
  whenToUse: '要把整条流程推进下去时',
  body: '',
  rank: 150,
  kind: 'orchestrator',
);

const AgentSkill _serverMoodToParams = AgentSkill(
  name: 'mood-to-params',
  description: '情绪词到速度、段落的推导顺序与何时不该推',
  whenToUse: '用户只说了个情绪词、要落到参数时',
  body: '',
  rank: 150,
  kind: 'method',
);

const Map<String, String> _serverBodies = {
  'create-pipeline': '第一步确认意图卡，第二步一次总确认，第三步才派单。',
  'mood-to-params': '先归域，再取词典，映射不上就明说没有。',
};

/// 真装配判词跑完存下来的**真卡片**，只给下面的 `testWidgets` 定帧用（见文件顶注那条纪律）。
ui.AgentStep? _deliveredStep;
ui.AgentStep? _dedupedStep;
final Map<String, ui.AgentStep> _builtinSteps = <String, ui.AgentStep>{};
List<String> _degradedNotices = const [];

class _ScriptedTransport implements AgentTransport {
  _ScriptedTransport(this.replies);
  final List<AgentLlmReply> replies;
  int calls = 0;

  @override
  Future<AgentLlmReply> complete(AgentLlmRequest r) async {
    final i = calls++;
    return i < replies.length ? replies[i] : replies.last;
  }
}

AgentLlmReply _loadReply(String name, {required String id}) => AgentLlmReply(
      content: '',
      toolCalls: [
        AgentToolCallDto(id: id, name: kLoadSkillToolName, argumentsJson: '{"name":"$name"}'),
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

/// 真装配：真引擎 + 真技能层 + 真下发源（只有模型回包与 HTTP 出口是假的）。
///
/// [bodyFails] = 让 `GET /v1/agent/skills/:name` 回一个空 body（= 服务端没把正文送达），
/// 这一档走 `load_skill_tool.dart:101-108` 那条"可归因降级"，正是④要判的那一行。
class _Harness {
  _Harness({
    required List<String> loadNames,
    List<AgentSkill> serverSkills = const [_serverCreatePipeline, _serverMoodToParams],
    List<AgentSkill> builtinSkills = kBuiltinSkills,
    bool bodyFails = false,
    bool withBridge = true,
  })  : transport = _ScriptedTransport([
          for (final (i, n) in loadNames.indexed) _loadReply(n, id: 'c$i'),
          _textReply('好，就按这个来。'),
        ]),
        _serverSkills = serverSkills {
    httpPath = <String>[];
    source = RemoteSkillSource(
      get: (path) async {
        httpPath.add(path);
        if (path == kSkillsCatalogPath) {
          return {
            'rank': 150,
            // 目录**只有** name/description/rank/kind：`body` 恒空（V35-⑧⑨ 机检的就是这条）。
            'skills': [
              for (final s in _serverSkills)
                {'name': s.name, 'description': s.description, 'rank': 150, 'kind': s.kind},
            ],
          };
        }
        if (path.startsWith(kSkillsBodyPathPrefix)) {
          final name = Uri.decodeComponent(path.substring(kSkillsBodyPathPrefix.length));
          if (!_serverSkills.any((s) => s.name == name)) throw Exception('没有这个技能');
          // 正文只有这一条路能拿到 —— "这一趟出过网"就是数这里。
          final body = bodyFails ? '' : (_serverBodies[name] ?? '服务端写的那份步骤正文（$name）。');
          return {'name': name, 'description': '', 'body': body, 'rank': 150, 'kind': 'method'};
        }
        throw Exception('这条路 App 不该打：$path');
      },
    );
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(maxStepsPerTurn: 6, maxWrapups: 0),
      builtinSkills: builtinSkills,
      serverSkills: _serverSkills,
      skillSource: source,
      memoryStore: _FakeMemory(),
      onEvent: (e) {
        engineEvents.add(e);
        if (withBridge && !ctl.isClosed) ctl.add(e);
      },
    );
    if (withBridge) {
      final s = bootstrap.AgentBridgeSession(engine: engine, events: ctl.stream);
      session = s;
      vm = ui.AgentUiController(session: s);
    }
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

  /// 正文那一跳（`GET /v1/agent/skills/:name`）真的打了几次 —— 这是"这一趟出过网"的可数凭据。
  int get bodyFetches => httpPath.where((p) => p.startsWith(kSkillsBodyPathPrefix)).length;

  Future<void> send([String text = '随便来一首']) async {
    await vm!.send(text);
    await pumpEventQueue();
  }

  /// 直接跑引擎（不经防腐层）：拿**审计那份**（`AgentRunResult.warnings`）。
  Future<AgentRunResult> runDirect([String text = '随便来一首']) =>
      engine.ask(sessionId: null, userText: text, history: const [], turnIndex: 0);

  List<ui.AgentStep> get manualSteps =>
      vm!.snapshot.steps.where((s) => s.toolName == kLoadSkillToolName).toList();

  ui.AgentStep? stepFor(String toolName) {
    for (final s in manualSteps) {
      if (s.toolName == toolName) return s;
    }
    return null;
  }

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

/// 屏幕上出现过的每一个字（Text 正文 + 语义节点）。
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

/// 把一张真步骤卡渲染出来，回屏上出现的字符串集合。**只 `pump()` 定帧**（步骤流里有转个不停的
/// 进度动画，`pumpAndSettle` 会挂死）。
Future<List<String>> _renderStep(WidgetTester tester, ui.AgentStep step) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: SingleChildScrollView(child: AgentStepTile(step: step))),
  ));
  await tester.pump(const Duration(milliseconds: 50));
  return _screenTexts(tester);
}

/// 把一行真告警渲染出来（④要判的是**屏上**那行，不是状态里的字符串）。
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

void main() {
  // ═════════════════ ① / ⑤ 下发技能真出过网：状态字必须跟着改口 ═════════════════

  test('真装配 · 下发技能的正文真打过 GET：右侧不许念「本机自带，没问过服务器」', () async {
    final h = _Harness(loadNames: const ['create-pipeline']);
    addTearDown(h.dispose);
    await h.send();

    // 前置：这一轮真装载过一次，而且正文确实是从 `GET /v1/agent/skills/:name` 取回来的。
    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded, hasLength(1), reason: '前置：这一轮真跑了一次 load_skill');
    expect(loaded.single.skillName, 'create-pipeline');
    expect(h.bodyFetches, 1, reason: '前置：正文那一跳出过网（这张卡更没资格说"没问过服务器"）');
    expect(h.engine.skills.byName('create-pipeline')?.source, AgentSkillSource.server,
        reason: '前置：这一份挂在服务端那一层（rank 150）');

    final step = h.stepFor(kLoadSkillToolName);
    expect(step, isNotNull);
    _deliveredStep = step; // 给下面那条定帧渲染用（真卡片，不是手搓的第二份数据）

    // ① 判词本体。
    final word = agentStepTruthLabel(step!.truth);
    expect(word, isNot(_localOnlyWord),
        reason: '卡念「服务端给的做法」、正文确实是 GET 回来的，右侧却念「$_localOnlyWord」—— '
            '这一趟明明白白打过服务器（httpPath 里有 ${skillBodyPath('create-pipeline')}）');
    expect(word, isNotEmpty, reason: '这张卡一个状态字都没有，等于把判断省掉了');
    // ① 的后半句：用的必须是**既有**那一档，不是新造的字。
    expect(_sixStatusWords, contains(word),
        reason: '右侧念了一个六档之外的新字：$word（`agentStepTruthLabel` 是状态字唯一真源）');
    expect(kAllowedStatusWords, contains(word),
        reason: '右侧念了一个白名单之外的状态字：$word');
    expect(word, _serverDoneWord,
        reason: '真打过一次 GET 的那一趟就该落在既有的"服务器回过话"那一档：实际念的是「$word」');
  });

  testWidgets('定帧渲染 · 同一张卡上"服务端给的"与"本机自带"不许同时出现（⑤）', (tester) async {
    // 渲染的是**真装配**跑出来的那张卡（上面那条判词存的 `AgentStep`）：判的是屏上真念了什么。
    final step = _deliveredStep;
    expect(step, isNotNull, reason: '前置：上面那条真装配判词没把卡交出来（它先红就修它）');

    final onScreen = await _renderStep(tester, step!);
    expect(onScreen, isNotEmpty, reason: '一行都没渲染出来，"卡与状态字矛不矛盾"就只是没测');
    // 卡面必须先真的念出"服务端给的"（上一手摘 raw id 换来的那句话），否则这条判词是空的。
    expect(onScreen.any((l) => l.contains('服务端')), isTrue,
        reason: '这张卡屏上根本没念"服务端给的"，下面那条"不许自相矛盾"就成了空判：$onScreen');
    for (final line in onScreen) {
      final claimsServer = line.contains('服务端');
      final claimsBundled = line.contains('本机自带');
      expect(claimsServer && claimsBundled, isFalse,
          reason: '同一行里既念"服务端给的"又念"本机自带"—— 自相矛盾的展示位：$line');
    }
    expect(onScreen.any((l) => l.contains('本机自带')), isFalse,
        reason: '这张卡整屏都不许再出现「本机自带」：下发正文是 GET 回来的，不是 APK 里带的 —— $onScreen');
    // 正向也钉：判据点了"服务器回过话"那一档，屏上就得真念得出那几个字（"代码里改好了"不算）。
    expect(onScreen.any((l) => l.contains(_serverDoneWord)), isTrue,
        reason: '真出过网的这张卡，右侧必须在屏上念得出「$_serverDoneWord」—— '
            '只在 reducer 里点了档、屏上却念不出字，等于没修：$onScreen');
    for (final line in onScreen) {
      _expectNoInternalName(line, where: '屏上');
    }
  });

  // ═════════════════════ ② 内置三份手册：一个字都不许改口 ═════════════════════

  test('真装配 · 内置那三份手册：状态字必须仍是「本机自带，没问过服务器」', () async {
    for (final s in kBuiltinSkills) {
      final h = _Harness(loadNames: [s.name], serverSkills: const []);
      addTearDown(h.dispose);
      await h.send();

      // 前置：内置那三份的正文是 APK 里带着的，这一趟一个字节都没出网。
      expect(h.bodyFetches, 0, reason: '${s.name} 是内置手册，正文不该打网络');
      expect(h.engine.skills.byName(s.name)?.source, AgentSkillSource.builtin);

      final step = h.stepFor(kLoadSkillToolName);
      expect(step, isNotNull, reason: '${s.name} 真装载过，步骤行必须在');
      _builtinSteps[s.name] = step!;
      expect(agentStepTruthLabel(step.truth), _localOnlyWord,
          reason: '内置手册（`skills/builtin_skills.dart` 的三份）一个字节都没出网，'
              '右侧必须照旧念「$_localOnlyWord」—— 这条被 `agent_offline_screen_test.dart:425-428` 钉着，'
              '为了"统一"把它改掉就是把真话改成了谎话');
      expect(agentMayShowSuccess(step.truth), isFalse,
          reason: '点了名也不许亮成功态 —— 它还是没问过服务器');
    }
  });

  testWidgets('定帧渲染 · 内置手册那张卡：念「本机自带」、不念"服务端给的"', (tester) async {
    final step = _builtinSteps['genre-recipe'];
    expect(step, isNotNull, reason: '前置：上面那条内置判词没把卡交出来');
    final onScreen = await _renderStep(tester, step!);
    expect(onScreen.any((l) => l.contains(_localOnlyWord)), isTrue,
        reason: '内置手册的右侧必须念得出「$_localOnlyWord」：$onScreen');
    expect(onScreen.any((l) => l.contains('服务端')), isFalse,
        reason: '内置的东西说成服务端给的 = 替它编了一次出网：$onScreen');
  });

  // ═══════════════ ③ 缓存命中：这一趟没出网，不许演在线、也不许说本机自带 ═══════════════

  test('真装配 · 同一份下发手册第二次装载（这一趟没出网）：不许念「服务器已回话」', () async {
    final h = _Harness(loadNames: const ['create-pipeline', 'create-pipeline']);
    addTearDown(h.dispose);
    await h.send();

    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded, hasLength(2), reason: '前置：这一轮真装载了两次同一份');
    expect(loaded.last.deduped, isTrue, reason: '前置：第二次是同会话去重命中（台账里已有）');
    // 真凭据：正文那一跳只打过**一次**。第二次是台账/缓存命中，一个字节都没出网。
    expect(h.bodyFetches, 1,
        reason: '前置：这一趟不许再打 GET /v1/agent/skills/:name —— 打了就不叫缓存命中');

    final steps = h.manualSteps;
    expect(steps.length, 2, reason: '前置：屏上并排两张卡');
    final second = steps.last;
    _dedupedStep = second;
    final word = agentStepTruthLabel(second.truth);
    expect(word, isNot(_serverDoneWord),
        reason: '这一趟一个字都没出网（正文只打过一次 GET），右侧却念「$_serverDoneWord」= 演在线');
    expect(word, isNot(_localOnlyWord),
        reason: '这份正文是服务端下发的、只是这一趟命中了缓存 —— 「本机自带」对它是假的');
    expect(_sixStatusWords, contains(word), reason: '六档之外的新字：$word');
    // 「不给状态字」是既有那一档（`ui/agent_step_tile.dart:281-283`「宁可不给状态字，
    // 也不编一个「办好了」出来」），白名单管的是**冒出来的字**，不管"没念字"。
    expect(word.isEmpty || kAllowedStatusWords.contains(word), isTrue,
        reason: '白名单之外的状态字：「$word」—— 要么不念，要么只能念名单里的既有字');
    // 卡面那句也得跟着"这一趟没取新东西"，否则卡与状态字又各说一套。
    expect('${second.label}${second.detail ?? ''}', contains('没取新东西'),
        reason: '去重命中的卡必须说清这一趟没取新东西：${second.label} / ${second.detail}');
  });

  testWidgets('定帧渲染 · 缓存命中那张卡：既不演在线，也不说本机自带', (tester) async {
    final step = _dedupedStep;
    expect(step, isNotNull, reason: '前置：上面那条缓存命中的判词没把卡交出来');
    final onScreen = await _renderStep(tester, step!);
    expect(onScreen.any((l) => l.contains(_serverDoneWord)), isFalse,
        reason: '这一趟没出网，屏上却念得出「$_serverDoneWord」= 演在线：$onScreen');
    expect(onScreen.any((l) => l.contains('本机自带')), isFalse,
        reason: '下发正文不是本机自带的：$onScreen');
    for (final line in onScreen) {
      _expectNoInternalName(line, where: '屏上');
    }
  });

  test('判据 · 状态字认的是"这一趟有没有出网"，不是"名字在内置表里"', () async {
    // 同一份真技能层：先在一个会话里把下发正文取回来（出网），再换一个会话作用域装载同一份
    // —— 第二次**没有**打网络（`SkillProvider.skillTextAsync` 的回填命中本地），
    // 但技能名、`source` 全都一模一样。名字一样、事实不同 ⇒ 判据只能来自事实。
    final httpPath = <String>[];
    final source = RemoteSkillSource(
      get: (path) async {
        httpPath.add(path);
        if (path.startsWith(kSkillsBodyPathPrefix)) {
          final name = Uri.decodeComponent(path.substring(kSkillsBodyPathPrefix.length));
          final body = _serverBodies[name];
          if (body == null) throw Exception('没有这个技能');
          return {'name': name, 'body': body, 'rank': 150, 'kind': 'method'};
        }
        throw Exception('这条路 App 不该打：$path');
      },
    );
    final skills = SkillProvider(
      builtin: kBuiltinSkills,
      server: const [_serverCreatePipeline],
      remoteReachable: true,
    );
    var loaderCalls = 0;
    skills.remoteBodyLoader = (name) async {
      loaderCalls++;
      return source.fetchBody(name);
    };
    final ledger = SkillLoadLedger();
    final tool = buildLoadSkillTool(skills: skills, ledger: ledger);

    Future<Map<String, dynamic>?> loadIn(String sessionId, String name) => tool
        .execute(AgentToolCallContext(
            sessionId: sessionId,
            turnIndex: 0,
            callId: 'c-$sessionId-$name',
            args: {'name': name}))
        .then((r) => r.data);

    // 第一次：这一趟真出网。
    final first = await loadIn('s1', 'create-pipeline');
    expect(first, isNotNull);
    expect(first!['deduped'], isFalse);
    expect(first['remote'], isTrue,
        reason: '这一趟真打了 GET /v1/agent/skills/:name，工具这边就必须把"出过网"作为事实带下来 '
            '（状态字唯一的真凭据；见 load_skill_tool.dart 里 skillTextAsync 那一支）');
    expect(loaderCalls, 1);

    // 第二次：**另一个会话作用域**，同一份、同一个名字 —— 但正文已在本地（回填过一次），这一趟不出网。
    final second = await loadIn('s2', 'create-pipeline');
    expect(second, isNotNull);
    expect(second!['deduped'], isFalse, reason: '前置：换了作用域，不是台账去重（否则这条判的是去重那档）');
    expect(second['remote'], isFalse,
        reason: '这一趟一个字节都没出网（正文来自回填过的本地缓存）却还报"出过网"= 演在线');
    expect(loaderCalls, 1, reason: '前置：正文取用器只被真打过一次');
    // 名字与来路都没变 —— 变的只有"这一趟有没有出网"这一件事。
    expect(skills.byName('create-pipeline')?.source, AgentSkillSource.server);

    // 反面：内置那一份走的是同一条代码路径，一个字节都没出网 ⇒ remote 必须是 false。
    final builtin = await loadIn('s1', 'genre-recipe');
    expect(builtin?['remote'], isFalse, reason: '内置手册说它"出过网"就是替它编了一次网络请求');
    expect(loaderCalls, 1, reason: '内置手册不许碰正文取用器');
  });

  test('判据 · 同名技能挂在服务端那一层时：卡面照旧点名，右侧却必须改口（判据不认名字）', () async {
    // 《曲风配方》这个名字在内置点名表里（`ui/agent_view_model.dart` 的 `_kAgentBuiltinManuals`）。
    // 今天它被服务端下发那一层按 rank 顶掉（rank 150 > 100）：卡面还是念中文点名表那一句，
    // 右侧却必须按"这一趟真打过 GET"改口 —— 于是"名字在内置表里就算本机"当场被证伪。
    final h = _Harness(
      loadNames: const ['genre-recipe'],
      serverSkills: const [
        AgentSkill(
          name: 'genre-recipe',
          description: '服务端换过的曲风配方',
          whenToUse: '曲风落位时',
          body: '',
          rank: 150,
          kind: 'method',
        ),
      ],
    );
    addTearDown(h.dispose);
    // 这份"下发版 genre-recipe"的正文由假 HTTP 现给（表里没有它，走兜底那句）。
    await h.send();
    expect(h.bodyFetches, 1, reason: '前置：这一趟真打了 GET（下发版才有这一跳）');
    final step = h.stepFor(kLoadSkillToolName);
    expect(step, isNotNull);
    expect(step!.label, contains('曲风配方'),
        reason: '卡面念的是内置点名表那句（那是名字那一侧的真源，与状态字无关）：${step.label}');
    expect(agentStepTruthLabel(step.truth), _serverDoneWord,
        reason: '同一份、同一个名字，这一趟真打了 GET ⇒ 右侧必须念「$_serverDoneWord」。'
            '若右侧跟着名字念「$_localOnlyWord」，判据就是"名字在内置表里"，那是下一个会说谎的展示位');
  });

  // ═════════════════════ ④ 降级那行：屏幕那份 / 审计那份 ═════════════════════

  test('屏幕那份 · 降级那行不许出现 create-pipeline 与 load_skill（真装配 + 真防腐层）', () async {
    final h = _Harness(loadNames: const ['create-pipeline'], bodyFails: true);
    addTearDown(h.dispose);
    await h.send();

    // 前置：这一趟真降级了（正文没取到），界面上确实有一行告警。
    expect(h.notices, isNotEmpty, reason: '前置：降级必须让用户看见，界面上连一行告警都没有就是藏起来了');
    _degradedNotices = h.notices;
    final joined = h.notices.join(' / ');
    _expectNoInternalName(joined, where: '屏上那行告警');
    expect(joined, isNot(contains(_localOnlyWord)),
        reason: '降级那行不许替这一趟说没问过服务器：$joined');
    // 屏幕那份必须是**我们产的一条数据**：过一遍禁词过滤一个字都不该再变
    // （"上屏前正则删字"是老板定过死规矩的反面 —— 靠删字洗干净的写法在这条上会当场红）。
    expect(ui.agentHuman(joined), joined,
        reason: '这一行是靠上屏前删字才干净的，不是产生时就干净：$joined');
    // 屏幕上那行必须是**工具产的那一条数据**原样搬上来的（同一个常量、同一句话），
    // 不是防腐层或界面自己另写的一句 —— 一条通道上不许有两套话。
    expect(h.notices, contains(agentSkillBodyMissingNotice(AgentSkillSource.server)),
        reason: '屏上那行不是 `agentSkillBodyMissingNotice` 产的那条数据（中途被改写过，'
            '或界面自己编了一句）：${h.notices}');
  });

  testWidgets('屏幕那份 · 真渲染一遍：那行告警上屏零个内部名', (tester) async {
    expect(_degradedNotices, isNotEmpty, reason: '前置：上面那条屏幕判词没抓到告警');
    for (final n in _degradedNotices) {
      final onScreen = await _renderNotice(tester, n);
      expect(onScreen, contains(n), reason: '这行告警压根没渲染到屏幕上，判它就只是判了个字符串：$n');
      for (final line in onScreen) {
        _expectNoInternalName(line, where: '屏上');
      }
    }
  });

  test('审计那份 · 同一次降级的留痕必须仍然带着 load_skill 与技能 id（防顺手删审计）', () async {
    final h = _Harness(loadNames: const ['create-pipeline'], bodyFails: true, withBridge: false);
    addTearDown(h.dispose);
    final res = await h.runDirect();

    expect(res.warnings, isNotEmpty, reason: '正文没取到 = 一次可归因降级，审计那份必须留下');
    final audit = res.warnings.join(' / ');
    expect(audit, contains(kLoadSkillToolName),
        reason: '审计那份丢了 `load_skill` 就没人查得出是哪条路子降的级'
            '（`load_skill_tool.dart:107` 的可归因性）：$audit');
    expect(audit, contains('create-pipeline'),
        reason: '审计那份丢了技能 id 就没人知道是哪一份手册没送达：$audit');
  });

  test('两份数据 · 工具那侧就必须各写各的：审计留 id，屏幕那份零内部名', () async {
    // 不走界面，直接判**工具产出的那两条数据**：屏幕上那行是"屏幕那份"的搬运，不是删字删出来的。
    final skills = SkillProvider(builtin: kBuiltinSkills, server: const [_serverCreatePipeline]);
    skills.remoteBodyLoader = (name) async => null; // 下发没送达 body
    final tool = buildLoadSkillTool(skills: skills, ledger: SkillLoadLedger());
    final r = await tool.execute(const AgentToolCallContext(
        sessionId: 's1', turnIndex: 0, callId: 'c1', args: {'name': 'create-pipeline'}));

    expect(r.isError, isTrue, reason: '正文没取到必须如实报错，不许拿目录摘要冒充');
    expect(r.degradation, isNotNull, reason: '审计那份（可归因）不许省');
    expect(r.degradation!, contains('create-pipeline'),
        reason: '审计那份必须带着技能 id，查事故才认得出是哪一份：${r.degradation}');
    expect(r.degradationNotice, isNotNull,
        reason: '屏幕那份（人话那份）不许省 —— 省了就只能靠"上屏前删字"洗审计那份，'
            '那是老板定过死规矩的反面');
    _expectNoInternalName(r.degradationNotice!, where: '屏幕那份');
    expect(r.degradationNotice, isNot(r.degradation),
        reason: '两条数据其实是同一条 —— 那"分叉"就是假的，屏上迟早又念出内部名');
  });

  // ═════════════════════════ 闸门：六档白名单不许被动过 ═════════════════════════

  test('闸门 · 状态字仍是那六档，白名单没被改动（不新增第七个字）', () {
    // `agentStepTruthLabel` 的取值集合就是六档；白名单是 `agent_layout_compact_test.dart` 的原件。
    // 这一条判的是"这一轮没人为了省事新造一个状态字，也没人往名单里塞字"。
    final nonEmpty = _sixStatusWords.where((w) => w.isNotEmpty).toList();
    expect(_sixStatusWords.toSet().length, nonEmpty.length + 1,
        reason: '六档里出现了同义重复的字（除空串外必须互不相同）：$_sixStatusWords');
    expect(kAllowedStatusWords, containsAll(nonEmpty),
        reason: '六档里的字必须都在白名单里 —— 名单被改窄、或状态字被改成名单外的字，都是这一条的责任');
    expect(kAllowedStatusWords, contains(_localOnlyWord),
        reason: '「$_localOnlyWord」这一档是内置手册那一侧的真话，白名单里不许摘掉它');
  });
}
