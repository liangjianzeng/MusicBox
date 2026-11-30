/// 端侧搜索开关（2026-11-30，老板点名的那条缺失把手）。
///
/// 老板原话：「tongyilite 的智能体和端侧搜索能力借鉴，移植的时候居然少了端侧搜索的端侧
/// 配置开关和设置。**我的里根本没有，用户怎么控制端侧搜索**」。
/// 查到的成因（证据链见本轮汇报）：服务端 `GET /v1/app/config` 早就把运营位
/// `features.agentWebSearch` 下发了，端上**一处都没读**；`agent_config.dart` 的
/// `webSearchEnabled` 于是恒吃构造缺省 `true`，`agent_bootstrap.dart` 又把网关**无条件**
/// 接上 —— 「服务端说关、端上照挂工具、真调时才被 404 打回」的假开关。
///
/// 钉的五条（外加两条护栏 + 一条"装配之后才关"的窗口）：
///  ① 缺省（本机没有偏好记录）⇒ **不挂** `knowledge.web_search`（证明默认不偷开）
///  ② 服务端 `agentWebSearch=false` 且用户开 ⇒ 不挂；UI 置灰；那句实话**真渲染**在屏上
///  ③ 服务端开 + 用户开 ⇒ 挂上，真走 `/v1/agent/tools/web_search`，请求体只有查询词
///  ④ 开关状态**重启后保持**（把已落盘的偏好原样重放成一次冷启动）
///  ⑤ 那一格屏上的文字**零钱字**，也没有「还能用几次」这类配额暗示
///  ⑥ 装配之后闸才关 ⇒ 网关一个字节都不发出去，且走既有诚实路径（「没有真的去搜」）
///  ⑦ 会话每回合现取重估 ⇒ 关着时**发给模型的能力清单里根本没有它**（线级证据，不是"代码里接上了"）
///
/// 测试纪律：判词只量语义/结构（挂没挂、请求发没发、路径是什么、那句话有没有真渲染），
/// 不拿模型生成的字面串当判据；整页 pump 用固定帧数推进，不用 `pumpAndSettle`。
/// 出网一律走 `Dio.httpClientAdapter` 这一层假件：真 socket 在 `TestWidgetsFlutterBinding`
/// 之下会被换成 400（本套里同时有 widget 判词），而假件挂在 adapter 上仍然**穿过**
/// ApiClient 的 Bearer 拦截器与错误映射，测到的仍是线上那条真通路。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/agent/agent_bootstrap.dart';
import 'package:musicbox/features/agent/agent_config.dart';
import 'package:musicbox/features/agent/agent_web_search.dart';
import 'package:musicbox/features/agent/engine/agent_engine.dart';
import 'package:musicbox/features/agent/ui/agent_view_model.dart'
    show agentSessionProvider, AgentSession;
import 'package:musicbox/features/me/agent_web_search_settings.dart';
import 'package:musicbox/features/me/me_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 用户开关那份偏好的**键名原文**（真源在 `core/config.dart`）。
/// 这里当字面量写死是刻意的：改了键名必须让本文件一起红 —— 键名一漂，老用户自己拧过的
/// 位置就悄悄丢了，而那种丢失在屏幕上一个字都看不出来。
const String _kPrefKey = 'agent_web_search_enabled';

// —————————————————————————— 出网假件 ——————————————————————————

class _Req {
  _Req(this.path, this.body, this.auth);
  final String path;
  final Map<String, dynamic> body;
  final String? auth;

  /// 发给模型的那份能力清单里的工具名（判词⑦ 用）。
  List<String> toolNames() {
    final tools = body['tools'];
    if (tools is! List) return const [];
    return tools
        .whereType<Map>()
        .map((t) => '${(t['function'] as Map?)?['name'] ?? t['name']}')
        .toList();
  }
}

/// 挂在 `Dio.httpClientAdapter` 上的假服务器：真发一次就真记一次。
/// 判词不信注释，只信这里记下来的路径与请求体。
class _StubAdapter implements HttpClientAdapter {
  _StubAdapter({
    required this.reqs,
    required this.webSearchOn,
    required this.llmReplyText,
    this.webSearchThrows = false,
  });

  final List<_Req> reqs;
  final bool webSearchOn;
  final String llmReplyText;

  /// true = 模拟"服务端已经把这条通道收了"（`api/agent.js` 的 NOT_FOUND）：
  /// 端侧开关失守时真机上就是这个形状，判词⑥ 用它证明闸在端上而不是指望对面。
  final bool webSearchThrows;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    // 请求体先吸干：adapter 不消费它，Dio 那边可能一直等在发送上（今天真挂死过一次）。
    await requestStream?.drain<void>();
    final raw = options.data;
    final body = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
    final auth = options.headers['Authorization'] ?? options.headers['authorization'];
    final req = _Req(options.uri.path, body, auth?.toString());
    reqs.add(req);
    Map<String, dynamic> json;
    switch (req.path) {
      case '/v1/app/config':
        json = _appConfigBody(agentWebSearch: webSearchOn);
        break;
      case kWebSearchPath:
        if (!webSearchOn || webSearchThrows) {
          // 服务端真拦：关着时这条路由压根不存在（`throw new U.ApiError('NOT_FOUND', '接口不存在')`）。
          return ResponseBody.fromString(
              jsonEncode({'code': 'NOT_FOUND', 'message': '接口不存在'}), 404,
              headers: {
                'content-type': <String>['application/json']
              });
        }
        json = {
          'ok': true,
          'results': [
            {'title': '某站的文章', 'url': 'https://example.com/a', 'snippet': '夜色 微醺 城市'},
          ],
          'domains': {'genres': ['city_pop']},
          'query_hash': 'h1',
        };
        break;
      case '/v1/agent/llm':
        json = {
          'session_id': 's_test',
          'choices': [
            {
              'message': {'content': llmReplyText},
              'finish_reason': 'stop',
            }
          ],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 5},
        };
        break;
      default:
        json = {'ok': true};
    }
    return ResponseBody.fromString(jsonEncode(json), 200, headers: {
      'content-type': <String>['application/json']
    });
  }

  @override
  void close({bool force = false}) {}
}

// —————————————————————————— 假件与容器 ——————————————————————————

/// 不刷远程配置的 RemoteConfig 副本（只给 MePage 那两条 widget 判词用；
/// 引擎侧那几条走真 `refresh()`，见 [_mount]）。
class _Cfg extends RemoteConfigNotifier {
  _Cfg(super.ref, Map<String, dynamic>? data) {
    state = data == null ? null : RemoteConfig(data);
  }

  @override
  Future<void> refresh() async {}
}

/// 不联网、不 bootstrap 的会话（MePage 要 watch 它，本判词不关心登录）。
class _QuietSession extends SessionNotifier {
  _QuietSession(super.ref);
}

/// `/v1/app/config` 的响应体：只关心 `features.agentWebSearch` 那一项。
/// 真源 = 服务端 `core/appconfig.js` 的 feature_flags（种子 `on=0, gray=0`），端侧只读结果。
Map<String, dynamic> _appConfigBody({required bool agentWebSearch}) =>
    {'features': {'agentWebSearch': agentWebSearch, 'createAgentMode': true}};

/// 可翻转的授权闸（判词⑥⑦ 用它模拟"装配之后用户才拧开关 / 运营才收闸"）。
class _FlipAccess {
  _FlipAccess({required bool userOn, required bool serverOn})
      : _userOn = userOn,
        _serverOn = serverOn;

  bool _userOn;
  bool _serverOn;

  AgentWebSearchAccess get access => AgentWebSearchAccess(
        userOn: () => _userOn,
        serverOn: () => _serverOn,
      );

  void flip({bool? userOn, bool? serverOn}) {
    if (userOn != null) _userOn = userOn;
    if (serverOn != null) _serverOn = serverOn;
  }
}

class _Harness {
  _Harness(this.container, this.prefs, this.api, this.reqs);
  final ProviderContainer container;
  final Prefs prefs;
  final ApiClient api;
  final List<_Req> reqs;

}

/// 起一个容器。两处刻意"不偷工"：
///  · `agentSessionProvider` 那行**照抄 main.dart 的装配表达式** —— 装配这一环必须进判词，
///    只在 UI 上摆开关、装配处没接，屏幕上看着全对而工具照挂，正是本次缺陷的原样；
///  · `remoteConfigProvider` **不 stub**，走一次真 `refresh()` 打假服务器 —— "服务端下发"
///    这条链（含 `ApiClient` 上那份读数）于是也是被测的一部分。
Future<_Harness> _mount({
  Map<String, Object> prefsSeed = const {},
  bool serverWebSearch = true,
  bool serverConfigArrived = true,
  String llmReplyText = '好，就按这个来。',
}) async {
  SharedPreferences.setMockInitialValues(prefsSeed);
  final prefs = Prefs(await SharedPreferences.getInstance());
  final reqs = <_Req>[];
  final api = ApiClient(
      api: AppConfig(baseUrl: 'http://127.0.0.1:9'), // 地址不参与：adapter 把请求截走
      prefs: prefs);
  api.http.httpClientAdapter = _StubAdapter(
    reqs: reqs,
    webSearchOn: serverWebSearch,
    llmReplyText: llmReplyText,
  );
  final container = ProviderContainer(overrides: [
    prefsProvider.overrideWithValue(prefs),
    apiClientProvider.overrideWithValue(api),
    agentSessionProvider
        .overrideWith((ref) => buildCocreateSession(ref.watch(apiClientProvider))),
  ]);
  addTearDown(container.dispose);
  if (serverConfigArrived) {
    // App 启动时的那一次拉取（`SessionNotifier.bootstrap` 里同一个入口）。
    await container.read(remoteConfigProvider.notifier).refresh();
  }
  return _Harness(container, prefs, api, reqs);
}

/// 只给会话级判词用的 ApiClient（不建容器）：出网同样走 adapter 假件。
Future<ApiClient> _apiWithStub({
  required Map<String, Object> prefsSeed,
  required List<_Req> reqs,
  bool serverWebSearch = true,
  bool webSearchThrows = false,
  String llmReplyText = '好，就按这个来。',
}) async {
  SharedPreferences.setMockInitialValues(prefsSeed);
  final prefs = Prefs(await SharedPreferences.getInstance());
  final api = ApiClient(
      api: AppConfig(baseUrl: 'http://127.0.0.1:9'), // 地址不参与：adapter 把请求截走
      prefs: prefs);
  api.http.httpClientAdapter = _StubAdapter(
    reqs: reqs,
    webSearchOn: serverWebSearch,
    webSearchThrows: webSearchThrows,
    llmReplyText: llmReplyText,
  );
  return api;
}

List<_Req> _toLlm(List<_Req> reqs) =>
    reqs.where((r) => r.path == '/v1/agent/llm').toList();

List<_Req> _toWebSearch(List<_Req> reqs) =>
    reqs.where((r) => r.path == kWebSearchPath).toList();

AgentSession _session(ProviderContainer c) => c.read(agentSessionProvider);

AgentBridgeSession _bridge(AgentSession s) {
  expect(s, isA<AgentBridgeSession>(),
      reason: '判词走的是线上那个真会话（AgentBridgeSession），不是为测试另写一个替身');
  return s as AgentBridgeSession;
}

List<String> _visibleToolNames(ProviderContainer c) =>
    _bridge(_session(c)).engine.registry.visible().map((t) => t.name).toList();

// —————————————————————————— MePage 挂载 ——————————————————————————

Future<void> _pumpMePage(
  WidgetTester tester, {
  Map<String, Object> prefsSeed = const {},
  required bool serverWebSearch,
}) async {
  SharedPreferences.setMockInitialValues(prefsSeed);
  final prefs = Prefs(await SharedPreferences.getInstance());
  await tester.pumpWidget(ProviderScope(
    overrides: [
      prefsProvider.overrideWithValue(prefs),
      sessionProvider.overrideWith((ref) => _QuietSession(ref)),
      remoteConfigProvider.overrideWith((ref) =>
          _Cfg(ref, _appConfigBody(agentWebSearch: serverWebSearch))),
    ],
    child: const MaterialApp(home: Scaffold(body: MePage())),
  ));
  // ListView 懒构建：这一格在中下部，不在视口里就压根没被 build 出来（构建号那格今天踩过）。
  // 固定帧数推进，不用 pumpAndSettle（本页有无限动画的部件时会挂死）。
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  await tester.dragUntilVisible(
    find.byKey(AgentWebSearchSettingsCard.rowKey),
    find.byType(ListView),
    const Offset(0, -240),
    maxIteration: 30,
  );
  await tester.pump(const Duration(milliseconds: 50));
}

List<String> _renderedTexts(WidgetTester tester) => tester
    .widgetList<Text>(find.descendant(
        of: find.byType(AgentWebSearchSettingsCard), matching: find.byType(Text)))
    .map((t) => t.data ?? '')
    .where((s) => s.trim().isNotEmpty)
    .toList();

void main() {
  // ────────────────────────────── ① 缺省不偷开 ──────────────────────────────
  test('判词① 本机没有偏好记录（用户从没拧过）⇒ 注册表里不许有 knowledge.web_search', () async {
    // 服务端运营位**是开的**：这一条只钉"用户侧缺省"，所以另一侧给足，
    // 防止拿"服务端也关着"当挡箭牌把这条假绿过去。
    final h = await _mount(prefsSeed: const {}, serverWebSearch: true);
    final names = _visibleToolNames(h.container);
    expect(names, isNot(contains(kWebSearchToolName)),
        reason: '无偏好记录 = 用户从没同意过出网 ⇒ 工具根本不挂（schema 一个字节都不进 prompt）。'
            '这条就是"默认不偷开"的钉子：以前它恒吃 agent_config 的构造缺省 true，谁都没问过用户');
    // 反向兜底：会话真装配起来了才说明上面那个"没有"是真没有（整条装配没跑也会假绿）。
    expect(names, contains(kLoadSkillToolName),
        reason: '其余工具照挂 —— 证明这是单独摘掉了联网检索，不是整条装配没跑');
    expect(
        _bridge(_session(h.container))
            .engine
            .registry
            .schemas()
            .map((s) => (s['function'] as Map)['name'])
            .toList(),
        isNot(contains(kWebSearchToolName)),
        reason: '发给模型的清单里也不许有它');
    expect(_toWebSearch(h.reqs), isEmpty, reason: '顺带：装配本身不许敲这条通道一下');
  });

  // ────────────────────────────── ② 服务端关 ⇒ 拧了也不挂 ──────────────────────────────
  //
  // 拆成两条是有原因的：`testWidgets` 的 `runTest` 用假时钟，`_mount` 里那一次真
  // `refresh()`（Dio 自带 connect/receive 计时器）在假时钟下永不返回 —— 引擎侧那条
  // 因此留在 `test()` 里跑真异步，屏幕侧那条才是 `testWidgets`。两侧喂的是**同一个
  // 偏好、同一个下发**，合起来才是"关着时既没挂、也说了实话"。
  test('判词② 服务端关着 + 用户已打开 ⇒ 工具根本不挂（引擎侧）', () async {
    final h = await _mount(prefsSeed: {_kPrefKey: true}, serverWebSearch: false);
    expect(_visibleToolNames(h.container), isNot(contains(kWebSearchToolName)),
        reason: '运营位关着时用户这边拧到什么都不能挂（真拦在服务端，端上更不许抢先替他打开）');
    expect(h.api.lastAppConfig, isNotNull,
        reason: '服务端确实说过话（不是"没拿到配置"那种蒙着关）—— 这条判词要的是"它说了关"');
    expect(agentWebSearchServerOnOfApi(h.api), isFalse);
    expect(_toWebSearch(h.reqs), isEmpty,
        reason: '用户开着、服务端关着 ⇒ 端侧一次都不许敲那条门（不是"敲了被 404 打回"）');
  });

  testWidgets('判词② 服务端关着 + 用户已打开 ⇒ 开关置灰、那句实话真在屏上（屏幕侧）',
      (tester) async {
    const seed = {_kPrefKey: true}; // 用户自己拧到过"开"
    await _pumpMePage(tester, prefsSeed: seed, serverWebSearch: false);
    final sw = tester.widget<Switch>(find.byKey(AgentWebSearchSettingsCard.switchKey));
    expect(sw.onChanged, isNull,
        reason: '置灰 = 压根点不动（onChanged 为 null），不是"点了再弹一句打不开"');
    expect(
        tester.widget<ListTile>(find.byKey(AgentWebSearchSettingsCard.rowKey)).onTap,
        isNull,
        reason: '整行的点击入口也要摘掉：留着就是一条"看着能点"的假路');
    expect(sw.value, isTrue,
        reason: '用户自己存的那个位置不许被服务端下发偷偷改写 —— 置灰是"不让改"，不是"替他改成关"');
    expect(find.text(AgentWebSearchSettingsCard.serverOffCopy), findsOneWidget,
        reason: '那句诚实说明必须真渲染在屏上（只写在 state 里、屏幕上一个字没有 = 演）');
    expect(
        find.text(AgentWebSearchSettingsCard.stateCopy(allowed: false, serverOn: false)),
        findsOneWidget,
        reason: '状态字要给的是"未生效"这一档，不许因为 thumb 在右就念成"已开启"');
  });

  // ────────────────────────────── ③ 两边都开 ⇒ 真挂上、真走那条路 ──────────────────────────────
  test('判词③ 服务端开 + 用户开 ⇒ 挂上，并且真走 /v1/agent/tools/web_search', () async {
    final h = await _mount(
      prefsSeed: {_kPrefKey: true, 'auth_access': 'at_test', 'auth_refresh': 'rt_test'},
      serverWebSearch: true,
    );
    expect(_visibleToolNames(h.container), contains(kWebSearchToolName),
        reason: '两个条件都成立时才挂 —— 与判词①② 合起来才是"取与"，缺一条都不成立');
    expect(kWebSearchPath, '/v1/agent/tools/web_search',
        reason: '端侧唯一检索通道是服务端那一条（围栏在 core/websearch.js），路径常量不许漂');

    final tool = _bridge(_session(h.container)).engine.registry.lookup(kWebSearchToolName);
    expect(tool, isNotNull);
    h.reqs.clear(); // 只看这一次调用发了什么（前面的 /v1/app/config 不算）

    final res = await tool!.execute(const AgentToolCallContext(
        sessionId: 's', turnIndex: 0, callId: 'c1', args: {'query': '夜色 微醺'}));

    expect(_toWebSearch(h.reqs), hasLength(1),
        reason: '一次调用恰好一次出网，不许多打（服务端审计 agent.web_search 才对得上）');
    expect(_toWebSearch(h.reqs).single.path, kWebSearchPath);
    expect(_toWebSearch(h.reqs).single.body.keys.toSet(), {'query'},
        reason: '请求体只有查询词：不带 user_id / 设备标识 / 会话 id（用户身份由服务端按 Bearer 认，'
            '端侧不自己塞）');
    expect(_toWebSearch(h.reqs).single.body['query'], '夜色 微醺', reason: '查询词**原样**发出，端侧不加工');
    expect(_toWebSearch(h.reqs).single.auth, contains('Bearer '),
        reason: '沿用 App 既有 Bearer 鉴权（这条通道不另起一套身份）');
    expect(res.content, contains('city_pop'),
        reason: '回来的四域词能用 —— 证明挂上的确是那条真通道，不是个空壳');
  });

  // ────────────────────────────── ④ 重启后保持 ──────────────────────────────
  test('判词④ 拧过的位置重启后还在（把已落盘的偏好原样重放成一次冷启动）', () async {
    // 第一次"开机"：没有记录 ⇒ 关；用户手动拧到开（界面上那颗钮走的同一个写入口）。
    SharedPreferences.setMockInitialValues({});
    final first = Prefs(await SharedPreferences.getInstance());
    expect(first.agentWebSearchEnabled, isFalse, reason: '无记录读到 false：缺省关是底线');
    await first.setAgentWebSearchEnabled(true);
    expect(first.agentWebSearchEnabled, isTrue);

    // "重启"：清掉端上的内存缓存，把**存储里那份**原样重放一遍再读（不是复用同一个对象）。
    final sp = await SharedPreferences.getInstance();
    final stored = <String, Object>{for (final k in sp.getKeys()) k: sp.get(k)!};
    expect(stored[_kPrefKey], isTrue, reason: '值必须真的落到偏好存储里，而不是只活在内存对象里');
    SharedPreferences.setMockInitialValues(stored); // 缓存清零 ⇒ 下一次 getInstance 是冷启动读取
    final second = Prefs(await SharedPreferences.getInstance());
    expect(second.agentWebSearchEnabled, isTrue,
        reason: '重启后还是用户上次拧的那个位置 —— 不保持的开关等于没有开关');
    // 而且这个位置真的决定挂不挂（装配读的就是同一份盘）。
    final on = await _mount(prefsSeed: {_kPrefKey: true}, serverWebSearch: true);
    expect(_visibleToolNames(on.container), contains(kWebSearchToolName));
    final off = await _mount(prefsSeed: {_kPrefKey: false}, serverWebSearch: true);
    expect(_visibleToolNames(off.container), isNot(contains(kWebSearchToolName)),
        reason: '存成关 ⇒ 摘掉；存成开 ⇒ 挂上 —— 屏幕上的位置和装配之间是通的');
  });

  // ────────────────────────────── ④b 用户真点那颗钮 ──────────────────────────────
  //
  // 两条各一次 `pumpWidget`：`ProviderScope` 的 overrides 只在首建时生效，同一个
  // testWidgets 里换 overrides 再 pump 一次会拿到**上一轮的容器**（今天踩过：第二次
  // pump 里服务端下发还是上一轮的那份 true）。一份屏一个容器，才判得准。
  testWidgets('判词④b 服务端开着时用户点那颗钮 ⇒ 屏上状态跟着翻、偏好真落盘', (tester) async {
    await _pumpMePage(tester, prefsSeed: const {}, serverWebSearch: true);
    final sw0 = tester.widget<Switch>(find.byKey(AgentWebSearchSettingsCard.switchKey));
    expect(sw0.value, isFalse, reason: '无偏好记录 ⇒ 那颗钮的起始位置必须在"关"（缺省关）');
    expect(sw0.onChanged, isNotNull, reason: '服务端开着 ⇒ 这颗把手必须能拧');

    await tester.tap(find.byKey(AgentWebSearchSettingsCard.switchKey));
    await tester.pump();

    expect(find.text(AgentWebSearchSettingsCard.stateCopy(allowed: true, serverOn: true)),
        findsOneWidget,
        reason: '点完屏上要给"已打开" —— 用户拧完看不见反馈，等于没给他控制');
    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool(_kPrefKey), isTrue,
        reason: '必须真落到偏好存储（判词④ 证的是重启后还在，这里证的是"点下去就落盘"）');
    final scope = ProviderScope.containerOf(
        tester.element(find.byKey(AgentWebSearchSettingsCard.rowKey)));
    expect(scope.read(agentWebSearchPrefProvider), isTrue);
    expect(scope.read(agentWebSearchAllowedProvider), isTrue,
        reason: '生效位也跟着翻 —— 装配与会话每回合读的就是这个判据');
  });

  testWidgets('判词④b 服务端关着时用户点那颗钮 ⇒ 点不动，偏好也不许被偷偷写成开',
      (tester) async {
    await _pumpMePage(tester, prefsSeed: const {}, serverWebSearch: false);
    final sw = tester.widget<Switch>(find.byKey(AgentWebSearchSettingsCard.switchKey));
    expect(sw.onChanged, isNull, reason: '运营位关着 ⇒ 这颗把手必须压根点不动');

    await tester.tap(find.byKey(AgentWebSearchSettingsCard.switchKey));
    await tester.tap(find.byKey(AgentWebSearchSettingsCard.rowKey));
    await tester.pump();

    final sp = await SharedPreferences.getInstance();
    expect(sp.getBool(_kPrefKey) ?? false, isFalse,
        reason: '点了两下（钮 + 整行）之后偏好仍是关 —— 置灰不是样式灰，写入这条真被堵死');
    final scope = ProviderScope.containerOf(
        tester.element(find.byKey(AgentWebSearchSettingsCard.rowKey)));
    expect(scope.read(agentWebSearchAllowedProvider), isFalse,
        reason: '生效位仍然是关 —— 用户开、服务端关 ⇒ 取与为关');
  });

  // ────────────────────────────── ⑤ 零钱字、零配额暗示 ──────────────────────────────
  testWidgets('判词⑤ 那一格屏上的文字零钱字，也不含"额度/次数"这类暗示', (tester) async {
    await _pumpMePage(tester, prefsSeed: {_kPrefKey: true}, serverWebSearch: true);

    // 屏上真渲染的那一格里的每一句（不是我手里的一份常量副本）。
    final shown = _renderedTexts(tester);
    expect(shown, isNotEmpty, reason: '这一格必须在屏上，且里面有文字可读');
    const moneyWords = [
      '钱', '积分', '额度', '价格', '费用', '成本', '免费', '涨价', '折扣', '扣',
      '⚡', '余额', '单价', '合计', '计费', '收费', '付费', '花费', '充值', '充钱',
    ];
    for (final line in shown) {
      for (final w in moneyWords) {
        expect(line, isNot(contains(w)),
            reason: '开关旁边一个字都不提钱：这是出网能力的同意闸，不是账本（v5.9.8 同一条口径）');
      }
      // "还能用几次 / 每天几次"这类配额话术同样是钱的暗示。
      expect(line, isNot(contains('次')), reason: '不许出现"能用几次"这类配额暗示');
      expect(line, isNot(contains('用量')), reason: '同上');
    }

    // 说明必须把"发什么、发给谁、App 不直连外面"三件事说清。
    final note = tester.widget<Text>(find.byKey(AgentWebSearchSettingsCard.noteKey)).data ?? '';
    expect(note, anyOf(contains('关键词'), contains('查询词')),
        reason: '要老实说清楚发出去的是查询词（歌名/风格词那类）');
    expect(note, contains('歌名'));
    expect(note, contains('风格'));
    expect(note, contains('服务器'), reason: '要说清是发给**我们的**服务器去检索');
    expect(note, contains('从不直接连接外部搜索引擎'),
        reason: '架构红线要写在开关旁边（与 shell_replica.dart 那条注释同一口径）');
    expect(find.text(AgentWebSearchSettingsCard.titleCopy), findsOneWidget,
        reason: '开关那一行本身也要在屏上（复刻线要引用"在「我的 → 端侧搜索」里打开"，就引这个标题）');
  });

  // ────────────────────────────── ⑥ 装配之后才关 ⇒ 一个字节都不许出去 ──────────────────────────────
  test('判词⑥ 装配时开着、之后才关掉 ⇒ 网关不发请求，并走既有的"没有真的去搜"那句实话', () async {
    final reqs = <_Req>[];
    final flip = _FlipAccess(userOn: true, serverOn: true);
    final api = await _apiWithStub(prefsSeed: {'auth_access': 'at_test'}, reqs: reqs);
    final session = _bridge(buildCocreateSession(api, webSearchAccess: flip.access));
    expect(session.engine.registry.lookup(kWebSearchToolName), isNotNull,
        reason: '装配那一刻两个条件都成立 ⇒ 挂着（与判词③ 同一侧）');

    // 用户此刻在「我的」里把它拧掉（装配期那份快照就此过期）。
    flip.flip(userOn: false);
    reqs.clear();

    final tool = session.engine.registry.lookup(kWebSearchToolName);
    expect(tool, isNotNull, reason: '本判词专门测"注册表还是旧快照"那个窗口：网关这一层必须自己挡住');
    final res = await tool!.execute(const AgentToolCallContext(
        sessionId: 's', turnIndex: 0, callId: 'c1', args: {'query': '夜色 微醺'}));

    expect(reqs, isEmpty,
        reason: '闸关着时连 post 都不许被调到 —— 不是"发出去让服务端 404 打回"那种假开关');
    expect(res.isError, isFalse, reason: '"用户没开这个能力"不是工具故障，不该进熔断');
    expect(res.data?['ok'], isFalse, reason: '回的是"没搜"这个事实（ok=false）');
    expect(res.content, contains('没有真的去搜'),
        reason: '走的是既有的那条诚实路径（knowledge_web_search_tool 的 ① 分支）：没搜就说没搜');
    expect(res.content, isNot(contains('搜过了')), reason: '更不许把没搜说成搜过');
  });

  // ────────────────────────────── ⑦ 每回合现取：清单里根本没有它 ──────────────────────────────
  test('判词⑦ 用户关掉之后，下一回合发给模型的能力清单里就没有它了（线级证据）', () async {
    final reqs = <_Req>[];
    final flip = _FlipAccess(userOn: true, serverOn: true);
    final api = await _apiWithStub(
        prefsSeed: {_kPrefKey: true, 'auth_access': 'at_test'}, reqs: reqs);
    // 关掉流式：这条判词要的是"发出去的那份清单"，整段一次给完即可，不必真流式。
    final session = _bridge(buildCocreateSession(
      api,
      config: const AgentEngineConfig(streamingEnabled: false),
      webSearchAccess: flip.access,
    ));

    await session.send('随便来点灵感');
    expect(_toLlm(reqs), isNotEmpty, reason: '模型那一回合真被打扰过一次（否则这条判词是假绿）');
    expect(_toLlm(reqs).single.toolNames(), contains(kWebSearchToolName),
        reason: '开着的时候它要在清单里，否则这条判词就成了"两边都不给"的假绿');

    flip.flip(userOn: false); // 用户在「我的」里拧掉
    await session.send('再来一句');
    expect(_toLlm(reqs).last.toolNames(), isNot(contains(kWebSearchToolName)),
        reason: '关着 ⇒ 这一回合发给模型的清单里根本没有这把能力：模型不会调它，也不会"调了才发现没开"。'
            '这条钉的就是老板要的"用户能控制"，不是"代码里接上了"');

    flip.flip(userOn: true); // 再打开也要能回来（不是一次性闸）
    await session.send('还是查一下吧');
    expect(_toLlm(reqs).last.toolNames(), contains(kWebSearchToolName),
        reason: '开关是双向的：拧回来就恢复，不用重启进程');
  });

  // ────────────────────────────── 护栏 ──────────────────────────────
  group('护栏', () {
    test('唯一判据：两个条件取与，缺一个就是关', () {
      expect(agentWebSearchAllowed(userOn: false, serverOn: false), isFalse);
      expect(agentWebSearchAllowed(userOn: true, serverOn: false), isFalse,
          reason: '用户开、服务端关 ⇒ 关（真拦在服务端，端上抢先挂就是替用户决定）');
      expect(agentWebSearchAllowed(userOn: false, serverOn: true), isFalse,
          reason: '服务端开、用户没开 ⇒ 关（出网必须用户点头）');
      expect(agentWebSearchAllowed(userOn: true, serverOn: true), isTrue);
    });

    test('服务端配置还没回来 ⇒ 按关处理，不许把"没有依据"折算成"能"', () {
      expect(agentWebSearchServerOn(null), isFalse);
      expect(agentWebSearchServerOn(RemoteConfig({'features': {}})), isFalse);
      expect(agentWebSearchServerOn(RemoteConfig(_appConfigBody(agentWebSearch: false))), isFalse);
      expect(agentWebSearchServerOn(RemoteConfig(_appConfigBody(agentWebSearch: true))), isTrue);
      expect(kAgentWebSearchFlag, 'agentWebSearch',
          reason: '键名与服务端 core/appconfig.js 的 FLAG_KEYS 同名，漂了就恒关（静默失效）');
    });

    test('关掉联网检索不许把伴创档误判成封顶形态（isCapped 那五条不许被一个用户开关凑齐）', () {
      // `isCapped` 里也用了 `!webSearchEnabled`：哪天有人把伴创改成单轮，用户一关搜索就会
      // 连带触发 restrictUser(只读白名单) —— 建议票与提问卡会被一起摘掉。现在就钉住"此刻不会发生"。
      const cocreate = AgentEngineConfig();
      expect(cocreate.webSearchEnabled, isFalse, reason: '构造缺省关（出网能力不靠缺省拿到）');
      expect(cocreate.isCapped, isFalse,
          reason: '关着联网检索 ≠ 封顶形态：伴创仍是多步、有技能、有建议票');
      expect(AgentEngineConfig.panelAssistant().isCapped, isTrue,
          reason: '封顶形态自己那五条仍然成立（与用户开关无关）');
      expect(cocreate.withWebSearch(true).webSearchEnabled, isTrue);
      expect(cocreate.withWebSearch(true).maxStepsPerTurn, cocreate.maxStepsPerTurn,
          reason: 'withWebSearch 只换那一项，其余原样 —— 别把它改成"顺手重置默认值"');
    });

    test('闸开着才准出网；闸关着时那个出口连 post 都不碰（单元级，不带会话）', () async {
      final posts = <String>[];
      final off = gatedWebSearchGateway(
        post: (path, body) async {
          posts.add(path);
          return {'ok': true};
        },
        allowed: () => false,
      );
      final r = await off(const WebSearchQuery(keyword: '夜色', maxResults: 6));
      expect(posts, isEmpty, reason: '关着 ⇒ 一次都不许发');
      expect(r.ok, isFalse);
      expect(r.reason, kWebSearchBlockedReason);

      final on = gatedWebSearchGateway(
        post: (path, body) async {
          posts.add(path);
          return {'ok': true, 'query_hash': 'h2'};
        },
        allowed: () => true,
      );
      final r2 = await on(const WebSearchQuery(keyword: '夜色 微醺', maxResults: 6));
      expect(posts, [kWebSearchPath], reason: '开着 ⇒ 恰好一次，走的是那条唯一通道');
      expect(r2.ok, isTrue);
      expect(r2.queryHash, 'h2');
    });
  });
}
