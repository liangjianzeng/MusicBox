// 智能体步骤文案：把「一条通道一个字符串」推广到剩下四条通道（2026-12-01）。
//
// 形状照 `6912ad1`（`knowledge.web_search` 那条）抄，判词也照 `test/agent_web_search_label_test.dart`：
// 真跑一次工具时上屏的是**工具自带的** `activityLabel`（链路
// `engine/agent_runner.dart:653` `AgentToolStarted.userLabel` → `agent_bootstrap.dart:601` 原样填进
// `AgentToolCall.label` → `ui/agent_view_model.dart:1652`「label 非空优先」），而
// `ui/agentHumanToolLabel` 那张表只对"没有引擎 label 的步骤"兜底。上一轮查出还有三条通道在表里
// 另写了一句 —— 对真工具调用它就是**死代码**：屏幕念一句、代码里写着另一句，读代码的人以为屏幕上
// 会出现后者而它永远不出现（"会说谎的展示位"）。本轮按同一口径收口：
//
//   | 通道 | 唯一真源（工具自己那一侧） | 当年分叉出来的死字（已删） |
//   |---|---|---|
//   | `library.search` | `tools/query_tools.dart` `kLibrarySearchActivityLabel` | 「我去曲库里找了一下」 |
//   | `catalog.lookup` | `tools/query_tools.dart` `kCatalogLookupActivityLabel` | 「我核对了能用的说法」 |
//   | `memory.write` | `tools/memory_tools.dart` `kMemoryWriteActivityLabel` | 「我记下了你的偏好」 |
//   | `load_skill` | `tools/load_skill_tool.dart` `kLoadSkillActivityLabel` | 「翻出本机自带的一份做法」 |
//
// `load_skill` 那条**另外**判一件事：卡片最终念的是点名那一句（`翻出《曲风配方》这份做法`，
// `ui/agentManualCardText` 独家），它与通用那句是**刻意两套**（见 `判词 G`）。旧注释里"同屏三张卡
// 念同一句 = 不知所谓"作为"表里再留一句通用话"的理由已查实**不再成立**（三份 ⇒ N 份、收起态只摆
// 一条、成功的卡会被逐张点名），所以那条也并成了一处 —— 证据写在 `判词 F` 里。
//
// 判词纪律（§6.3）：跑真装配（真 `buildAgentEngine` 注册的真工具 + 真 `AgentBridgeSession`
// + 真 `AgentUiController`），只把最外层「模型回包」与「数据出口」换成假的。比较的是**常量**，
// 不是模型生成的字面串（真机上题干选项三轮漂移过，模型写什么归模型管）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_memory.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_tool.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/builtin_skills.dart';
import 'package:musicbox/features/agent/skills/skill_provider.dart';
import 'package:musicbox/features/agent/tools/knowledge_web_search_tool.dart';
import 'package:musicbox/features/agent/tools/load_skill_tool.dart';
import 'package:musicbox/features/agent/tools/memory_tools.dart';
import 'package:musicbox/features/agent/tools/query_tools.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// ────────────────────────── 假的模型回包 / 假的数据出口 ──────────────────────────

/// 按脚本吐模型回包（形状与 `test/agent_web_search_label_test.dart` 同一个）。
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

AgentLlmReply _toolReply(String name, String argsJson, {required String id}) => AgentLlmReply(
      content: '',
      toolCalls: [AgentToolCallDto(id: id, name: name, argumentsJson: argsJson)],
      finishReason: AgentFinishReason.toolCalls,
      usage: const AgentUsage(promptTokens: 100, completionTokens: 20),
    );

AgentLlmReply _textReply(String t) => AgentLlmReply(
      content: t,
      finishReason: AgentFinishReason.stop,
      usage: const AgentUsage(promptTokens: 120, completionTokens: 40),
    );

/// 假的偏好出口（`GET/PUT/DELETE /v1/agent/memory` 的形状）。这里只要求"写这条能成"，
/// 本文件判的是**这一步叫什么**，不是画像内容。
class _FakeMemory implements AgentMemoryStore {
  _FakeMemory();
  final writes = <String, String>{};
  int loads = 0;

  @override
  Future<List<AgentMemoryEntry>> load() async {
    loads++;
    return const [];
  }

  @override
  Future<MemoryWriteResult> write({
    required String key,
    required String value,
    String source = 'agent',
  }) async {
    writes[key] = value;
    return MemoryWriteResult(ok: true, key: key);
  }

  @override
  Future<bool> remove(String key) async => writes.remove(key) != null;

  @override
  bool get unreachable => false;
}

WebSearchGateway _fakeGateway() => (q) async => const WebSearchOutcome(
      ok: true,
      results: [
        WebSearchHit(title: '深夜歌单', url: 'https://example.com/night', snippet: '适合深夜的安静曲子'),
      ],
      domains: {'moods': ['安静']},
      queryHash: 'h_ws',
    );

/// 一份**服务端下发**的手册（用来把"三张卡"这个说法钉成事实：份数是 N，不是三）。
const List<AgentSkill> _serverSkills = [
  AgentSkill(
    name: 'bridge-tone',
    description: '桥段处怎么收尾',
    whenToUse: '副歌接第二段时',
    body: '桥段收尾三条。',
    rank: 100, // 装配时由 SkillProvider 按来源重打 rank（服务端 = 150）
  ),
];

/// 真装配脚手架：真引擎（上面这些通道都由真 `buildAgentEngine` 注册）+ 真防腐层 + 真界面控制器。
class _Harness {
  _Harness({required String toolName, required String argsJson})
      : transport = _ScriptedTransport([
          _toolReply(toolName, argsJson, id: 'c_$toolName'),
          _textReply('好，就按这个来。'),
        ]) {
    engine = buildAgentEngine(
      transport: transport,
      config: const AgentEngineConfig(maxStepsPerTurn: 4, maxWrapups: 0).withWebSearch(true),
      // 工具全部由**真装配**注册（`agent_config.dart:435-462`），于是上屏那句就是工具自带那句
      // —— 不是我手搓的一份 `AgentTool`。
      webSearch: _fakeGateway(),
      librarySearch: (_, __) async => const [
        {'id': 'w1', 'title': '夜航', 'lyrics': '深夜的跑道'}
      ],
      jobStatus: (_) async => const {'state': 'queued'},
      catalogLookup: () async => const {
        'moods': ['安静', '深夜'],
        'genres': ['流行'],
        'style_words': ['慵懒'],
        'voice': ['女声'],
      },
      intentRead: (_) async => const {'id': 'i1', 'mood': '安静'},
      memoryStore: memory,
      serverSkills: _serverSkills,
      onEvent: (e) {
        engineEvents.add(e);
        if (!ctl.isClosed) ctl.add(e);
      },
    );
    session = bootstrap.AgentBridgeSession(engine: engine, events: ctl.stream);
    vm = ui.AgentUiController(session: session);
    // 顶部那一行（计时条旁边）也跟着换话：它与步骤行是两个展示位，不许各说一套。
    // 同时记下每个步骤**曾经**念过的每一句：`load_skill` 那类卡片中途会被改名，
    // "刚开那一瞬念的是通用那句"只有在这里才取得到（见判词 A）。
    vm.addListener((_) {
      topLines.add(vm.snapshot.activityLabel);
      for (final s in vm.snapshot.steps) {
        (seenLabels[s.toolName] ??= <String>[]).add(s.label);
      }
    });
  }

  final _ScriptedTransport transport;
  final _FakeMemory memory = _FakeMemory();
  final engineEvents = <AgentEvent>[];
  final topLines = <String?>[];
  final seenLabels = <String, List<String>>{};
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

/// 会话自己造出来的步骤（没有引擎带来的 label）—— 兜底对照表唯一还有活干的那条通道。
class _SelfMadeSession implements ui.AgentSession {
  final _ctl = StreamController<ui.AgentEvent>.broadcast(sync: true);
  final _hold = Completer<void>();
  @override
  Stream<ui.AgentEvent> get events => _ctl.stream;
  @override
  Future<void> send(String text) async {
    _ctl.add(const ui.TurnStarted(turnId: 1));
    await _hold.future;
  }

  void finish() {
    if (!_hold.isCompleted) _hold.complete();
  }

  void emit(ui.AgentEvent e) => _ctl.add(e);
  @override
  Future<void> answer(int qIdx, int? optionIdx) async {}
  @override
  Future<void> skipQuestion(int qIdx) async {}
}

/// 走一遍兜底路径（没有引擎 label 的步骤），回屏幕念出来的那句。
Future<String> _fallbackRenderedLabel(String toolName) async {
  final session = _SelfMadeSession();
  final vm = ui.AgentUiController(session: session);
  addTearDown(() {
    // ignore: invalid_use_of_visible_for_testing_member
    vm.dispose();
    session.finish();
  });
  final pending = session.send('随便');
  await pumpEventQueue();
  // label 缺省 = 走兜底那一档（真工具调用**不**走这条路，label 非空优先）。
  session.emit(ui.ToolCallRequested(ui.AgentToolCall(id: 'c_no_label_$toolName', name: toolName)));
  await pumpEventQueue();
  final step = vm.snapshot.steps.single;
  expect(step.toolName, toolName);
  final rendered = step.label;
  session.finish();
  await pending;
  return rendered;
}

// ────────────────────────────── 源码侧的"只有一处"机检 ──────────────────────────────

String _stripComments(String src) {
  final noBlock = src.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '');
  final out = <String>[];
  for (final line in noBlock.split('\n')) {
    final i = line.indexOf('//');
    out.add(i < 0 ? line : line.substring(0, i));
  }
  return out.join('\n');
}

/// `lib/` 下所有 Dart 源（去掉注释后的正文），键是相对 `src/app` 的路径。
Map<String, String> _libBodies() {
  final root = File('lib').absolute.parent; // 测试的工作目录就是 `src/app`
  final dir = Directory('${root.path}/lib');
  expect(dir.existsSync(), isTrue, reason: '判词要在源码里数一遍，找不到 $dir 就是判词自己失效了');
  return {
    for (final f in dir.listSync(recursive: true).whereType<File>())
      if (f.path.endsWith('.dart'))
        f.path.substring(root.path.length + 1): _stripComments(f.readAsStringSync())
  };
}

/// 钱字表（老大定的红线，`test/agent_web_search_toggle_test.dart` 同一口径）：
/// 步骤文案里一个字都不许出现钱/账本类字样，也不许暗示"能用几次"。
const List<String> _moneyWords = ['钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣'];

/// 一条通道的四判词（A/B/C/D + 钱字表 E），照 `6912ad1` 的形状生成。
///
/// [buildTool] 必须是**真 builder**（真 `AgentTool`，不是手搓的一份），否则判词 C 就是在判我自己。
///
/// [forkAllowed]：某条当年分叉出来的死字**允许**在哪些文件里还剩几处。缺省是"一处都不许留"。
/// 今天只有一条例外：`memory.write` 的旧句「我记下了你的偏好」与 `memory_set` 那行同字，
/// 而那 8 行"端上没有对应工具"的表项本轮**只判不动**（见汇报），所以允许它在那一个文件里
/// 剩**恰好一处** —— 多一处（比如谁又把它引到别处去）就红。
void _declareChannel({
  required String label,
  required String toolName,
  required String canonical,
  required String deadFork,
  required String ownerFile,
  required String argsJson,
  required AgentTool Function() buildTool,
  Map<String, int> forkAllowed = const {},

  /// 这一步**最终**该念的那句（默认就是单一真源那句）。
  /// 只有 `load_skill` 传它：那张卡在结果回来时会被逐张点名（见 `判词 F`），
  /// 通用那句只管"还不知道是哪一份"的那一段。
  String Function()? finalLabel,
}) {
  group('$label · 一条通道一个字符串（真工具调用 vs 兜底表渲染出同一句）', () {
    test('判词 A · 真工具调用路径：步骤行与顶部那一行都是这一句', () async {
      final h = _Harness(toolName: toolName, argsJson: argsJson);
      addTearDown(h.dispose);
      await h.send();

      // 引擎那一跳确实带着工具自带的人话出来（这条断了，界面那张表就会"接管"这一格）。
      final started = h.engineEvents.whereType<AgentToolStarted>().toList();
      expect(started, hasLength(1), reason: '前置：这一轮真跑了一次 $label 工具调用');
      expect(started.single.toolName, toolName);
      expect(started.single.userLabel, canonical,
          reason: '引擎交给界面的就是常量那一句 —— 不许在这里另拼一句');

      final step = h.stepFor(toolName);
      expect(step, isNotNull, reason: '真跑过工具，步骤行必须存在');
      // 这一步**曾经**念过单一真源那一句（`load_skill` 那类中途改名的卡，念它的是
      // "还不知道是哪一份"的那一段；其余通道这里就是最终那一格）。
      expect(h.seenLabels[toolName] ?? const <String>[], contains(canonical),
          reason: '屏幕上出现过的那些句里必须有单一真源那一句（比较常量，不是硬编码字面串）');
      expect(step!.label, finalLabel?.call() ?? canonical,
          reason: finalLabel == null
              ? '屏幕上那一行最终念的必须是单一真源那一句'
              : '这一步最终念点名句（见判词 F），通用句只许出现在改名之前那一瞬');
      expect(h.topLines, contains(canonical),
          reason: '顶部那一行在同一时刻也是这一句 —— 两个展示位不许各说一套');
    });

    test('判词 B · 兜底路径（没有引擎 label 的步骤）：与判词 A 同一句', () async {
      expect(await _fallbackRenderedLabel(toolName), canonical,
          reason: '兜底表必须与工具引用同一个常量；过去它在这里另写了一句，于是两套话');
      expect(ui.agentHumanToolLabel(toolName), canonical);
    });

    test('判词 C · 工具自带的那句 == 兜底那句 == 禁词过滤后那句', () {
      final tool = buildTool();
      expect(tool.name, toolName, reason: '前置：拿的是这条通道自己的真工具');
      expect(tool.activityLabel, canonical,
          reason: '工具不许自带另一套话；这句话只有 $ownerFile 那一处可改');
      expect(ui.agentHumanToolLabel(toolName), tool.activityLabel,
          reason: '两条通道渲染出的是同一句 —— 少这一条，就又是"两处写了两套话"');
      // 上屏前还要过一遍禁词过滤；过滤若动了这句话，两条通道就会渲染成两样（自证一下）。
      expect(ui.agentHuman(tool.activityLabel), canonical,
          reason: '禁词过滤不许把这一句改成第三句');
    });

    test('判词 E · 这句话里没有钱字表里的字样', () {
      expect(canonical, isNotEmpty);
      for (final w in _moneyWords) {
        expect(canonical, isNot(contains(w)), reason: '步骤文案不许念钱/账本类的字：出现「$w」');
      }
    });

    test('判词 D · 源码里这条通道只剩一处定义（当年分叉的那句不许回来）', () {
      final bodies = _libBodies();

      final forkHits = <String, int>{};
      final canonHits = <String, int>{};
      bodies.forEach((path, body) {
        final f = body.split(deadFork).length - 1;
        if (f > 0) forkHits[path] = f;
        final n = body.split(canonical).length - 1;
        if (n > 0) canonHits[path] = n;
      });

      // 允许的例外必须逐文件对数：多一处（谁把死字又引到别处）就红。
      expect(forkHits, forkAllowed,
          reason: '$deadFork 是当年分叉出来的那一句，它对真工具调用是死代码，'
              '只许留在 [$forkAllowed] 这几处（本轮"只判不动"的历史包袱行），不许以任何形式扩散：$forkHits');
      expect(canonHits.keys.toList(), [ownerFile],
          reason: '这句话只许住在单一真源那一处（工具与兜底表都引用常量，不再各写一份）：$canonHits');
      expect(canonHits.values.single, 1, reason: '同一文件里也不许复制两份');
    });
  });
}

void main() {
  _declareChannel(
    label: 'library.search',
    toolName: kLibrarySearchToolName,
    canonical: kLibrarySearchActivityLabel,
    deadFork: '我去曲库里找了一下',
    ownerFile: 'lib/features/agent/tools/query_tools.dart',
    argsJson: '{"keyword":"深夜"}',
    buildTool: () => buildLibrarySearchTool(search: (_, __) async => const []),
  );

  _declareChannel(
    label: 'catalog.lookup',
    toolName: kCatalogLookupToolName,
    canonical: kCatalogLookupActivityLabel,
    deadFork: '我核对了能用的说法',
    ownerFile: 'lib/features/agent/tools/query_tools.dart',
    argsJson: '{"domain":"all"}',
    buildTool: () => buildCatalogLookupTool(catalog: () async => const {'moods': ['安静']}),
  );

  _declareChannel(
    label: 'memory.write',
    toolName: kMemoryWriteToolName,
    canonical: kMemoryWriteActivityLabel,
    deadFork: '我记下了你的偏好', // 与表里 `memory_set` 那行同字 —— 那行本轮只判不动，见 forkAllowed
    ownerFile: 'lib/features/agent/tools/memory_tools.dart',
    argsJson: '{"key":"tempo_pref","value":"偏好 92 bpm 左右"}',
    buildTool: () => buildMemoryWriteTool(memory: _FakeMemory()),
    // 「memory_set」是方案 v5.5.16 抄上游 TongYi-Lite 的名字，端侧/服务端都没有这个工具
    // （`src/server` 0 命中，端侧走的是 `memory.write` / `memory.forget`）—— 那行是历史包袱，
    // 本轮只判不动，故允许这一处；表里 `memory.write` 那一行必须改引用常量。
    forkAllowed: const {'lib/features/agent/ui/agent_view_model.dart': 1},
  );

  _declareChannel(
    label: 'load_skill',
    toolName: kLoadSkillToolName,
    canonical: kLoadSkillActivityLabel,
    deadFork: '翻出本机自带的一份做法',
    ownerFile: 'lib/features/agent/tools/load_skill_tool.dart',
    argsJson: '{"name":"genre-recipe"}',
    buildTool: () => buildLoadSkillTool(skills: SkillProvider(builtin: kBuiltinSkills), ledger: SkillLoadLedger()),
    // 这张卡在结果回来时被点名（`ui/agent_view_model.dart:1746` → `agentManualCardText`），
    // 所以"最终那格"念的是点名句；通用那句只归"还不知道是哪一份"那一段（判词 A/G/F 各钉一段）。
    finalLabel: () => ui.agentManualCardText('genre-recipe').label,
  );

  // ─────────────── load_skill 特有：通用句 vs 点名句是**刻意两套** ───────────────
  //
  // 这才是这条通道今天真正"刻意分叉"的那一对（不是"工具 vs 兜底表"那一对）。旧注释拿
  // "同屏三张卡念同一句 = 不知所谓"当"表里再留一句通用话"的理由，2026-12-01 逐条查实：
  //  · **份数不是三**：内置集是 3 份（`skills/builtin_skills.dart:104/112/120`），但 2026-12-01 起
  //    服务端下发层真合进来了（`skills/agent_skills_refresh.dart`，`agent_config.dart:483`
  //    每步现取），屏上可能是 N 张 —— "三"这个字已经不成立（本判词用一份下发手册当场证它一下）；
  //  · **同屏并排**要用户先点「看」：收起态只摆「最近有动静的一条 (+钉住的 job 那一条)」，
  //    `ui/agent_step_tile.dart:505-511`；
  //  · **成功的卡不会念同一句**：结果回来时被逐张点名（`ui/agent_view_model.dart:1742-1760`
  //    走 `agentManualCardText`），三张并排念的是三份不同的名字；只有**结果没回来 / 正文没取到**
  //    的卡才一直念通用那句（`engine/agent_runner.dart:696` 只在 `!result.isError` 时补真名）。
  // 结论：那对死字并掉了；**保留**的分叉是「通用句（工具侧）vs 点名句（`agentManualCardText`）」，
  // 由下面两条判词钉住，谁也不许把它们改成一样。
  group('load_skill · 通用句与点名句刻意两套（老板那句「不知所谓」的正解）', () {
    test('判词 F · 真跑一次 load_skill：卡最终念的是点名那一句，不是通用那一句', () async {
      final h = _Harness(toolName: kLoadSkillToolName, argsJson: '{"name":"genre-recipe"}');
      addTearDown(h.dispose);
      await h.send();

      final step = h.stepFor(kLoadSkillToolName);
      expect(step, isNotNull, reason: '真跑过 load_skill，步骤行必须存在');
      final named = ui.agentManualCardText('genre-recipe');
      expect(step!.label, named.label,
          reason: '结果回来后这张卡必须点名（`ui/agent_view_model.dart:1746`）—— '
              '念不出是哪一份就是老板那句「不知所谓」');
      expect(step.label, isNot(kLoadSkillActivityLabel),
          reason: '点名句永远不许退化成通用句');
      expect(step.detail, named.detail, reason: '结果行说这份干什么用，不许复读标题');
    });

    test('判词 G · 通用句与每一份的点名句两两不同，份数也不止三份', () {
      // 内置三份 + 一份服务端下发的：份数是 N，不是"三"。
      final manuals = <String>[...kBuiltinSkills.map((s) => s.name), ..._serverSkills.map((s) => s.name)];
      expect(manuals.length, greaterThan(3),
          reason: '前置：下发层合进来之后屏上的手册卡不止三份（"三张卡"这个说法就是这么过期的）');
      final named = <String>{for (final m in manuals) ui.agentManualCardText(m).label};
      expect(named, hasLength(manuals.length), reason: '每一份的点名句必须各不相同，否则点名等于没点');
      for (final m in manuals) {
        expect(ui.agentManualCardText(m).label, isNot(kLoadSkillActivityLabel),
            reason: '$m 的点名句不许被谁改成通用句那一句');
        expect(ui.agentManualCardText(m, deduped: true).label, isNot(kLoadSkillActivityLabel),
            reason: '去重那一档说的是"刚才已翻过"，也不许退化成通用句');
        expect(ui.agentHumanToolLabel(kLoadSkillToolName), isNot(ui.agentManualCardText(m).label),
            reason: '通用句（工具 + 兜底表引用）与点名句（`agentManualCardText`）是刻意两套，'
                '谁顺手把它们改成一样，这张卡就又回到"不知所谓"');
      }
    });
  });

  // ─────────────── 全局守卫：真装配注册的每个工具，两条通道同一句 ───────────────
  //
  // 上面四条判词是逐条手写死的，这一条是**通用**的：以后任何人新加一个工具、或给已有工具
  // 换一句 `activityLabel` 而忘了同步表里那一行（或者反过来在表里另写一句），当场红。
  // 这一条也正是"那 8 行端上没有工具的表项"的哨兵：哪天有人真注册了同名工具（`memory_set`
  // 之流），它没带 `activityLabel` 或带的与表里不一致，这里就拦住 —— 不会悄悄念错话。
  group('全局守卫 · 真装配注册出来的每一个工具，两条通道说同一句', () {
    test('判词 H · 注册表里每个工具的 activityLabel 非空、过禁词表、且 == 兜底表那句', () {
      final h = _Harness(toolName: kLibrarySearchToolName, argsJson: '{"keyword":"夜"}');
      addTearDown(h.dispose);
      final tools = h.engine.registry.all;
      expect(tools.map((t) => t.name), containsAll(<String>[
        kLibrarySearchToolName,
        kJobStatusToolName,
        kCatalogLookupToolName,
        kIntentReadToolName,
        kWebSearchToolName,
        kLoadSkillToolName,
        kMemoryWriteToolName,
        kMemoryForgetToolName,
      ]), reason: '前置：判词要覆盖真装配注册的全部通道（漏一条就是守卫自己失效）');
      for (final t in tools) {
        expect(t.activityLabel, isNotEmpty,
            reason: '${t.name} 没带 activityLabel —— 真跑这一步时屏幕上会退化成兜底那句，'
                '而兜底那句从此没人看得见');
        expect(ui.agentHumanToolLabel(t.name), t.activityLabel,
            reason: '${t.name}：工具自带那句与 ui/agentHumanToolLabel 表里那句劈成了两套'
                '（表里那句对真工具调用是死代码）');
        expect(ui.agentHuman(t.activityLabel), t.activityLabel,
            reason: '${t.name}：禁词过滤把这句改成了第三句，两条通道就会念得不一样');
        for (final w in _moneyWords) {
          expect(t.activityLabel, isNot(contains(w)), reason: '${t.name} 的步骤文案念了「$w」');
        }
      }
    });
  });
}
