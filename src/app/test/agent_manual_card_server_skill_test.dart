// 服务端下发的技能，卡上不许念 raw id（2026-12-02，真机 K40 量到）。
//
// 现场：K40 帧 `tmp/evidence/k40-labels/crops/AO0-1.png` 屏上原文是
//   「翻出 **《create-pipeline》** 这份做法 / 按这份手册往下做」
// 服务端审计同帧 `agent_skill_load {"name":"create-pipeline","rank":150}`。
// 取名链（查实过，全部三跳）：
//   1. `engine/agent_runner.dart:701` —— `skillName` 取的是**模型填的调用参数** `args['name']`
//      （就是内部名），`engine/agent_events.dart:275` `AgentSkillLoaded` 把它原样带出来；
//   2. `agent_bootstrap.dart:630` 转成 `ui/agent_view_model.dart` 的 `StepManualLoaded`；
//   3. `ui/agent_view_model.dart:1775` 交给 `agentManualCardText`，它只认
//      `_kAgentBuiltinManuals` 那三份内置手册（`skills/builtin_skills.dart:104/112/120`），
//      认不出来就 `'《$name》'` 直接上屏（`ui/agent_view_model.dart:568`）。
//   ⇒ 内置三档有中文点名表，**下发档没有名字映射**，于是内部名一路走到了人眼前（§11.5 黑话纪律）。
//
// 服务端返回体里有没有"人话名字"字段？**没有**（证据见下面 `_serverHasNoDisplayName` 那条判词，
// 逐字段核过 `src/server/core/store.js:400-409` 的 `agent_skills` 建表 + `src/server/core/agentskills.js:166`
// 的目录 SELECT + `src/server/api/agent.js:431-434` 的响应体）。所以我们只能退一句
// **不假装知道内容**的中性话：不许出现 raw id、不许出现「本机自带」（那词替打过网络的东西说没出网）、
// 一个字不许提钱，也不许把某个下发技能硬编码成中文名（下发集是运营侧改的）。
//
// 纪律（§6.3）：跑**真装配**（真 `buildAgentEngine` + 真 `SkillProvider` + 真 `RemoteSkillSource`
// 走假 HTTP 出口 + 真 `AgentBridgeSession` + 真 `AgentUiController`），只把最外层「模型回包」与
// 「HTTP 出口」换成假的；定帧一律 `pumpEventQueue()`，**不用** `pumpAndSettle`（步骤流里有无限动画，
// 它会挂死）。比的是我们自己的常量与"屏上出现的字符串集合"，**不**断模型生成的字面串。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_memory.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_offline_copy.dart' show AgentStepTruth;
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/ui/agent_step_tile.dart' show AgentStepTile;
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

/// 真机那条审计里的下发技能（名字与描述都照服务端种子里的原文抄，
/// `src/server/core/agentskills.js:138-139`）—— 目录里只有 name/description/rank/kind，
/// `body` 恒空：正文必须走 `GET /v1/agent/skills/:name`（V35-⑧⑨）。
const AgentSkill _serverCreatePipeline = AgentSkill(
  name: 'create-pipeline',
  description: '编排整条创作流程：意图→简报卡→一次总确认→出曲→可选 MV，何时停在人面前',
  whenToUse: '要把整条流程推进下去时',
  body: '', // 目录不含正文（真装配里由假 HTTP 现取，见 _Harness）
  rank: 150,
  kind: 'orchestrator',
);

/// 第二份下发手册：用来证明"两份没有名字的下发手册并排时，屏上仍然互相分辨得开"。
const AgentSkill _serverMoodToParams = AgentSkill(
  name: 'mood-to-params',
  description: '情绪词到速度、段落的推导顺序与何时不该推',
  whenToUse: '用户只说了个情绪词、要落到参数时',
  body: '',
  rank: 150,
  kind: 'method',
);

/// 正文（`GET /v1/agent/skills/:name` 的返回体形状，照 `api/agent.js:436-443` 的 `skills.load()`）。
const Map<String, String> _serverBodies = {
  'create-pipeline': '第一步确认意图卡，第二步一次总确认，第三步才派单。',
  'mood-to-params': '先归域，再取词典，映射不上就明说没有。',
};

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

/// 真装配：真引擎 + 真技能层 + 真下发源（只有 HTTP 与模型回包是假的）。
class _Harness {
  _Harness({required List<String> loadNames})
      : transport = _ScriptedTransport([
          for (final (i, n) in loadNames.indexed) _loadReply(n, id: 'c$i'),
          _textReply('好，就按这个来。'),
        ]) {
    // 假 HTTP 出口：`GET /v1/agent/skills` 目录 + `GET /v1/agent/skills/:name` 正文。
    // 正文**只有这里能拿到**（目录 `body` 恒空）⇒ 这份手册的字节确实出过网，不是 APK 里带的。
    httpPath = <String>[];
    source = RemoteSkillSource(
      get: (path) async {
        httpPath.add(path);
        if (path == kSkillsCatalogPath) {
          return {
            'rank': 150,
            'skills': [
              for (final s in _serverSkills) {
                'name': s.name,
                'description': s.description,
                'rank': 150,
                'kind': s.kind,
              },
            ],
          };
        }
        if (path.startsWith(kSkillsBodyPathPrefix)) {
          final name = Uri.decodeComponent(path.substring(kSkillsBodyPathPrefix.length));
          final body = _serverBodies[name];
          if (body == null) throw Exception('没有这个技能');
          return {'name': name, 'description': '', 'body': body, 'rank': 150, 'kind': 'method'};
        }
        throw Exception('这条路 App 不该打：$path');
      },
    );
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(maxStepsPerTurn: 6, maxWrapups: 0),
      serverSkills: _serverSkills,
      skillSource: source,
      memoryStore: _FakeMemory(),
      onEvent: (e) {
        engineEvents.add(e);
        if (!ctl.isClosed) ctl.add(e);
      },
    );
    session = bootstrap.AgentBridgeSession(engine: engine, events: ctl.stream);
    vm = ui.AgentUiController(session: session);
  }

  static const List<AgentSkill> _serverSkills = [_serverCreatePipeline, _serverMoodToParams];

  final _ScriptedTransport transport;
  late final RemoteSkillSource source;
  late final List<String> httpPath;
  final engineEvents = <AgentEvent>[];
  final ctl = StreamController<AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  late final bootstrap.AgentBridgeSession session;
  late final ui.AgentUiController vm;

  Future<void> send() async {
    await vm.send('随便来一首');
    await pumpEventQueue();
  }

  ui.AgentStep? stepFor(String toolName) {
    for (final s in vm.snapshot.steps) {
      if (s.toolName == toolName) return s;
    }
    return null;
  }

  Future<void> dispose() async {
    // ignore: invalid_use_of_visible_for_testing_member
    vm.dispose();
    await session.dispose();
    await ctl.close();
  }
}

/// 钱字表（`scripts/verify_agent_ui.mjs` 与 `test/agent_offline_screen_test.dart` 同一口径）。
const List<String> _moneyWords = ['钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣'];

/// 屏幕上出现过的每一个字（Text 正文 + 语义节点），用来演"卡上念了什么"。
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

/// 把一张真步骤卡渲染出来，回屏上出现的字符串集合。
/// 只 `pump()` 定帧，不 `pumpAndSettle`（步骤流里有转个不停的进度动画，后者会挂死）。
Future<List<String>> _renderStep(WidgetTester tester, ui.AgentStep step) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: SingleChildScrollView(child: AgentStepTile(step: step))),
  ));
  await tester.pump(const Duration(milliseconds: 50));
  return _screenTexts(tester);
}

void main() {
  // ───────────────────── ① 真装配：下发技能的卡不许念 raw id ─────────────────────

  test('真装配 · 装载一份服务端下发的做法：卡上不许出现 raw id', () async {
    final h = _Harness(loadNames: const ['create-pipeline']);
    addTearDown(h.dispose);
    await h.send();

    // 前置：这一轮真的装载过一次、而且正文是从下发那条路取回来的（打过 `GET /v1/agent/skills/:name`）。
    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded, hasLength(1), reason: '前置：这一轮真跑了一次 load_skill 并回了正文');
    expect(loaded.single.skillName, 'create-pipeline');
    expect(h.httpPath, contains(skillBodyPath('create-pipeline')),
        reason: '前置：正文确实出过网 —— 于是这张卡更没资格说它"没问过服务器"');

    final step = h.stepFor(kLoadSkillToolName);
    expect(step, isNotNull, reason: '真跑过 load_skill，步骤行必须存在');

    // 判词（真机 K40 帧 AO0-1 那一格）：屏上不许出现内部名。
    expect(step!.label, isNot(contains('create-pipeline')),
        reason: '内部名《create-pipeline》被直接念给了用户（§11.5 黑话纪律）—— '
            '下发档没有中文点名表，兜底句必须一条不撒谎的话，而不是 raw id');
    expect(step.detail ?? '', isNot(contains('create-pipeline')),
        reason: '结果行同样不许念内部名');
    // 也不许退化成"还不知道是哪一份"的那句通用话（那张卡的点名纪律，判词 F/G）。
    expect(step.label, isNot(kLoadSkillActivityLabel),
        reason: '通用句只归"没拿到真名"那一段；这里真名拿到了，只是它不能上屏');
    // 「本机自带」是替打过网络的东西说没出网（2e989be 定过案），这张卡一个字都不许带。
    expect('${step.label}${step.detail}', isNot(contains('本机自带')));
    // 零钱字（产品红线，v5.9.8 同口径）。
    for (final w in _moneyWords) {
      expect('${step.label}${step.detail}', isNot(contains(w)),
          reason: '下发技能的卡上出现了钱字样「$w」');
    }
    // 禁词过滤不许把这句改成第三句（否则代码里一句、屏上另一句）。
    expect(ui.agentHuman(step.label), step.label, reason: '这张卡的标题过了一遍禁词过滤就变了样');
  });

  testWidgets('定帧渲染 · 那张卡渲染到屏幕上，屏上零个 raw id', (tester) async {
    // 这一条只判**渲染出来的那几行字**（真装配那两半在上面的 `test()` 里跑：`testWidgets` 是
    // 假时钟，那里头 `pumpEventQueue` 抽不干净真异步，引擎的回合会挂死 —— 所以这里定帧喂事件）。
    final card = ui.agentManualCardText('create-pipeline');
    final step = ui.AgentStep(
      id: 'k1',
      label: card.label,
      detail: card.detail,
      state: ui.AgentStepState.skipped,
      // 状态字这里给的是 `localOnly`，只是**这张卡今天渲染时右侧念什么**的一个占位 ——
      // 本文件判的是"卡面零 raw id"，与右侧那几个字无关。
      // （2026-12-02 更新：reducer 已不再把这张卡硬写成 `localOnly`，改按"这一趟真打过
      //  GET /v1/agent/skills/:name 没有"点档，判据 `engine/agent_offline_copy.dart:agentManualStepTruth`，
      //  判词 `test/agent_manual_card_status_truth_test.dart`。这里不跟着改，是为了让本文件
      //  继续判它自己那件事：卡面上一个 raw id 都不许有。）
      truth: AgentStepTruth.localOnly,
      toolName: kLoadSkillToolName,
    );
    final onScreen = await _renderStep(tester, step);
    expect(onScreen, isNotEmpty, reason: '连一行都没渲染，"屏上没念 raw id"就只是没测');
    for (final line in onScreen) {
      expect(line, isNot(contains('create-pipeline')), reason: '屏幕上念了内部名：$line');
      expect(line, isNot(contains('skill')), reason: '屏幕上念了黑话：$line');
    }
  });

  test('真装配 · 两份没有名字的下发手册并排，屏上必须互相分辨得开', () async {
    final h = _Harness(loadNames: const ['create-pipeline', 'mood-to-params']);
    addTearDown(h.dispose);
    await h.send();

    final loaded = h.engineEvents.whereType<AgentSkillLoaded>().toList();
    expect(loaded.map((e) => e.skillName), ['create-pipeline', 'mood-to-params'],
        reason: '前置：这一轮真翻了两份下发手册');

    // 只留**最近**那张卡的文案：本文件判的是"两份不许念成一模一样"，
    // 旧的那张在改名前念过通用句（判词 A 的既有纪律），不参与比较。
    final cards = h.vm.snapshot.steps
        .where((s) => s.toolName == kLoadSkillToolName)
        .map((s) => '${s.label}|${s.detail ?? ''}')
        .toList();
    expect(cards.length, 2, reason: '前置：屏上并排两张卡');
    expect(cards.toSet(), hasLength(2),
        reason: '两份手册念了完全一样的一句话 —— raw id 不许上屏，但也不许退化成'
            '"不知所谓"：两张卡必须分辨得开（老板那句「不知所谓」的正解）');
    for (final c in cards) {
      expect(c, isNot(contains('create-pipeline')), reason: '卡上念了内部名：$c');
      expect(c, isNot(contains('mood-to-params')), reason: '卡上念了内部名：$c');
    }
  });

  // ─────────────── ② 兜底句本身：三档来源各说各的实话（纯函数判词） ───────────────

  test('agentManualCardText · 认不出来的名字一律不许把 raw id 排进句子', () {
    // 不传来源 = 装配没告诉我们这份从哪儿来：既不许念 raw id，也不许替它认领任何来路。
    for (final name in ['create-pipeline', 'mood-to-params', 'bridge-tone']) {
      for (final deduped in [false, true]) {
        final card = ui.agentManualCardText(name, deduped: deduped);
        final text = '${card.label}${card.detail}';
        expect(text, isNot(contains(name)),
            reason: '$name 的内部名直接排进了给用户看的句子：${card.label} / ${card.detail}');
        expect(text, isNot(contains('本机自带')), reason: '"本机自带"替打过网络的东西说没出网：$text');
        expect(text, isNot(contains('《')), reason: '书名号里只能放我们真知道的人话名字，raw id 不许进：$text');
        expect(text, isNot(contains('》')));
        for (final w in _moneyWords) {
          expect(text, isNot(contains(w)), reason: '卡上出现钱字样「$w」：$text');
        }
        expect(ui.agentHuman(card.label), card.label, reason: '禁词过滤改了这句兜底话：${card.label}');
        expect(ui.agentHuman(card.detail), card.detail, reason: '禁词过滤改了这句兜底话：${card.detail}');
      }
    }
  });

  // ─────────────── ② 兜底句的 `source` 档：三档来源各说各的实话 ───────────────
  //
  // 判的是 `agentManualCardText` 的 `source` 入参（2026-12-02 为修这条 raw id 才加的）：
  // 卡要说得出"是哪一份"，而内部名不许上屏，于是"来路"是这一跳唯一还能诚实说出口的信息。

  test('agentManualCardText · 来路只说我们真知道的：下发 ≠ App 里带着 ≠ 不知道', () {
    final server =
        ui.agentManualCardText('create-pipeline', source: AgentSkillSource.server);
    expect(server.label, contains('服务端'),
        reason: '下发档必须说清这份是服务端给的（这是真话，也是内部名之外唯一还能说出口的"是哪一份"）：'
            '${server.label}');
    expect(
        ui.agentManualCardText('create-pipeline',
                deduped: true, source: AgentSkillSource.server)
            .label,
        contains('服务端'),
        reason: '去重那一档也得说清是哪一层，否则并排两张卡又念成同一句含糊话');

    final bundled =
        ui.agentManualCardText('a-builtin-not-mapped', source: AgentSkillSource.builtin);
    expect(bundled.label, isNot(contains('服务端')),
        reason: '内置的东西说成服务端给的 = 替它编了一次出网：${bundled.label}');
    expect(bundled.label, contains('App 里带着'),
        reason: '内置那一层的"没名字"档也得说清它是 APK 带着的：${bundled.label}');

    final unknown = ui.agentManualCardText('whatever-name');
    expect(unknown.label, isNot(contains('服务端')),
        reason: '来路不知道就别替它认下来路（不撒谎纪律：宁可含糊）：${unknown.label}');
    expect(unknown.label, isNot(contains('App 里带着')),
        reason: '来路不知道也不许说它随 APK 带着：${unknown.label}');
    expect(unknown.label, isNot(contains('用户')),
        reason: '来路不知道更不许替用户认领：${unknown.label}');
  });

  test('agentManualCardText · 并排的"没名字"做法靠序号分辨（而不是靠 raw id）', () {
    String labelOf(int? n, {bool deduped = false}) => ui.agentManualCardText('create-pipeline',
            deduped: deduped, source: AgentSkillSource.server, unnamedOrdinal: n)
        .label;
    final first = labelOf(1);
    final second = labelOf(2);
    expect(first, isNot(contains('第')), reason: '只有一份时不必报序号，念着啰嗦：$first');
    expect(second, isNot(first), reason: '两份念同一句 = 摘掉 raw id 之后又回到「不知所谓」');
    expect(second, contains('第 2 份'), reason: '第二份必须自己说得出排第几：$second');
    // 序号只许是个光秃秃的序号：步骤流跨回合不清屏（`TurnStarted` 那一档把旧卡标成"没等到结果"
    // 但整份列表留着），所以 reducer 数的是这份**会话**里的第几份 —— 写成"这一轮"就是替一个
    // 我们没保证的范围背书，那是另一种会说谎的展示位。
    expect(second, isNot(contains('这一轮')), reason: '序号里的范围词是我们没保证的：$second');
    expect(second, isNot(contains('今天')), reason: '序号里的范围词是我们没保证的：$second');
    expect(second, isNot(contains('create-pipeline')));
    expect(labelOf(2, deduped: true), isNot(labelOf(1, deduped: true)),
        reason: '两份都已翻过时也不许念成一模一样');
  });

  test('真装配 · 卡上那句 == 下发档那句，来路是真技能层给的（不是界面自己猜的）', () async {
    final h = _Harness(loadNames: const ['create-pipeline']);
    addTearDown(h.dispose);
    await h.send();
    final step = h.stepFor(kLoadSkillToolName);
    expect(step, isNotNull);
    // 前置：装配这边 `create-pipeline` 确实挂在**服务端那一层**（rank 150，`SkillProvider._tag` 打的）。
    expect(h.engine.skills.byName('create-pipeline')?.source, AgentSkillSource.server,
        reason: '前置：这份是下发技能（内置与下发在屏上是两句话，来源判错了这条就白测）');
    expect(
        step!.label,
        ui.agentManualCardText('create-pipeline', source: AgentSkillSource.server).label,
        reason: '屏上那句必须由 `agentManualCardText` 的下发档产出 —— 来路走 `agent_bootstrap.dart` '
            '现问真技能层，界面不许自己猜（比的是常量，不是模型生成的字面串）');
  });

  test('真装配 · 两份并排时第二张卡自己报"第 2 份"', () async {
    final h = _Harness(loadNames: const ['create-pipeline', 'mood-to-params']);
    addTearDown(h.dispose);
    await h.send();
    final labels = h.vm.snapshot.steps
        .where((s) => s.toolName == kLoadSkillToolName)
        .map((s) => s.label)
        .toList();
    expect(labels.length, 2, reason: '前置：屏上并排两张卡');
    expect(labels[0], isNot(contains('第 2 份')), reason: '第一份不必报序号：${labels[0]}');
    expect(labels[1], contains('第 2 份'),
        reason: '第二份必须与第一份分辨得开（内部名不许上屏，序号就是唯一的区分）：${labels[1]}');
  });

  testWidgets('定帧渲染 · 下发档那张卡上屏：零个 raw id、零个黑话，且真说得出"服务端给的"',
      (tester) async {
    final card =
        ui.agentManualCardText('create-pipeline', source: AgentSkillSource.server);
    final step = ui.AgentStep(
      id: 'k1',
      label: card.label,
      detail: card.detail,
      state: ui.AgentStepState.skipped,
      // 同上：状态字在这里只是渲染占位，本文件判的是卡面零 raw id + 真说得出"服务端给的"。
      // 右侧那几个字今天由 `agentManualStepTruth` 按"这一趟出过网没有"点档，
      // 判词在 `test/agent_manual_card_status_truth_test.dart`（那里钉的是屏上，不是这里）。
      truth: AgentStepTruth.localOnly,
      toolName: kLoadSkillToolName,
    );
    final onScreen = await _renderStep(tester, step);
    expect(onScreen, isNotEmpty, reason: '一行都没渲染出来，"屏上没念 raw id"就只是没测');
    for (final line in onScreen) {
      expect(line, isNot(contains('create-pipeline')), reason: '屏幕上念了内部名：$line');
      expect(line, isNot(contains('skill')), reason: '屏幕上念了黑话：$line');
    }
    expect(onScreen.any((l) => l.contains('服务端')), isTrue,
        reason: '这张卡得在屏上真说得出"这份是服务端给的"，不只是代码里那句：$onScreen');
  });

  test('agentManualCardText · 内置三份照旧点名，且内置集一份都不许漏进兜底档', () {
    for (final s in kBuiltinSkills) {
      final card = ui.agentManualCardText(s.name);
      expect(card.label, contains('《'),
          reason: '${s.name} 是 APK 内置手册，却落进了"没有名字"那一档 —— 内置点名表漏了它');
      expect(card.label, isNot(contains(s.name)), reason: '内置点名句里不许夹内部名：${card.label}');
      expect(card.detail, isNotEmpty);
      // 「本机自带」这句话归状态字，不归卡片文案（`engine/agent_offline_copy.dart:58`）。
      expect('${card.label}${card.detail}', isNot(contains('本机自带')));
    }
  });

  test('agentManualCardText · 去重那一档不许说"又翻出一份"', () {
    final deduped = ui.agentManualCardText('create-pipeline', deduped: true);
    expect(deduped.detail, contains('没取新东西'),
        reason: '去重命中 = 这一趟什么都没新取，卡上还得这么说：${deduped.detail}');
  });

  // ───────────────── ③ 服务端有没有"人话名字"字段（判词的证据本身） ─────────────────

  test('证据 · 服务端下发体里没有给人看的名字字段，端侧也不许自己硬编一个', () {
    final store = File('../../src/server/core/store.js');
    final core = File('../../src/server/core/agentskills.js');
    final api = File('../../src/server/api/agent.js');
    for (final f in [store, core, api]) {
      expect(f.existsSync(), isTrue, reason: '判词要在服务端源码里数一遍字段，找不到 ${f.path}');
    }
    // 建表：agent_skills 的列里没有任何 title/label/display_name。
    final table = store.readAsStringSync();
    final ddl = table.substring(table.indexOf('CREATE TABLE IF NOT EXISTS agent_skills'));
    final cols = RegExp(r'^\s*([a-z_]+)\s+(?:TEXT|INTEGER)', multiLine: true)
        .allMatches(ddl.substring(0, ddl.indexOf(');')))
        .map((m) => m.group(1))
        .toSet();
    expect(cols, containsAll(<String>['name', 'description', 'body', 'rank', 'kind']));
    for (final forbidden in ['title', 'label', 'display_name', 'display', 'caption', 'human_name']) {
      expect(cols, isNot(contains(forbidden)),
          reason: '服务端 agent_skills 表里出现了给人看的名字列「$forbidden」—— '
              '那这条判词就该改成"用服务端给的中文名"，请连同本文件一起改');
    }
    // 目录响应：SELECT 的字段集合（`api/agent.js:431-434` 原样把 `skills.catalog()` 递出去）。
    final catalogSelect = RegExp(r'SELECT\s+([a-z,]+)\s+FROM agent_skills WHERE enabled=1 AND delivered=1')
        .firstMatch(core.readAsStringSync());
    expect(catalogSelect, isNotNull, reason: '目录那条 SELECT 换了写法，判词得跟着改（也说明下发字段可能变了）');
    expect(catalogSelect!.group(1)!.split(','), unorderedEquals(['name', 'description', 'rank', 'kind']));

    // 端侧解析：`fetchCatalog` 读的字段里也不许有 display/title —— 有了就必须用它（不硬编码）。
    final client = File('lib/features/agent/skills/remote_skill_source.dart').readAsStringSync();
    for (final forbidden in ['title', 'display_name', 'display', 'label']) {
      expect(client, isNot(contains("raw['$forbidden']")),
          reason: '端侧已经在读「$forbidden」了，卡上却还在念 raw id —— 取名链得改到那一支');
    }
    // 下发集是运营侧改的：端侧不许把某个下发技能名硬编码成中文名。
    final vmSrc = File('lib/features/agent/ui/agent_view_model.dart').readAsStringSync();
    final mapBlock = vmSrc.substring(vmSrc.indexOf('_kAgentBuiltinManuals'));
    for (final serverName in _serverBodies.keys) {
      expect(mapBlock, isNot(contains("'$serverName'")),
          reason: '$serverName 是服务端下发的技能，写进内置点名表 = 下一个会说谎的展示位'
              '（下发集会换，硬编码的中文名迟早对不上内容）');
    }
  });
}
