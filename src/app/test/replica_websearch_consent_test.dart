import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart' hide Intent; // Intent 与 models 里的意图卡同名，让给业务模型
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/agent/agent_web_search.dart';
import 'package:musicbox/features/agent/tools/knowledge_web_search_tool.dart';
import 'package:musicbox/features/create/shell_replica.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 复刻档「联网搜索，分析风格」这颗钮的**用户同意闸**判词（2026-11-30）。
///
/// 缺陷本体：这颗钮与智能体 `knowledge.web_search` 走**同一条出网通道**
/// （`POST /v1/agent/tools/web_search`，唯一围栏在 `src/server/core/websearch.js`，运营位
/// `agentWebSearch` 缺省关，真拦在 `src/server/api/agent.js:419`），可端侧**没有任何用户开关** ——
/// 用户无法拒绝"把我的搜索词发出去"（老板原话：「我的里根本没有，用户怎么控制端侧搜索」）。
///
/// 这里钉的是「这颗钮吃的是 `search-toggle` 落地的同一个开关」：偏好键与判据的唯一真源在
/// `features/agent/agent_web_search.dart`（**用户开关 ∧ 服务端运营位**，两边缺省都是关）。
/// 本档不另造开关、不另起偏好键、不复制判定 —— 判词也就此钉住"没同意就不许出网"。
///
/// 与 replica_jump_test.dart 的分工：那份钉跳线（每一跳点得动、失败有终态），那份不管出不出网；
/// 本份钉"没同意就不许出网"。两条不许互相顶，那份已钉的「联网搜索，分析风格」字面串也不许改。
///
/// 判词只量语义/结构（请求有没有发、路径是什么、命中还在不在、那句话有没有真渲染），
/// 不钉模型生成的字面串，也不钉服务端返回的自由文本。

// —————————————————————————— 假出口：出网次数在这里数 ——————————————————————————

/// 记录每一次真出网的 Dio 出口。
///
/// 为什么钉在 Dio 适配层、而不是 ApiClient 的方法层：这颗钮的网关是
/// `api.send(() => api.http.post(path, data: body))`（shell_replica 里那段接线）——
/// 只数 ApiClient 的方法会把"偷偷新开的出网口"数漏，而 ① 要的正是
/// **「没有任何一次 /v1/agent/tools/web_search 请求」**这种"零"，零必须是**最靠外那一层**的零。
class _OutboundRecorder {
  final List<String> paths = [];
  final List<Object?> bodies = [];

  int get webSearchCalls => paths.where((p) => p == kWebSearchPath).length;

  Dio build(Object? Function(String path, Object? body) respond,
      {Future<void> Function(String path)? gate}) {
    return Dio()
      ..options.connectTimeout = const Duration(milliseconds: 500)
      ..httpClientAdapter = _Adapter((p, b) async {
        if (gate != null) await gate(p);
        paths.add(p);
        bodies.add(b);
        return respond(p, b);
      });
  }
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.onRequest);
  final Future<Object?> Function(String path, Object? body) onRequest;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final body = await onRequest(options.path, options.data);
    return ResponseBody.fromString(
      jsonEncode(body ?? const <String, dynamic>{}),
      200,
      headers: {
        HttpHeaders.contentTypeHeader: [ContentType.json.mimeType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// 假服务端：web_search 与 replica/analyze 两条出网都记次数（其余一律炸）。
class _FakeApi implements ApiClient {
  _FakeApi();

  final _OutboundRecorder rec = _OutboundRecorder();

  /// true = 归纳单**发出去但不回来**：把屏幕停在"命中已展示、正在归纳"那一帧，
  /// 好让 ③ 判"命中结果照旧原样可见"（成功回来后整屏换成谱卡，命中就下屏了）。
  bool hangAnalyze = false;

  late final Dio _dio = rec.build(_respond, gate: (path) {
    if (hangAnalyze && path == '/v1/replica/analyze') {
      return Completer<void>().future; // 永不完成：这一单还挂在路上
    }
    return Future<void>.value();
  });

  /// 服务端 `core/websearch.js` 的形状（契约 v5.5.4）。null = 用下面那份默认命中。
  Map<String, dynamic>? webSearchBody;

  int analyzeCalls = 0;

  static const String hitTitleA = 'City Pop 的黄金十年';
  static const String hitTitleB = '90 年代日本流行';
  static const String profileSummary = '都市夜色配鼓机。';

  Map<String, dynamic> get _defaultWebSearch => {
        'ok': true,
        'query_hash': 'qh_1',
        'results': [
          {
            'title': hitTitleA,
            'url': 'https://example.org/a',
            'snippet': '都市夜色与鼓机。'
          },
          {
            'title': hitTitleB,
            'url': 'https://example.org/b',
            'snippet': '合成器与放克贝斯。'
          },
        ],
        'domains': {
          'moods': ['怀旧'],
          'genres': ['City Pop'],
          'style_words': ['霓虹'],
          'voice': ['女声'],
        },
      };

  Map<String, dynamic> get _defaultAnalyze => {
        'profile': {
          'id': 'rp_1',
          'source_kind': 'web',
          'title': '90 年代的 city pop',
          'features': {
            'moods': ['怀旧'],
            'genres': ['City Pop'],
            'style_words': ['霓虹'],
            'voice': ['女声'],
          },
          'bpm_est': 108,
          'summary': profileSummary,
          'confidence': 0.71,
          'degraded': false,
          'created_at': 0,
        },
      };

  Object? _respond(String path, Object? body) {
    if (path == kWebSearchPath) return webSearchBody ?? _defaultWebSearch;
    if (path == '/v1/replica/analyze') {
      analyzeCalls++;
      return analyzeBodyOverride ?? _defaultAnalyze;
    }
    throw UnimplementedError('复刻同意闸用例没准备好的出网路径：$path');
  }

  Map<String, dynamic>? analyzeBodyOverride;

  @override
  Dio get http => _dio;

  /// 归纳单**也必须从同一条 Dio 走**：本份判词的"零出网"是靠最外层那台适配器数出来的，
  /// 要是这里图省事直接 `return fakeMap`，`/v1/replica/analyze` 就从计数里消失了 ——
  /// 那 ① 的"整条链零出网"就成了一句没测的漂亮话。
  @override
  Future<Map> replicaAnalyze(
      {required String kind, String? ref, String? query, String? title}) async {
    final r = await _dio.post('/v1/replica/analyze', data: {
      'kind': kind,
      if (ref != null) 'ref': ref,
      if (query != null) 'query': query,
      if (title != null) 'title': title,
    });
    return Map<String, dynamic>.from(r.data as Map);
  }

  @override
  Future<dynamic> send(Future<Response> Function() f) async => (await f()).data;

  // ApiClient 是具体类：本用例只走 web 这一条链，其余一律炸（不许偷偷多打一次真调用）。
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('复刻同意闸用例没准备好的调用：${invocation.memberName}');
}

// —————————————————————————— 容器与挂载 ——————————————————————————

/// 服务端下发位（真源 = `core/appconfig.js` 的 feature_flags；端侧只读
/// GET /v1/app/config 里那份判定结果，绝不自己再判一次）。
class _Cfg extends RemoteConfigNotifier {
  _Cfg(super.ref, Map<String, dynamic> data) {
    state = RemoteConfig(data);
  }

  @override
  Future<void> refresh() async {}
}

/// 重启后 `main.dart` 会重新 `getInstance()` 再包一个 Prefs —— 这就是那条路。
Future<Prefs> _freshPrefs() async => Prefs(await SharedPreferences.getInstance());

/// [serverWebSearch] = 服务端 `agentWebSearch` 下发结果。
/// 本机偏好**刻意不在这里塞**：① 要的就是"没有这条记录"；② ③ ④ 一律走智能体那侧的
/// 同一个写入口（`agentWebSearchPrefProvider.notifier.setEnabled`）去拧 —— 复刻侧不许有
/// 第二条写路径，判词也不该靠抄键名来把它打开。
Future<ProviderContainer> _mount(
  WidgetTester tester,
  _FakeApi api, {
  bool serverWebSearch = true,
  Prefs? prefs,
}) async {
  final c = ProviderContainer(overrides: [
    apiClientProvider.overrideWithValue(api),
    prefsProvider.overrideWithValue(prefs ?? await _freshPrefs()),
    remoteConfigProvider.overrideWith((ref) => _Cfg(ref, {
          'features': {'agentWebSearch': serverWebSearch},
        })),
    wsClientProvider.overrideWithValue(
        WsClient(wsUrl: 'ws://127.0.0.1:9/x', tokenProvider: () => null)),
  ]);
  addTearDown(c.dispose);
  await tester.pumpWidget(UncontrolledProviderScope(
    container: c,
    child: const MaterialApp(home: Scaffold(body: ShellReplica())),
  ));
  await _settle(tester);
  return c;
}

/// 有界推进：主按钮 `loading: busy` 是无限动画，`pumpAndSettle` 会替它转死（今天踩过）。
Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

Finder get _queryField => find.byWidgetPredicate((w) =>
    w is TextField && (w.decoration?.hintText ?? '').contains('歌名或一句话描述'));

Finder get _searchCta => find.text('联网搜索，分析风格');

/// 那颗钮现在点不点得动（置灰 = onPressed 为 null，与"看不见"是两回事）。
bool _ctaEnabled(WidgetTester tester) => tester
        .widget<FilledButton>(
            find.ancestor(of: _searchCta, matching: find.byType(FilledButton)))
        .onPressed !=
    null;

/// 滚动到某个东西并确认它真被画出来了（ListView 是懒建的：不在视口里 = 根本没建，
/// 直接 expect 会把"其实存在"误判成"没展示"；先滚过去再断，才是"这一屏看得见"）。
Future<void> _reveal(WidgetTester tester, Finder target) async {
  await tester.scrollUntilVisible(target, 220,
      scrollable: find.byType(Scrollable).first);
  await _settle(tester, frames: 2);
}

/// 那颗钮旁边那一块只读说明（按门面 key 定位，不靠文案找控件）。
Finder get _gateNote => find.byKey(kReplicaWebSearchNoteKey);

List<String> _gateNoteTexts(WidgetTester tester) => tester
    .widgetList<Text>(
        find.descendant(of: _gateNote, matching: find.byType(Text)))
    .map((t) => t.data ?? '')
    .toList();

/// 通过智能体那侧的**同一个写入口**打开用户开关（复刻侧不许有第二条写路径）。
Future<void> _userTurnsItOn(WidgetTester tester, ProviderContainer c) async {
  await c.read(agentWebSearchPrefProvider.notifier).setEnabled(true);
  await _settle(tester);
}

Future<void> _typeAndTap(WidgetTester tester, String q) async {
  await tester.enterText(_queryField, q);
  await _settle(tester, frames: 2);
  await tester.tap(_searchCta);
  await _settle(tester);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues(const <String, Object>{}));

  // —————————————————————————— ① 防偷发的钉子 ——————————————————————————
  //
  // 没有用户偏好记录 = 用户从没同意过 ⇒ 这条通道**一个请求都不许发**：缺省必须是关
  // （fail-closed），而不是"先搜了再说"。修复前这一条是真红的：Expected <0> / Actual <1>。

  testWidgets('① 缺省无偏好记录：点「联网搜索，分析风格」不许发出任何 web_search 请求',
      (tester) async {
    final api = _FakeApi();
    await _mount(tester, api, serverWebSearch: true);

    expect(_ctaEnabled(tester), isFalse,
        reason: '没同意过 ⇒ 这颗钮得置灰，而不是亮着等用户按下去吃一个服务端 404');

    await _typeAndTap(tester, '90 年代的 city pop');

    expect(api.rec.webSearchCalls, 0,
        reason: '用户从没同意过 ⇒ 搜索词一个字都不许出网（这条通道与智能体同一把出网口，'
            '偷发一次就是替用户做了他没做的决定）');
    expect(api.rec.paths, isEmpty,
        reason: '整条链零出网：连 /v1/replica/analyze 也不许派 —— 没搜就归纳 = 拿服务端'
            '自己的词典冒充"搜过了"');
    expect(api.analyzeCalls, 0, reason: '同上：归纳单也不许派');
  });

  testWidgets('①b 卡片与键盘回车这两条旁路同样不许出网', (tester) async {
    final api = _FakeApi();
    await _mount(tester, api, serverWebSearch: true);

    await tester.enterText(_queryField, '海边晚风');
    await _settle(tester, frames: 2);
    await tester.tap(find.text('搜歌名')); // 旁路一：卡片（有词就直接搜）
    await _settle(tester);
    await tester.testTextInput.receiveAction(TextInputAction.search); // 旁路二：回车
    await _settle(tester);

    expect(api.rec.webSearchCalls, 0,
        reason: '三条触发路径只共用一个闸门；只要有一条旁路还能出网，这颗开关就是假的');
    expect(api.rec.paths, isEmpty, reason: '旁路也零出网');

    // 旁路被闸下来也不许"点了没反应"（这条线上真机抱怨过两次的形状），而且口径必须是
    // **没搜** —— 说成"没结果"就是把没做冒充成做过了（端侧工具的三条红线之一）。
    await _reveal(tester, find.textContaining('没搜'));
    expect(find.textContaining('没搜'), findsWidgets,
        reason: '闸门拦下来要说实话：这一次压根没搜');
    expect(find.textContaining('没结果'), findsNothing,
        reason: '「没搜」绝不许被说成「没结果」—— 两者混为一谈就是这条通道最早那条谎');
  });

  // —————————————————————————— ② 服务端关 ⇒ 仍然不许发 ——————————————————————————

  testWidgets('② 服务端 agentWebSearch 关 + 用户开：零请求，且那句诚实说明真渲染在屏上',
      (tester) async {
    final api = _FakeApi();
    final c = await _mount(tester, api, serverWebSearch: false);
    await _userTurnsItOn(tester, c);

    expect(c.read(agentWebSearchPrefProvider), isTrue,
        reason: '用户这半边确实开着 —— 本条要钉的是服务端那半边单独就能拦住');
    expect(c.read(agentWebSearchAllowedProvider), isFalse,
        reason: '判据 = 用户开 ∧ 服务端开：服务端关 ⇒ 关');

    await _typeAndTap(tester, '90 年代的 city pop');

    expect(api.rec.webSearchCalls, 0,
        reason: '运营位关着时按下去拿一个 404 回来当"搜过了"，比根本没有开关更糟');
    expect(api.rec.paths, isEmpty, reason: '零出网：连 404 都不该去拿');
    expect(api.analyzeCalls, 0, reason: '更不许接着派归纳单');
    expect(_ctaEnabled(tester), isFalse, reason: '服务端关 ⇒ 置灰（不藏、也不装得能点）');

    // 诚实说明必须**真渲染**（不许只断 state）：真在树里、真挂在来源页这一屏里、真有高度。
    final line = find.text(kReplicaWebSearchDisclosure);
    expect(line, findsOneWidget, reason: '那颗钮旁边必须有一句只读说明');
    expect(find.ancestor(of: line, matching: find.byType(ListView)), findsOneWidget,
        reason: '说明必须挂在来源页这一屏里 —— 浮层/toast 会自己消失，等于没说');
    expect(tester.getRect(line).height, greaterThan(0), reason: '真画出来了，不是 0 高占位');

    // 三条语义各就位：发给谁 / 谁去外部检索 / 端侧不直连外部引擎。
    for (final phrase in ['我们的服务器', '由服务器去检索', '从不直连']) {
      expect(
          find.descendant(of: _gateNote, matching: find.textContaining(phrase)),
          findsWidgets,
          reason: '只读说明必须能回答"会发什么、发给谁、谁去外部检索"（架构红线：App 从不直连'
              '外部引擎）—— 少任何一条都不算把话说明白');
    }
    // 还得让用户知道"现在为什么点不动"：服务端关着要说实话，而不是灰在屏幕上等人猜。
    expect(
        find.descendant(of: _gateNote, matching: find.textContaining('服务器这边暂时没开放')),
        findsOneWidget,
        reason: '服务端关着时要说清是后台没开放 —— 不许让用户以为是自己歌名填错了');
  });

  // —————————————————————————— ③ 两个都开 ⇒ 真发、命中照旧可见 ——————————————————————————

  testWidgets('③ 服务端开 + 用户开：真发一次且路径就是 kWebSearchPath，命中结果照旧原样可见',
      (tester) async {
    final api = _FakeApi()..hangAnalyze = true; // 停在"命中已展示、正在归纳"那一帧
    final c = await _mount(tester, api, serverWebSearch: true);
    await _userTurnsItOn(tester, c);

    expect(_ctaEnabled(tester), isTrue,
        reason: '两半都开 ⇒ 这颗钮必须点得动 —— 闸门锁死正常路径也是缺陷');

    await _typeAndTap(tester, '90 年代的 city pop');

    expect(api.rec.webSearchCalls, 1, reason: '真出网：一次，不多不少');
    expect(api.rec.paths.first, kWebSearchPath,
        reason: '必须走服务端唯一通道（围栏唯一在 core/websearch.js，端侧不许另找检索源）');
    expect('${(api.rec.bodies[0] as Map)['query']}', '90 年代的 city pop',
        reason: '发出去的就是用户填的那个词（原样，不带标识、不改写）');

    // 命中结果**原样**可见（shell_replica 里 :574 那条行为不许退化）：条数 + 每条标题 + 摘要，
    // 都真在来源页这一屏里，而不是只进了 state。
    for (final t in [
      find.textContaining('联网检索 · 公开资料命中 2 条'),
      find.text(_FakeApi.hitTitleA),
      find.text(_FakeApi.hitTitleB),
      find.textContaining('都市夜色与鼓机'),
      find.textContaining('正在按命中的公开资料归纳风格'),
    ]) {
      await _reveal(tester, t);
      expect(t, findsOneWidget,
          reason: '命中结果必须真在来源页这一屏里看得见（条数、两条标题、摘要、以及"正在归纳"那句）—— '
              '只进 state 不算展示，命中被吞一半也不算展示');
      expect(tester.getRect(t).height, greaterThan(0), reason: '真画出来了，不是 0 高占位');
    }
  });

  testWidgets('③b 正常路径没被闸改坏：命中之后归纳照旧接上、谱卡照旧出来', (tester) async {
    final api = _FakeApi();
    final c = await _mount(tester, api, serverWebSearch: true);
    await _userTurnsItOn(tester, c);

    await _typeAndTap(tester, '90 年代的 city pop');

    expect(api.rec.webSearchCalls, 1, reason: '检索照旧发');
    expect(api.analyzeCalls, 1, reason: '命中之后照旧交给服务端归纳');
    await _reveal(tester, find.textContaining(_FakeApi.profileSummary));
    expect(find.textContaining(_FakeApi.profileSummary), findsOneWidget,
        reason: '归纳出的画像照旧上屏 —— 本条钉的是"只是加了一道闸，不是重做那个功能"');
    expect(find.text('按这个风格写一首新的'), findsOneWidget,
        reason: '后续跳线（replica_jump_test 钉着的）不许因为加闸断掉');
  });

  testWidgets('③c 两个都开、但服务端说没源（ok=false）：照旧说"没搜成"，不许演成没结果',
      (tester) async {
    final api = _FakeApi()
      ..webSearchBody = {
        'ok': false,
        'results': const [],
        'reason': '当前没有可用的联网检索源',
      };
    final c = await _mount(tester, api, serverWebSearch: true);
    await _userTurnsItOn(tester, c);

    await _typeAndTap(tester, '冷门到不存在的歌名');

    expect(api.rec.webSearchCalls, 1, reason: '两个都开 ⇒ 该发就真发（闸不是常量关）');
    await _reveal(tester, find.textContaining('联网检索 · 没搜成'));
    expect(find.textContaining('联网检索 · 没搜成'), findsOneWidget,
        reason: 'ok=false = 压根没搜（没源），与"搜了但没结果"是两件事 —— 这条口径来自端侧'
            '工具的三条红线，加了闸也不许退化成"没结果"');
    await _reveal(tester, find.textContaining('当前没有可用的联网检索源'));
    expect(find.textContaining('当前没有可用的联网检索源'), findsOneWidget,
        reason: '服务端给的人话原因原样转达');
    expect(api.analyzeCalls, 0, reason: '没搜成就不许再派归纳单冒充搜过了');
  });

  // —————————————————————————— ④ 与智能体同一个键，重启后保持 ——————————————————————————

  testWidgets('④ 开关重启后保持：与智能体读同一个键，复刻侧没有复制一份状态', (tester) async {
    final api = _FakeApi();
    final c1 = await _mount(tester, api, serverWebSearch: true);

    // 从智能体那侧唯一的写入口打开（「我的」那一格走的就是它）。
    await _userTurnsItOn(tester, c1);
    expect(_ctaEnabled(tester), isTrue,
        reason: '屏幕必须跟着那颗开关走 —— 复刻侧若复制了一份自己的状态，这里就会停在旧值');
    expect(c1.read(agentWebSearchPrefProvider), isTrue);

    // 落到盘上才叫"保持"：换一个 Prefs 实例（= 重启后 main.dart 重新 getInstance）再挂一棵树。
    final persisted = await _freshPrefs();
    expect(persisted.agentWebSearchEnabled, isTrue,
        reason: '同一个偏好键落到 SharedPreferences（键的唯一真源在 core/config.dart，本档'
            '不另起一个）—— 只在内存里开的开关，重启就骗人了');

    final api2 = _FakeApi();
    final c2 = await _mount(tester, api2, serverWebSearch: true, prefs: persisted);
    // 反自欺（`search-toggle` 今天被这个坑过一次）：同一个 testWidgets 里换容器再 pump，
    // 拿到上一轮容器会让一切"看起来对"。这里正面钉死第二棵树挂在 **c2 + api2** 上：
    // 新容器读得到那份偏好，而**旧容器那条路一次都没被打过**。
    expect(c2.read(agentWebSearchPrefProvider), isTrue,
        reason: '新容器必须从盘上重放出那份偏好（不是继承旧容器的内存值）');
    expect(c1.read(agentWebSearchPrefProvider), isTrue);
    expect(_ctaEnabled(tester), isTrue, reason: '重启后仍然认这份偏好');

    // 认偏好 ≠ 开机自搜：这一屏还没点，就该是零出网。
    expect(api2.rec.webSearchCalls, 0, reason: '开机自搜 = 偷发');
    await _typeAndTap(tester, '重启后再搜');
    expect(api2.rec.webSearchCalls, 1, reason: '偏好保持住了 ⇒ 点了就真发得出去');
    expect(api2.rec.paths.first, kWebSearchPath);
    expect(api.rec.webSearchCalls, 0,
        reason: '打的必须是**新**那棵树的新假客户端 —— 落到旧容器/旧出口上，这条"重启后保持"就是假的');
  });

  testWidgets('④b 用户在智能体那一侧关掉，复刻这颗钮当场跟着置灰（没有第二份状态）',
      (tester) async {
    final api = _FakeApi();
    final c = await _mount(tester, api, serverWebSearch: true);
    await _userTurnsItOn(tester, c);
    expect(_ctaEnabled(tester), isTrue);

    await c.read(agentWebSearchPrefProvider.notifier).setEnabled(false);
    await _settle(tester);

    expect(_ctaEnabled(tester), isFalse,
        reason: '唯一判据 + 唯一状态位：那边一关，这边立刻灰 —— 屏幕与出网判据不许各说各话');
    await _typeAndTap(tester, '关掉之后还想搜');
    expect(api.rec.webSearchCalls, 0, reason: '关完之后照样零出网');
  });

  // —————————————————————————— ⑤ 那一行零钱字 ——————————————————————————

  testWidgets('⑤ 那颗钮旁边那一行零钱字，也不许暗示"能用几次/额度"', (tester) async {
    final api = _FakeApi();
    final c = await _mount(tester, api, serverWebSearch: true);
    await _userTurnsItOn(tester, c);

    final texts = _gateNoteTexts(tester);
    expect(texts, isNotEmpty, reason: '连说明都没渲染，"零钱字"就只是没测');
    // 与 scripts/verify_agent_ui.mjs 的 PRICE_WORDS 同一族（那条机检只扫 features/agent/**，
    // 复刻这一档不在它范围内 —— 所以由这条判词替机检把这一行看住）。
    const moneyWords = [
      '⚡', '钱', '积分', '余额', '额度', '单价', '合计', '价格', '计费', '收费', '付费',
      '花费', '费用', '成本', '免费', '扣', '充', '涨价', '折扣',
      // 「能用几次」是同一件事的另一种说法，一样不许出现。
      '次数', '次',
    ];
    for (final line in texts) {
      for (final w in moneyWords) {
        expect(line, isNot(contains(w)),
            reason: '这一行只讲"发什么、发给谁、谁去检索"，既不提钱也不提配额 —— 这个产品里'
                '一个字都不提钱（v5.9.8 同口径）。踩雷的字：「$w」，原文：$line');
      }
    }
    // 那颗钮的既有文案不许被顺手改掉（replica_jump_test :323 也钉着同一条）。
    expect(find.text('联网搜索，分析风格'), findsOneWidget);
  });

  testWidgets('⑤b 闸门关着那一屏（说明 + 拦下来那句）同样零钱字、零配额暗示', (tester) async {
    final api = _FakeApi();
    await _mount(tester, api, serverWebSearch: true); // 缺省关：用户没同意过

    // 那颗钮是灰的（按不动），所以走卡片这条旁路去触发那一句实话 ——
    // "灰了就没有任何反馈"正是这条线上被真机抱怨过的形状。
    await tester.enterText(_queryField, '关着也要试一下');
    await _settle(tester, frames: 2);
    await tester.tap(find.text('搜歌名'));
    await _settle(tester);
    await _reveal(tester, find.textContaining('没搜'));

    // 整屏扫（说明块 + 落下来的那句 + 那颗钮的文案），不只扫我新写的那一行 ——
    // 钱字一旦从"补的那句"漏进"拦下来那句"，用户看到的就是配额告示牌。
    final all = tester
        .widgetList<Text>(find.byType(Text))
        .map((t) => t.data ?? '')
        .where((t) => t.isNotEmpty)
        .toList();
    expect(all.where((t) => t.contains('联网搜')), isNotEmpty,
        reason: '这一屏连那颗钮都没扫到，就是没测');
    for (final line in all) {
      for (final w in const [
        '⚡', '钱', '积分', '余额', '额度', '单价', '合计', '价格', '计费', '收费', '付费',
        '花费', '费用', '成本', '免费', '扣', '充', '涨价', '折扣', '次数', '次',
      ]) {
        expect(line, isNot(contains(w)),
            reason: '闸门这一屏不许出现钱与配额的字样。踩雷：「$w」，原文：$line');
      }
    }
    expect(api.rec.webSearchCalls, 0, reason: '顺手再钉一次：这一屏的试一下也没偷发');
  });
}
