import 'dart:async';

import 'package:flutter/material.dart' hide Intent; // Intent 与 models 里的意图卡同名，让给业务模型
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/models.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/create/intent_flow_page.dart';
import 'package:musicbox/features/create/shell_replica.dart';

/// 复刻档的**跳线**判据（2026-11-30）：钉的是"每一跳点得动、看得见去处、失败有终态"，
/// 与 replica_ui_test.dart（静态渲染/谱面诚实性）互补 —— 那份一条 tap 都没有，
/// 于是"分析失败只剩一个永不结束的转圈"、"复用谱点了没反应"、"出歌把整个 App 壳顶掉"
/// 三条真机病灶全都能绿着过闸门。
///
/// 假客户端按方法白名单实现，其余一律炸（`noSuchMethod`）——
/// 谁往链路上偷偷加一次真实调用，这里就先红，而不是静默走到线上。
class _FakeApi implements ApiClient {
  // —— 可编程的响应 ——
  List<Work> worksResult = [
    Work(id: 'w_1', title: '参考曲 A', status: 'ready', durationSec: 180, createdAt: 0),
  ];
  Map replicaAnalyzeResult = {'job_id': 'j_1'};
  Job Function(String id) jobFor = (_) =>
      Job(id: 'j_1', type: 'replica_analyze', status: 'failed', progress: 40, note: 'ASR 没听到可用的内容');
  List<ReplicaProfile> profilesResult = const [];
  Object? feedbackError; // 非 null = 建卡失败
  String? feedbackReturn = 'in_1';
  bool feedbackHang = false; // true = 请求吊住：只验"送出去的是什么"，不进收敛阶段

  // —— 调用记录（判词读它，不读界面猜）——
  int analyzeCalls = 0;
  int intentCalls = 0;
  int feedbackCalls = 0;
  String? lastFeedbackText;
  String? lastFeedbackLyrics;

  @override
  Future<(List<Work>, String?)> works({
    bool mine = true,
    String? genre,
    String? mood,
    int? bpmMin,
    int? bpmMax,
    String? q,
    String? cursor,
  }) async =>
      (worksResult, null);

  @override
  Future<Map> replicaAnalyze(
      {required String kind, String? ref, String? query, String? title}) async {
    analyzeCalls++;
    return replicaAnalyzeResult;
  }

  @override
  Future<Job> job(String id) async => jobFor(id);

  @override
  Future<List<ReplicaProfile>> replicaProfiles({String? jobId}) async =>
      profilesResult;

  @override
  Future<String> replicaFeedback(String profileId, String text,
      {String? lyrics}) async {
    feedbackCalls++;
    lastFeedbackText = text;
    lastFeedbackLyrics = lyrics;
    if (feedbackHang) return Completer<String>().future;
    if (feedbackError != null) throw feedbackError!;
    return feedbackReturn!;
  }

  // 一律吊住不完成：面板会周期轮询它们，而假客户端"抛错"会留下 dispose 之后还在用 ref
  // 的尾巴，把测试自己搞红。本用例只钉壳交给面板的接线，不验面板内部。
  @override
  Future<Intent> intent(String id) {
    intentCalls++;
    return Completer<Intent>().future;
  }

  @override
  Future<Intent> intentPatch(String id, Map<String, dynamic> patch) =>
      Completer<Intent>().future;

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('复刻跳线用例没准备好的调用：${invocation.memberName}');
}

ReplicaProfile _profile({String id = 'rp_1', String title = '我的参考曲'}) => ReplicaProfile(
      id: id,
      sourceKind: 'web',
      sourceRef: 'h_1',
      title: title,
      moods: const ['欢快'],
      genres: const ['电子'],
      styleWords: const ['温暖'],
      voice: const ['女声'],
      bpmEst: 110,
      summary: '轻快电子配温暖钢琴。',
      confidence: 0.72,
      degraded: false,
      createdAt: 0,
    );

/// 本机偏好**空表**：复刻档的出网同意闸读本机偏好（2026-11-30），没有这条线，
/// provider 在 build 里就炸 —— 生产由 main.dart 注入，测试容器必须自己接上。
/// 空表 = 没有任何偏好记录 = 端侧搜索缺省关，正是被测的缺省。
late Prefs _prefs;

List<Override> _ovrs(_FakeApi? api) => [
      apiClientProvider.overrideWithValue(api ?? _FakeApi()),
      prefsProvider.overrideWithValue(_prefs),
      // 收敛面板 initState 会订阅 WSS；真 WsClient 要 configProvider（测试容器里没有，
      // 它自己就 UnimplementedError 了）—— 给一条不连线的假通道，面板只管收事件
      wsClientProvider.overrideWithValue(
          WsClient(wsUrl: 'ws://127.0.0.1:9/x', tokenProvider: () => null)),
    ];

Widget _host(Widget child, {_FakeApi? api}) {
  return ProviderScope(
    overrides: _ovrs(api),
    child: MaterialApp(home: Scaffold(body: child)),
  );
}

Future<void> _mount(WidgetTester tester, Widget child,
    {_FakeApi? api, ProviderContainer? container, bool settle = true}) async {
  await tester.pumpWidget(container != null
      ? UncontrolledProviderScope(
          container: container,
          child: MaterialApp(home: Scaffold(body: child)),
        )
      : _host(child, api: api));
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await _settle(tester, frames: 16); // 上一棵树还挂着无限动画时，pumpAndSettle 会替它转死
  }
}

/// 有转圈（`loading: busy` 的主按钮 / CircularProgressIndicator）或轮询定时器在场时，
/// `pumpAndSettle` 会自己转死（无限动画永远不"settle"）—— 这类场景一律有界推进。
Future<void> _settle(WidgetTester tester, {int frames = 12}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 40));
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(const <String, Object>{});
    _prefs = Prefs(await SharedPreferences.getInstance());
  });
  // ————————————————— 歌词：AI 填词这条跳线要看得见、给得出选择 —————————————————

  testWidgets('谱卡有歌词框，且说清「不填由 AI 按这份画像写词」', (tester) async {
    final c = ProviderContainer(overrides: [
      ..._ovrs(null),
      replicaPresetProvider.overrideWith((ref) => _profile()),
    ]);
    await _mount(tester, const ShellReplica(), container: c);

    expect(find.text('歌词'), findsOneWidget, reason: '复刻=词曲全新，用户必须能选择自己写');
    final hint = find.textContaining('不填就由 AI');
    expect(hint, findsOneWidget,
        reason: '界面承诺必须有实现兜着（契约 v5.11 / v5.6.14）：这里钉的就是那句提示本身');
    expect(
        find.ancestor(of: hint, matching: find.byType(TextField)), findsOneWidget,
        reason: '提示必须挂在真的歌词输入框上，不能是一段游离的说明文字');
    expect(find.textContaining('[Verse]'), findsOneWidget,
        reason: '自己写的时候得知道结构标记怎么写，否则填进去是一坨被硬唱的字');
  });

  testWidgets('歌词留空提交：壳不许自己造一句词冒充用户写的', (tester) async {
    final api = _FakeApi()..feedbackHang = true;
    final c = ProviderContainer(overrides: [
      ..._ovrs(api),
      replicaPresetProvider.overrideWith((ref) => _profile()),
    ]);
    await _mount(tester, const ShellReplica(), container: c);

    await tester.tap(find.text('按这个风格写一首新的'));
    await _settle(tester);
    expect(api.feedbackCalls, 1, reason: '主按钮没点着 —— 先确认它真的在屏上且没被盖住');
    expect((api.lastFeedbackLyrics ?? '').trim(), isEmpty,
        reason: '留空就是留空：壳不许自己造一句词（留空 = 交给服务端 AI 写，见 v41 判词）');
  });

  testWidgets('歌词自己写：原样送到服务端，不许被 AI 词顶掉', (tester) async {
    final api = _FakeApi()..feedbackHang = true;
    final c = ProviderContainer(overrides: [
      ..._ovrs(api),
      replicaPresetProvider.overrideWith((ref) => _profile()),
    ]);
    await _mount(tester, const ShellReplica(), container: c);

    final lyricsField = find.ancestor(
        of: find.textContaining('不填就由 AI'), matching: find.byType(TextField));
    await tester.enterText(lyricsField, '[Verse]\n测试第一行');
    await tester.tap(find.text('按这个风格写一首新的'));
    await _settle(tester);
    expect(api.feedbackCalls, 1, reason: '主按钮没点着 —— 先确认它真的在屏上且没被盖住');
    expect(api.lastFeedbackLyrics, contains('[Verse]'),
        reason: '用户写的词必须原样送到服务端（v5.11.5：用户词 > AI 词）');
  });

  // ————————————————— 失败终态：不许再拿转圈冒充"还在干活" —————————————————

  testWidgets('建卡失败：留在谱卡并说出原因，不许把画像和刚写的反馈一起变没', (tester) async {
    final api = _FakeApi()..feedbackError = '服务端说：谱子过期了';
    final c = ProviderContainer(overrides: [
      ..._ovrs(api),
      replicaPresetProvider.overrideWith((ref) => _profile()),
    ]);
    await _mount(tester, const ShellReplica(), container: c);

    await tester.enterText(find.byType(TextField).last, '副歌别太吵');
    await tester.tap(find.text('按这个风格写一首新的'));
    await _settle(tester);

    expect(find.textContaining('风格画像'), findsOneWidget,
        reason: '建卡失败不许把用户踢回来源页 —— 画像与刚写的东西都是他的劳动');
    // 错误条排在长内容之后：滚到它必须看得见（看不见就等于没告诉用户为什么没成）
    await tester.scrollUntilVisible(find.textContaining('谱子过期了'), 200,
        scrollable: find.byType(Scrollable).first);
    expect(find.textContaining('谱子过期了'), findsOneWidget,
        reason: '错误必须落在当前这一屏上，看得见才叫终态');
    expect(find.text('按这个风格写一首新的'), findsOneWidget,
        reason: '给得出重试，用户不必从头再来');
  });

  testWidgets('分析失败：不再对着一个永不结束的转圈，给原因 + 重新分析一次', (tester) async {
    final api = _FakeApi();
    await _mount(tester, const ShellReplica(), api: api);

    await tester.tap(find.textContaining('从曲库选'));
    await _settle(tester); // 忙态下主按钮在转圈 —— 不能用 pumpAndSettle
    await tester.tap(find.text('参考曲 A'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60)); // 派单 → 进 analyzing（此后有轮询定时器，别再 pumpAndSettle）
    expect(api.analyzeCalls, 1);

    await tester.pump(const Duration(milliseconds: 1300)); // 第一次轮询
    await tester.pump();

    expect(find.textContaining('ASR 没听到可用的内容'), findsOneWidget,
        reason: 'job 的 note 必须摊在屏上（以前 _AnalyzingView 压根不接 error）');
    expect(find.text('重新分析一次'), findsOneWidget, reason: '失败要原地给重试，别逼用户重选来源');
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: '已经终态了这一屏就不许再转 —— 真机上这条表现是"卡死"');
    expect(find.textContaining('「我的 → 复刻偏好」'), findsOneWidget,
        reason: '诚实：服务端那一单可能仍跑完，画像会出现在偏好页');
  });

  // ————————————————— 复用谱：从偏好页跳回来必须真生效 —————————————————

  testWidgets('已挂载时点「用这个风格再写一首」：谱真换、预置位真被消费', (tester) async {
    final c = ProviderContainer(overrides: _ovrs(null));
    await _mount(tester, const ShellReplica(), container: c);
    expect(find.textContaining('从曲库选'), findsOneWidget);

    c.read(replicaPresetProvider.notifier).state = _profile(id: 'rp_2', title: '另一份画像');
    await tester.pumpAndSettle();

    expect(find.textContaining('来自对「另一份画像」的公开资料分析'), findsOneWidget,
        reason: 'IndexedStack 常驻创建页，本 Widget 早已 mounted —— 只在 initState 读一次等于没接上');
    expect(c.read(replicaPresetProvider), isNull,
        reason: '预置位必须消费掉，否则下次进这一档会莫名跳进这张旧画像');
  });

  // ————————————————— 出歌：不许顶掉整个 App 壳，档位不许报成「标准」 —————————————————

  testWidgets('收敛面板必须自己接住出歌（push）并自报「复刻」档', (tester) async {
    final api = _FakeApi();
    final c = ProviderContainer(overrides: [
      ..._ovrs(api),
      replicaPresetProvider.overrideWith((ref) => _profile()),
    ]);
    await _mount(tester, const ShellReplica(), container: c);

    await tester.tap(find.text('按这个风格写一首新的'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    // 面板自带 2.5s 轮询定时器 —— 从这里开始只能用有界 pump，pumpAndSettle 会自己转死

    final panel = tester.widget<IntentFlowPanel>(find.byType(IntentFlowPanel));
    expect(panel.onGenerated, isNotNull,
        reason: '面板默认的 pushReplacement 假定自己独占一条 route；嵌在 tab 里时会把 RootShell '
            '整个顶掉（真机：进度页没有底栏，返回即脱离 App）');
    expect(panel.tierLabel, '复刻',
        reason: '进度页要素卡上的档位名不许借用 easy 推导成「标准」');

    // 面板卸载之后不许留下后台轮询：以前 dispose 里碰 ref 抛错，把 _poll/_wsSub 的取消
    // 一起带走了 —— 切走 tab 看着没事，其实每张看过的意图卡都在 2.5s 一轮地打服务器
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    final before = api.intentCalls;
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 900)); // 跨过 2.5s 轮询周期
    }
    expect(api.intentCalls, before,
        reason: '面板已卸载：2.5s 轮询与 WS 订阅必须跟着停掉，不许泄漏');
  });

  // ————————————————— 键盘：主操作不许被输入面板盖没 —————————————————

  testWidgets('键盘弹起时主按钮仍在可视区内（CreationDock 钉底）', (tester) async {
    tester.view.physicalSize = const Size(1080, 1200);
    tester.view.devicePixelRatio = 2.0; // 逻辑 540×600
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await _mount(tester, const ShellReplica(keyboardOpen: true));
    // 模拟键盘占掉底部 400 逻辑像素：Scaffold 的 resizeToAvoidBottomInset 会把 body 抬高
    await tester.pumpWidget(MaterialApp(
      home: MediaQuery(
        data: const MediaQueryData(viewInsets: EdgeInsets.only(bottom: 400)),
        child: Scaffold(
          body: ProviderScope(
            overrides: _ovrs(null),
            child: const ShellReplica(keyboardOpen: true),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();

    final cta = find.text('联网搜索，分析风格');
    expect(cta, findsOneWidget);
    final rect = tester.getRect(cta);
    expect(rect.bottom, lessThanOrEqualTo(600 - 400 + 2),
        reason: '真机原话「输入弹框盖住了按钮，不好操作点击」：主操作必须跟着键盘抬起来');
  });
}
