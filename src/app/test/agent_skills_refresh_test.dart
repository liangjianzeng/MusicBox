/// 服务端技能目录这条下发链的判词（2026-12-01，老板：「智能体、复刻的能力为什么经常打包还会经常丢」）。
///
/// 查实的那条真丢（本文件是它的回归钉子）：
///  * `AgentEngine.refreshSkills()` 自写下来**全仓零调用方** —— `agent_config.dart:328` 是它唯一的出现处；
///  * `SkillProvider.mergeRemote()`（服务端 rank 150 那一层唯一入口）在生产里因此一次都没跑过；
///  * `buildAgentEngine(skillSource:)` 只挂了**正文**按需取（`load_skill` 命中才打网络），**目录**没人拉；
///  * 更狠的是第二半：`AgentRunner.skillsCatalogText` 是装配那一刻冻结的字符串 ——
///    就算有人拉，模型也看不见。两条叠在一起，模型每回合只见 APK 内置那 3 条
///    （`builtin_skills.dart` 的 `kBuiltinSkills`：interview-opening / genre-recipe / voice-casting）。
///
/// 判词（全部走真装配 `buildCocreateSession`，替身只有那个假 HTTP adapter —— 装配这一环必须进判词，
/// 只在测试里自己 new 一份会话，就又是"测试绿而线上那条路没人走"的老形状）：
///  ① 用户开口之后，`GET /v1/agent/skills` 必须真的被请求过（以前这里是 0 次）；
///  ② 幂等：连发三句话，那条路**恰好**请求一次（不重复注入、不拿用户流量刷目录）；
///  ③ 拉回来的技能必须**进得了模型看见的目录**（断 `POST /v1/agent/llm` 请求体里的 system 段）；
///  ④ 不重复注入：服务端那一层合并后同名只有一份，再 `ensureLoaded()` 一次不多打一个请求；
///  ⑤ 离线不炸：目录那条路整个挂掉时，用户那句话照常走完，目录如实说"没取到"，下一句还会再试；
///  ⑥ 封顶形态（板块小助手）压根不注入目录 ⇒ 一次都不该打这条网络。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart';
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/skills/agent_skill.dart';
import 'package:musicbox/features/agent/skills/agent_skills_refresh.dart';
import 'package:musicbox/features/agent/skills/remote_skill_source.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 假服务器：真发一次就真记一次（判词只信这里记下的路径与请求体，不信注释）。
class _StubAdapter implements HttpClientAdapter {
  _StubAdapter({
    required this.reqs,
    this.serverSkills = const [],
    this.skillsDown = false,
  });

  final List<RequestOptions> reqs;
  final List<Map<String, dynamic>> serverSkills;
  final bool skillsDown;

  int get skillsCalls => reqs.where((r) => r.uri.path == kSkillsCatalogPath).length;
  List<String> systemTexts() => reqs
      .where((r) => r.uri.path == '/v1/agent/llm')
      .expand((r) {
        final data = r.data;
        final msgs = data is Map ? (data['messages'] as List?) ?? const [] : const [];
        return msgs.whereType<Map>().where((m) => m['role'] == 'system').map((m) => '${m['content']}');
      })
      .toList();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    await requestStream?.drain<void>();
    reqs.add(options);
    switch (options.uri.path) {
      case kSkillsCatalogPath:
        if (skillsDown) throw DioException(requestOptions: options, error: '网络断了');
        return _json({'rank': kSkillRankServer, 'skills': serverSkills});
      case '/v1/agent/llm':
        return _json({
          'session_id': 's_cap',
          'choices': [
            {
              'message': {'content': '好，按这个来。'},
              'finish_reason': 'stop',
            }
          ],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
        });
      default:
        return _json({'ok': true});
    }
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

Map<String, dynamic> _skill(String name) => {
      'name': name,
      'description': '服务端下发的技能：$name',
      'when_to_use': '需要 $name 那类做法时',
      'rank': kSkillRankServer,
      'kind': 'method',
    };

class _Harness {
  _Harness(this.container, this.adapter);
  final ProviderContainer container;
  final _StubAdapter adapter;

  AgentBridgeSession get bridge {
    final s = container.read(agentSessionProvider);
    expect(s, isA<AgentBridgeSession>(), reason: '判词走线上那个真会话，不是为测试另写的替身');
    return s as AgentBridgeSession;
  }
}

/// 照抄 `main.dart` 的装配表达式起一个容器：装配这一环必须进判词。
Future<_Harness> _mount({
  List<Map<String, dynamic>> serverSkills = const [],
  bool skillsDown = false,
}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = Prefs(await SharedPreferences.getInstance());
  final api = ApiClient(api: AppConfig(baseUrl: 'http://127.0.0.1:9'), prefs: prefs);
  final adapter = _StubAdapter(reqs: [], serverSkills: serverSkills, skillsDown: skillsDown);
  api.http.httpClientAdapter = adapter;
  final container = ProviderContainer(overrides: [
    prefsProvider.overrideWithValue(prefs),
    apiClientProvider.overrideWithValue(api),
    agentSessionProvider
        .overrideWith((ref) => buildCocreateSession(ref.watch(apiClientProvider))),
  ]);
  addTearDown(container.dispose);
  return _Harness(container, adapter);
}

void main() {
  // ────────────────────────────── ① 这条链今天到底有没有人走 ──────────────────────────────
  test('判词① 用户开口之后，服务端技能目录必须真的被拉过（以前这里是 0 次 = 能力真丢）', () async {
    final h = await _mount(serverSkills: [_skill('hook-doctor'), _skill('mix-check')]);
    expect(h.bridge.engine.skills.catalog.map((s) => s.name).toList(),
        isNot(contains('hook-doctor')),
        reason: '开口之前服务端那两条还不该在目录里（别拿"装配时顺手拉了"糊弄这条判词）');

    await h.bridge.send('来一首深夜加班听的歌');

    expect(h.adapter.skillsCalls, 1,
        reason: '会话回合开头必须去拉一次目录 —— `refreshSkills()` 以前全仓零调用方，'
            '模型于是永远只见 APK 内置那 3 条（今天查实的那条真丢）');
    final names = h.bridge.engine.skills.catalog.map((s) => s.name).toSet();
    expect(names, containsAll(<String>['hook-doctor', 'mix-check']),
        reason: '拉回来的服务端技能必须进**目录**（不是只挂上正文取用器）');
    expect(h.bridge.engine.skills.catalog.length, greaterThan(3),
        reason: '目录条数必须真的超过内置集，否则"能力丢了"这件事在屏幕上还是看不出来');
  });

  // ────────────────────────────── ② 幂等 ──────────────────────────────
  test('判词② 连发三句话，目录那条路恰好只走一次（幂等、不拿用户流量刷目录）', () async {
    final h = await _mount(serverSkills: [_skill('hook-doctor')]);
    await h.bridge.send('第一句');
    await h.bridge.send('第二句');
    await h.bridge.send('第三句');
    expect(h.adapter.skillsCalls, 1,
        reason: '拉成功之后不再打网络：三次回合 = 一次目录请求（幂等）');
  });

  // ────────────────────────────── ③ 拉回来还得让模型看得见 ──────────────────────────────
  test('判词③ 拉回来的技能必须进模型看见的目录（断 llm 请求体的 system 段，不是断内存里的对象）', () async {
    final h = await _mount(serverSkills: [_skill('hook-doctor'), _skill('mix-check')]);
    await h.bridge.send('来一首');
    final systems = h.adapter.systemTexts();
    expect(systems, isNotEmpty, reason: '必须真的发过一次 llm 请求才有得断');
    final joined = systems.join('\n');
    expect(joined, contains('<available_skills>'), reason: '目录段本身要在（这条以前就成立）');
    expect(joined, contains('hook-doctor'),
        reason: '冻结的字符串修好了才算修完：`skillsCatalogText` 是装配那一刻的快照，'
            '只调 refreshSkills 而目录仍冻在快照里，就是"修了但看不见"');
    expect(joined, contains('mix-check'));
    // 反向兜底：内置那三条也要还在（合并是叠加，不是替换掉本地兜底集）。
    expect(joined, contains('genre-recipe'), reason: '内置集不许被服务端那层挤掉');
  });

  // ────────────────────────────── ④ 不重复注入 ──────────────────────────────
  test('判词④ 再 ensureLoaded 一次：不多打请求、不叠出两份同名技能', () async {
    final h = await _mount(serverSkills: [_skill('hook-doctor'), _skill('mix-check')]);
    await h.bridge.send('第一句');
    final r = h.bridge.skills!;
    expect(r.merged, isTrue, reason: '首回合已经拉成功');
    final before = h.adapter.skillsCalls;

    final again = await r.ensureLoaded(wait: const Duration(milliseconds: 50));
    expect(again, isTrue);
    expect(h.adapter.skillsCalls, before, reason: '已成功就不再打网络');

    final serverSourced =
        h.bridge.engine.skills.skills.where((s) => s.source == AgentSkillSource.server).toList();
    expect(serverSourced.map((s) => s.name).toSet().length, serverSourced.length,
        reason: '同名不许叠两份（合并是替换服务端那一层，不是往上叠）');
    expect(serverSourced.length, 2);
  });

  // ────────────────────────────── ⑤ 离线不炸 ──────────────────────────────
  test('判词⑤ 目录那条路整个挂掉 ⇒ 用户那句话照常走完、目录如实说没取到、下一句还会再试', () async {
    final h = await _mount(serverSkills: [_skill('hook-doctor')], skillsDown: true);
    Object? boom;
    try {
      await h.bridge.send('来一首');
    } catch (e) {
      boom = e;
    }
    expect(boom, isNull, reason: '拉不到目录不许把用户那一回合带崩：目录是增强，不是前提');

    final skills = h.bridge.engine.skills;
    expect(skills.remoteReachable, isFalse, reason: '取不到要置不可达，目录里那句"本机已有版本"才说得出');
    expect(skills.catalogText(), contains('最新配方此刻没取到'),
        reason: '不许拿旧配方冒充最新（方案 §4.2 最后一句）');
    expect(skills.catalog.length, 3, reason: '离线兜底 = APK 内置集，一条不多一条不少');

    // 下一句还会再试（"一次没成就永远哑着"是另一种丢能力）。
    await h.bridge.send('再来一句');
    expect(h.bridge.skills!.attempts, greaterThanOrEqualTo(2),
        reason: '失败可重试；幂等只管"成功之后不再打"，不许把失败也记成已完成');
  });

  // ────────────────────────────── ⑥ 封顶形态不打这条网络 ──────────────────────────────
  test('判词⑥ 封顶形态（板块小助手）不注入目录 ⇒ 一次都不该打这条网络', () async {
    final reqs = <RequestOptions>[];
    final adapter = _StubAdapter(reqs: reqs, serverSkills: [_skill('hook-doctor')]);
    SharedPreferences.setMockInitialValues({});
    final prefs = Prefs(await SharedPreferences.getInstance());
    final api = ApiClient(api: AppConfig(baseUrl: 'http://127.0.0.1:9'), prefs: prefs);
    api.http.httpClientAdapter = adapter;

    final engine = buildAgentEngine(
      transport: buildAgentTransport(
        post: (path, body) async => <String, dynamic>{},
      ),
      config: AgentEngineConfig.panelAssistant(),
    );
    final r = AgentSkillsRefresher(
      engine: engine,
      source: RemoteSkillSource(get: (path) async => <String, dynamic>{}),
    );
    final got = await r.ensureLoaded(wait: const Duration(milliseconds: 50));
    expect(got, isFalse);
    expect(reqs, isEmpty,
        reason: '封顶形态根本不注入目录，白打一次网络是拿用户的流量换一个用不上的东西（验收 ⑨ 同口径）');
    expect(engine.skillsCatalogText, isNull, reason: '封顶形态目录一个字节都不进 prompt');
  });

  // ────────────────────────────── ⑦ 通知器只为"真的变了"发 ──────────────────────────────
  test('判词⑦ 条数真的变了才惊动屏幕；没变不许发通知（屏幕那一格靠它重读）', () async {
    final h = await _mount(serverSkills: [_skill('hook-doctor')]);
    final before = agentSkillsRevision.value;
    await h.bridge.send('来一首');
    expect(agentSkillsRevision.value, greaterThan(before),
        reason: '内置 3 → 合并后 4，这一格必须知道要重读（老板要的是"数量变化看得见"）');

    final settled = agentSkillsRevision.value;
    await h.bridge.send('再说一句');
    expect(agentSkillsRevision.value, settled,
        reason: '读数没变就不要重绘：通知可以随便发的代码，半年后没人敢信它');
  });
}
