/// 「我的 → 能力自检」那一格的判词（2026-12-01）。
///
/// 老板原话：「打包的版本太乱了，智能体、复刻的能力为什么经常打包还会经常丢」。
/// 这一格要回答的是**这颗包到底带没带这些能力**。它自己也可能变成第二个会说谎的展示位 ——
/// 今天那条假开关（`webSearchOn` 屏幕上写着有、端上一个字节都没读）就是这么长出来的。
/// 所以判词不量"代码里列上了"，只量**屏幕上真渲染出来的那几个字**，并且逐条反证它不是写死的：
///
///  ① 这一格必须在屏上（滚到底才看得见 —— 构建号那一格今天就是这么漏的），且每一项都读得到；
///  ② 构建身份那一行与「构建号」那一格**同一份真值**（同一个 PackageManager 回包，不许有第二份）；
///  ③ 三态不许混：`features` 里**没有** replicaMode ⇒ 屏幕上必须是"没拿到"，
///     而**明说 false** 的 agentWebSearch ⇒ 才是"关"（今天这两种被当成同一件事过）；
///  ④ 反证不硬编码：把 `agent.ask_user` 从真注册表里摘掉，屏幕上那一行必须跟着从"在"变"不在"；
///     往注册表里多塞一把工具，"已注册工具"那个数必须跟着 +1 —— 写死的清单做不到这两件事；
///  ⑤ 技能条数是**实况**：内置 3 条时写 3，服务端那层合并进来之后必须变成 3+K（C 那条修的正是这里）；
///  ⑥ 零钱字、零配额暗示（扫屏上渲染出来的每一句，不是扫我手里的一份常量副本）；
///  ⑦ 只读：这一格里没有开关、没有输入框，点它也不许改动「端侧搜索」那颗偏好；
///  ⑧ 智能体没接线（provider 默认抛）时：老实显示"没带（装配未接线…）"，**不许崩**。
library;

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart';
import 'package:musicbox/features/agent/agent_web_search.dart';
import 'package:musicbox/features/agent/engine/agent_tool.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/agent_skills_refresh.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/tools/ask_tools.dart';
import 'package:musicbox/features/agent/tools/knowledge_web_search_tool.dart';
import 'package:musicbox/features/agent/tools/proposal_tools.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:musicbox/features/creation/tier_config.dart';
import 'package:musicbox/features/me/build_number.dart';
import 'package:musicbox/features/me/capability_selfcheck.dart';
import 'package:musicbox/features/me/me_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _versionName = 'a1b2c3d-202612011115';
const String _pkg = 'com.musicbox.musicbox.agent';

class _QuietSession extends SessionNotifier {
  _QuietSession(super.ref);
}

/// 固定回包的远程配置（不联网）：三项运营位按用例给，不给的就是"服务端没下发这一位"。
class _Cfg extends RemoteConfigNotifier {
  _Cfg(super.ref, Map<String, dynamic>? body) {
    final b = body;
    state = b == null ? null : RemoteConfig(b);
  }
  @override
  Future<void> refresh() async {}
}

class _StubAdapter implements HttpClientAdapter {
  _StubAdapter({this.serverSkills = const [], required this.reqs});
  final List<Map<String, dynamic>> serverSkills;
  final List<RequestOptions> reqs;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await requestStream?.drain<void>();
    reqs.add(options);
    if (options.uri.path == kSkillsCatalogPath) {
      return _json({'rank': kSkillRankServer, 'skills': serverSkills});
    }
    return _json({
      'session_id': 's_me',
      'choices': [
        {
          'message': {'content': '好。'},
          'finish_reason': 'stop',
        }
      ],
      'usage': {'prompt_tokens': 1, 'completion_tokens': 1},
    });
  }

  static ResponseBody _json(Map<String, dynamic> m) => ResponseBody.fromString(
        jsonEncode(m),
        200,
        headers: {
          'content-type': <String>['application/json']
        },
      );

  @override
  void close({bool force = false}) {}
}

Map<String, dynamic> _serverSkill(String name) => {
      'name': name,
      'description': '服务端下发技能 $name',
      'when_to_use': '要 $name 时',
      'rank': kSkillRankServer,
      'kind': 'method',
    };

class _Harness {
  _Harness(this.container, this.prefs, this.adapter);
  final ProviderContainer container;
  final Prefs prefs;
  final _StubAdapter adapter;

  AgentBridgeSession bridge() {
    final s = container.read(agentSessionProvider);
    expect(s, isA<AgentBridgeSession>(), reason: '这一格读的是线上那条真会话，不是替身');
    return s as AgentBridgeSession;
  }
}

/// 起页面。`wireAgent: false` 时**不给** `agentSessionProvider` 覆写 —— 让它落回默认实现那个
/// UnimplementedError，用来验"这条线没接线"这一种读数在屏幕上长什么样（判词⑧）。
Future<_Harness> _pumpMe(
  WidgetTester tester, {
  Map<String, Object> prefsSeed = const {},
  Map<String, dynamic>? features,
  bool configArrived = true,
  bool wireAgent = true,
  List<Map<String, dynamic>> serverSkills = const [],
}) async {
  SharedPreferences.setMockInitialValues(prefsSeed);
  final prefs = Prefs(await SharedPreferences.getInstance());
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(kBuildInfoChannel, (call) async {
    if (call.method != 'get') return null;
    return <String, Object>{
      'versionName': _versionName,
      'packageName': _pkg,
      'versionCode': 1,
    };
  });
  final reqs = <RequestOptions>[];
  final adapter = _StubAdapter(reqs: reqs, serverSkills: serverSkills);
  final api = ApiClient(api: AppConfig(baseUrl: 'http://127.0.0.1:9'), prefs: prefs);
  api.http.httpClientAdapter = adapter;

  final body = configArrived ? <String, dynamic>{'features': features ?? <String, dynamic>{}} : null;
  final overrides = <Override>[
    prefsProvider.overrideWithValue(prefs),
    apiClientProvider.overrideWithValue(api),
    sessionProvider.overrideWith((ref) => _QuietSession(ref)),
    remoteConfigProvider.overrideWith((ref) => _Cfg(ref, body)),
  ];
  if (wireAgent) {
    // **照抄 main.dart 那一行**：装配必须进判词，否则屏幕上那几个字是替身给的，不算数。
    overrides.add(agentSessionProvider
        .overrideWith((ref) => buildCocreateSession(ref.watch(apiClientProvider))));
  }
  await tester.pumpWidget(ProviderScope(
    overrides: overrides,
    child: const MaterialApp(home: Scaffold(body: MePage())),
  ));
  // 固定帧数推进：本页有无限动画的部件，pumpAndSettle / 假时钟 pumpEventQueue 会挂死（已知坑）。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  await tester.dragUntilVisible(
    find.byKey(CapabilitySelfCheckCard.cardKey),
    find.byType(ListView),
    const Offset(0, -240),
    maxIteration: 40,
  );
  await tester.pump(const Duration(milliseconds: 50));
  return _Harness(ProviderScope.containerOf(
      tester.element(find.byKey(CapabilitySelfCheckCard.cardKey))), prefs, adapter);
}

String _text(WidgetTester tester, Key key) {
  final f = find.byKey(key);
  expect(f, findsOneWidget, reason: '$key 必须真渲染在屏上（"代码里列上了"不算，屏幕看得见才算）');
  return tester.widget<Text>(f).data ?? '';
}

List<String> _rendered(WidgetTester tester) => tester
    .widgetList<Text>(find.descendant(
        of: find.byKey(CapabilitySelfCheckCard.cardKey), matching: find.byType(Text)))
    .map((t) => t.data ?? '')
    .where((s) => s.trim().isNotEmpty)
    .toList();

void main() {
  // ─────────────────────── ① 在屏 + ② 构建身份同一份真值 ───────────────────────
  testWidgets('判词①② 这一格滚得到、每行读得到；构建身份那一行与「构建号」那一格同源同串', (tester) async {
    await _pumpMe(tester, features: {'createAgentMode': true, 'replicaMode': true, 'agentWebSearch': true});

    // ListView 懒构建：滚过头的格子会被 dispose。所以**先把「构建号」那一格滚进视口读完**，
    // 再滚到能力格 —— 两句话都读到过，才配说"同一份真值"。
    await tester.dragUntilVisible(
      find.byKey(BuildNumberTile.labelKey),
      find.byType(ListView),
      const Offset(0, 240),
      maxIteration: 40,
    );
    await tester.pump(const Duration(milliseconds: 50));
    final buildTile = _text(tester, BuildNumberTile.labelKey);

    await tester.dragUntilVisible(
      find.byKey(CapabilitySelfCheckCard.cardKey),
      find.byType(ListView),
      const Offset(0, -240),
      maxIteration: 40,
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(find.byKey(CapabilitySelfCheckCard.cardKey), findsOneWidget);
    // 这一格认定"必需"的那几把，必须就是各条线自己声明的那三个常量 —— 卡里不许另藏一份清单。
    expect(capabilityRequiredTools(),
        containsAll(<String>[kWebSearchToolName, kAskUserToolName, kProposeGenerateToolName]),
        reason: '"必需工具"这张名单得从各条线的常量里来，卡里再抄一份就是第二个真值（假开关就是这么生的）');
    // 必需工具那三行必须**逐行**在屏上（按各条线自己的常量定位，判词不抄工具名字面串）。
    for (final name in capabilityRequiredTools()) {
      final row = _text(tester, CapabilitySelfCheckCard.toolKey(name));
      expect([kCapabilityToolOn, kCapabilityToolOff], contains(row),
          reason: '$name 那一行只许报"在/不在"这两种实况，不许演一个别的字');
    }
    final cap = _text(tester, CapabilitySelfCheckCard.buildKey);
    expect(cap, buildTile,
        reason: '构建身份不许有第二份真值：这一行与「构建号」那一格必须是同一个 BuildIdentity 的 label');
    expect(cap, '$_versionName $_pkg', reason: '安装清单里的真值原样上屏（与 aapt dump badging 逐字对得上）');
    expect(cap, isNot(contains('unknown')), reason: '挂上了 mock channel，就不该退到 unknown-*');
  });

  // ─────────────────────── ③ 三态：没拿到 ≠ 关 ───────────────────────
  testWidgets('判词③ features 里没下发 replicaMode ⇒ 屏幕必须说"没拿到"，明说 false 的才叫"关"', (tester) async {
    await _pumpMe(tester, features: {
      'createAgentMode': true, // 明说开
      'agentWebSearch': false, // 明说关（运营位）
      // replicaMode **刻意不给**：配置里没有这一位 = 没有依据，与"依据说关"是两件事
    });

    expect(_text(tester, CapabilitySelfCheckCard.serverKey(CreationTiers.cocreateFlag)),
        kCapabilityServerOn);
    expect(_text(tester, CapabilitySelfCheckCard.serverKey(kAgentWebSearchFlag)),
        startsWith('关（'),
        reason: '服务端明说 false 才是"关"');
    final replica = _text(tester, CapabilitySelfCheckCard.serverKey(CreationTiers.replicaFlag));
    expect(replica, startsWith('没拿到'),
        reason: '今天把这两种混为一谈过：没拉到配置是**没依据所以 fail-closed**，运营位关着是**有依据说关**，'
            '屏幕上必须分得开，否则排查方向整个错');
    expect(replica, isNot(kCapabilityServerOff));
    // 键名本身也来自各条线的常量（这里按常量定位，判词不抄字面串）。
    expect(_rendered(tester).join('\n'), contains(CreationTiers.replicaFlag));
  });

  testWidgets('判词③b 整份配置都没回来（rc=null）⇒ 三项一律"没拿到"，一项都不许多说成"关"', (tester) async {
    await _pumpMe(tester, configArrived: false);
    for (final k in capabilityFlagKeys()) {
      expect(_text(tester, CapabilitySelfCheckCard.serverKey(k.key)), startsWith('没拿到'),
          reason: '${k.key}：配置没回来时说不清就是说不清（装配照旧按关处理，但屏幕不许替服务端下结论）');
    }
  });

  // ─────────────────────── ④ 反证：不是写死的清单 ───────────────────────
  testWidgets('判词④ 摘掉 ask_user ⇒ 那一行跟着变"不在"；多注册一把工具 ⇒ 条数 +1（写死的清单做不到）',
      (tester) async {
    final h = await _pumpMe(tester, features: {'createAgentMode': true});
    final bridge = h.bridge();

    expect(_text(tester, CapabilitySelfCheckCard.toolKey(kAskUserToolName)), kCapabilityToolOn);
    final toolsBefore = _text(tester, CapabilitySelfCheckCard.toolsKey);
    expect(toolsBefore, contains('${bridge.engine.registry.visible().length}'),
        reason: '那个数必须等于注册表**此刻**的可见条数，不是任何一个写死的数字');

    // 动真注册表：摘一把、塞一把（名字取自现场，不新造第二份清单）。
    bridge.engine.registry.unregister(kAskUserToolName);
    bridge.engine.registry.register(AgentTool(
      name: 'zz.probe_from_test',
      activityLabel: '探针',
      description: '只为证明这一格是现读的',
      parameters: const {'type': 'object'},
      execute: (_) async => const AgentToolResult(content: 'ok'),
    ));
    // 走那条**公开**的"再读一遍"通知（真机上它是技能目录合并完成时发的）：
    // 不去戳 widget 的私有 setState —— 判词要能跑在真通道上。
    agentSkillsRevision.value++;
    await tester.pump(const Duration(milliseconds: 50));

    expect(_text(tester, CapabilitySelfCheckCard.toolKey(kAskUserToolName)), kCapabilityToolOff,
        reason: '真值改了而屏幕没改 = 那一行是写死的。今天那条假开关就是这个形状');
    expect(_text(tester, CapabilitySelfCheckCard.toolsKey),
        contains('${bridge.engine.registry.visible().length}'),
        reason: '条数跟着注册表走（+1 塞进来的那把，摘掉的那把不在可见集里）');
  });

  // ─────────────────────── ⑤ 技能条数是实况 ───────────────────────
  testWidgets('判词⑤ 技能那一行：内置时写内置数，服务端那层合并进来后必须跟着变（数量变化看得见）',
      (tester) async {
    final server = [_serverSkill('hook-doctor'), _serverSkill('mix-check'), _serverSkill('lyric-audit')];
    final h = await _pumpMe(tester, features: {'createAgentMode': true}, serverSkills: server);
    final bridge = h.bridge();

    // 开口之前：模型只有 APK 内置那几条 —— 这一格如实地写 3，不写"应该有 5 个"。
    final before = _text(tester, CapabilitySelfCheckCard.skillsKey);
    expect(before, contains('3'), reason: '内置集就是 3 条（builtin_skills.dart 的 kBuiltinSkills）');
    expect(before, isNot(contains('5')), reason: '这一格只报实际数，理想值归期望表管');

    await tester.runAsync(() => bridge.send('来一首深夜加班听的歌'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.dragUntilVisible(
      find.byKey(CapabilitySelfCheckCard.skillsKey),
      find.byType(ListView),
      const Offset(0, -60),
      maxIteration: 10,
    );
    await tester.pump(const Duration(milliseconds: 50));

    final after = _text(tester, CapabilitySelfCheckCard.skillsKey);
    expect(after, contains('${bridge.engine.skills.catalog.length}'),
        reason: '合并之后屏幕上的数必须跟着动（老板要的是"能力真丢"这件事在屏幕上读得出来）');
    expect(bridge.engine.skills.catalog.length, greaterThan(3));
    expect(after, isNot(contains('hook-doctor')), reason: '这一行报的是条数与来源分布，不把技能名抄上屏');
    expect(after, contains('服务端下发 3'));
  });

  // ─────────────────────── ⑥ 零钱字 ───────────────────────
  testWidgets('判词⑥ 这一格屏上的每一句零钱字，也没有"额度/次数/用量"这类暗示', (tester) async {
    await _pumpMe(tester, features: {'createAgentMode': true, 'replicaMode': true});
    final shown = _rendered(tester);
    expect(shown, isNotEmpty, reason: '这一格必须在屏上且有字可读');
    const moneyWords = [
      '钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣',
      '⚡', '余额', '单价', '合计', '计费', '收费', '付费', '花费', '充值', '充钱',
    ];
    for (final line in shown) {
      for (final w in moneyWords) {
        expect(line, isNot(contains(w)),
            reason: '能力自检不是账本：一个字都不提钱（与端侧搜索那一格同一条口径）');
      }
      expect(line, isNot(contains('次')), reason: '不许出现"能用几次"这类配额暗示');
      expect(line, isNot(contains('用量')), reason: '同上');
    }
  });

  // ─────────────────────── ⑦ 只读 ───────────────────────
  testWidgets('判词⑦ 只读：这一格里没有开关/输入框，点它也不许偷偷改「端侧搜索」那颗偏好', (tester) async {
    final h = await _pumpMe(tester, features: {'createAgentMode': true, 'agentWebSearch': true});
    final card = find.byKey(CapabilitySelfCheckCard.cardKey);
    for (final t in [Switch, SwitchListTile, Checkbox, TextField, Slider, IconButton]) {
      expect(find.descendant(of: card, matching: find.byType(t)), findsNothing,
          reason: '$t 出现在这一格里就说明它开始改东西了 —— 开关只在上面「$kAgentWebSearchSwitchTitle」那一格');
    }
    final before = h.prefs.agentWebSearchEnabled;
    await tester.tap(find.byKey(CapabilitySelfCheckCard.cardKey), warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 50));
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool('agent_web_search_enabled') ?? false, before,
        reason: '点这一格之后本机偏好一个字都没动');
  });

  // ─────────────────────── ⑧ 没接线不崩 ───────────────────────
  testWidgets('判词⑧ 智能体没接线（provider 默认抛）⇒ 老实说"没带（装配未接线…）"，页面不许崩',
      (tester) async {
    await _pumpMe(tester, features: {'createAgentMode': true}, wireAgent: false);
    expect(tester.takeException(), isNull, reason: '"没接线"是一种读数，不是异常：不许把「我的」页带崩');
    final line = _text(tester, CapabilitySelfCheckCard.agentTierKey);
    expect(line, startsWith('没带'), reason: '没接线就是没带，不许演成"带"');
    expect(line, contains('装配未接线'), reason: '还要说清依据是哪一种（没接线 ≠ 灰度关 ≠ 掉过）');
    expect(_text(tester, CapabilitySelfCheckCard.skillsKey), contains('不注入'),
        reason: '没有会话就没有目录：这一行要如实说"根本不注入"，而不是写个 0 让人以为是掉了几条');
    // 复刻档与构建身份是编译期/安装清单的事，跟会话接没接线无关 —— 照常读得到。
    expect(_text(tester, CapabilitySelfCheckCard.replicaTierKey), startsWith('带'));
  });
}
