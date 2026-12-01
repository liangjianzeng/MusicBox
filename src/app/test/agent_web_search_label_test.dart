// D2 · 「我去查了一下资料」这一条通道**只许有一套话**（2026-12-01 定案）。
//
// 起因（真机 2026-12-01 小米13 `98fc9410`，证据 `tmp/evidence/mi13-latch/G06_steps_crop.png`）：
// 真跑 `knowledge.web_search` 时，步骤行上屏的是**工具自带的** `activityLabel`
// 「我去查了一下资料」（链路：`engine/agent_runner.dart` 把 `tool.activityLabel` 交给
// `AgentToolStarted.userLabel` → `agent_bootstrap.dart` 原样填进 `AgentToolCall.label`
// → `ui/agent_view_model.dart`「label 非空优先」），而 `ui/agent_view_model.dart` 那张兜底
// 对照表里写的是**另一句**「我去查了一下外面的说法」—— 对真工具调用它是死代码。
// 一个展示位两套话，读代码的人以为屏幕上会出现后者而它永远不出现：这正是"会说谎的展示位"的形状。
//
// 定案：**一条通道一个字符串，单一真源** —— 这句话只定义在
// `lib/features/agent/agent_web_search.dart` 的 [kWebSearchActivityLabel]，工具与兜底表都引用它。
//
// 判词纪律（§6.3）：跑真装配（真 `buildAgentEngine` 注册的真工具 + 真 `AgentBridgeSession`
// + 真 `AgentUiController`），只把最外层「模型回包」与「检索出口」换成假的。
// 两条路径**各一条判词**，比较的是**常量**，不是硬编码字面串（把常量换掉，这两条判词必须跟着变绿；
// 谁再往任何一处另写一句，判词当场红）。这里**不判模型生成的字面串** —— 那归模型自己。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart' as bootstrap;
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/agent_web_search.dart';
import 'package:musicbox/features/agent/engine/agent_events.dart';
import 'package:musicbox/features/agent/engine/agent_messages.dart';
import 'package:musicbox/features/agent/engine/agent_transport.dart';
import 'package:musicbox/features/agent/tools/knowledge_web_search_tool.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart' as ui;

// ────────────────────────── 假的模型回包 / 假的检索出口 ──────────────────────────

/// 按脚本吐模型回包（形状与 `test/agent_job_terminal_test.dart` 同一个）。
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

AgentLlmReply _toolReply(String name, String argsJson, {String id = 'call_ws'}) => AgentLlmReply(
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

/// 假的检索出口（服务端唯一通道 `POST /v1/agent/tools/web_search` 的形状）。
/// 给的是「真搜到了、四域里有词」那一档：本文件判的是**这一步叫什么**，不是结果内容。
WebSearchGateway _fakeGateway() => (q) async => const WebSearchOutcome(
      ok: true,
      results: [
        WebSearchHit(title: '深夜歌单', url: 'https://example.com/night', snippet: '适合深夜的安静曲子'),
      ],
      domains: {'moods': ['安静']},
      queryHash: 'h_ws',
    );

/// 真装配脚手架：真引擎（真 `knowledge.web_search` 工具）+ 真防腐层 + 真界面控制器。
class _Harness {
  _Harness() : transport = _ScriptedTransport(_replies()) {
    engine = buildAgentEngine(
      transport: transport,
      // 显式授权联网检索（装配处的 `config.withWebSearch(用户开关 ∧ 服务端运营位)` 同一条口）。
      config: const AgentEngineConfig(maxStepsPerTurn: 4, maxWrapups: 0).withWebSearch(true),
      // 工具由**真装配**注册（`buildAgentEngine` 里那句 `tools.replace(buildKnowledgeWebSearchTool(…))`），
      // 于是这一步上屏的那句话就是工具自带的那一句 —— 不是我手搓的一份。
      webSearch: _fakeGateway(),
      onEvent: (e) {
        engineEvents.add(e);
        if (!ctl.isClosed) ctl.add(e);
      },
    );
    session = bootstrap.AgentBridgeSession(engine: engine, events: ctl.stream);
    vm = ui.AgentUiController(session: session);
    // 顶部那一行（计时条旁边）跟着换的话也留一份实读：它和步骤行是两个展示位。
    vm.addListener((_) => topLines.add(vm.snapshot.activityLabel));
  }

  static List<AgentLlmReply> _replies() => [
        _toolReply(kWebSearchToolName, '{"query":"深夜 安静 纯音乐"}'),
        _textReply('查到了，按这个感觉来。'),
      ];

  final _ScriptedTransport transport;
  final engineEvents = <AgentEvent>[];
  final topLines = <String?>[];
  final ctl = StreamController<AgentEvent>.broadcast(sync: true);
  late final AgentEngine engine;
  late final bootstrap.AgentBridgeSession session;
  late final ui.AgentUiController vm;

  Future<void> send() async {
    await vm.send('帮我查一下深夜适合听的曲风');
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

void main() {
  group('D2 · 一条通道一个字符串（真工具调用 vs 兜底表渲染出同一句）', () {
    test('判词 A · 真工具调用路径：步骤行与顶部那一行都是常量那一句', () async {
      final h = _Harness();
      addTearDown(h.dispose);
      await h.send();

      // 引擎那一跳确实带着工具自带的人话出来（这条断了，界面那张表就会"接管"这一格）。
      final started = h.engineEvents.whereType<AgentToolStarted>().toList();
      expect(started, hasLength(1), reason: '前置：这一轮真跑了一次工具调用');
      expect(started.single.toolName, kWebSearchToolName);
      expect(started.single.userLabel, kWebSearchActivityLabel,
          reason: '引擎交给界面的就是常量那一句 —— 不许在这里另拼一句');

      final step = h.stepFor(kWebSearchToolName);
      expect(step, isNotNull, reason: '真跑过工具，步骤行必须存在');
      expect(step!.label, kWebSearchActivityLabel,
          reason: '屏幕上那一行念的必须是单一真源那一句（比较常量，不是字面串）');
      expect(h.topLines, contains(kWebSearchActivityLabel),
          reason: '顶部那一行在同一时刻也是这一句 —— 两个展示位不许各说一套');
    });

    test('判词 B · 兜底路径（没有引擎 label 的步骤）：同一句，且与判词 A 相等', () async {
      // 真工具调用**不**走这条路（label 非空优先），这条是"会话自己造的步骤/测试假会话"那一档。
      final session = _SelfMadeSession();
      final vm = ui.AgentUiController(session: session);
      addTearDown(() {
        // ignore: invalid_use_of_visible_for_testing_member
        vm.dispose();
        session.finish();
      });

      final pending = session.send('随便');
      await pumpEventQueue();
      session.emit(const ui.ToolCallRequested(
          ui.AgentToolCall(id: 'c_no_label', name: kWebSearchToolName))); // label 缺省 = 走兜底那一档
      await pumpEventQueue();

      final step = vm.snapshot.steps.single;
      expect(step.toolName, kWebSearchToolName);
      expect(step.label, kWebSearchActivityLabel,
          reason: '兜底表必须与工具引用同一个常量；过去它在这里另写了一句，于是两套话');
      expect(vm.snapshot.activityLabel, kWebSearchActivityLabel,
          reason: '顶部那一行也念这一句 —— 兜底路径与判词 A 的真工具路径上屏必须同句');
      expect(ui.agentHumanToolLabel(kWebSearchToolName), kWebSearchActivityLabel);
      session.finish();
      await pending;
    });

    test('判词 C · 工具自带的那句与兜底那句必须相等（禁词表也不许把它们劈成两句）', () {
      final tool = buildKnowledgeWebSearchTool(gateway: _fakeGateway());
      expect(tool.activityLabel, kWebSearchActivityLabel,
          reason: '工具不许自带另一套话；这句话只有 agent_web_search.dart 那一处可改');
      expect(ui.agentHumanToolLabel(kWebSearchToolName), tool.activityLabel,
          reason: '两条通道渲染出的是同一句 —— 少这一条，就又是"两处写了两套话"');
      // 上屏前还要过一遍禁词过滤；过滤若动了这句话，两条通道就会渲染成两样（自证一下）。
      expect(ui.agentHuman(tool.activityLabel), kWebSearchActivityLabel,
          reason: '禁词过滤不许把这一句改成第三句');
    });

    test('判词 D · 源码里这条通道只剩一处定义（旧的那句「外面」不许回来）', () {
      final bodies = _libBodies();
      const fork = '我去查了一下外面的说法';
      const canonical = '我去查了一下资料';

      final forkHits = <String>[];
      final canonHits = <String, int>{};
      bodies.forEach((path, body) {
        if (body.contains(fork)) forkHits.add(path);
        final n = body.split(canonical).length - 1;
        if (n > 0) canonHits[path] = n;
      });

      expect(forkHits, isEmpty,
          reason: '$fork 是当年分叉出来的那一句，它对真工具调用是死代码，不许以任何形式回来：$forkHits');
      expect(canonHits.keys.toList(), ['lib/features/agent/agent_web_search.dart'],
          reason: '这句话只许住在单一真源那一处（工具与兜底表都引用常量，不再各写一份）：$canonHits');
      expect(canonHits.values.single, 1, reason: '同一文件里也不许复制两份');
    });
  });
}
