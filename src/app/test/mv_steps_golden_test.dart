// V52 · 步④剧本 / 步⑤开机 / 步⑥成片 —— 首次有判词与人眼取证（2026-11-29，lead）
//
// 为什么要有这个文件：MV 判词分布是 步①4 / 步②11 / 步③19 / **步④⑤⑥ 0 条**。
// 复盘里"给没通车的铁轨铺站台"说的就是这里 —— 三步从来没有测试，也没有人眼看过。
//
// fixture 是真服务端返回，不是我手捏的：
//  · test/fixtures/mv_detail_ready.json ← GET /v1/mv/projects/mvp_4a5d5498ef1c6ac889a4（④⑤ 用）
//  · test/fixtures/mv_mv_ready.json    ← GET /v1/mvs/mvp_4a5d5498ef1c6ac889a4（⑥ 用）
//  两个端点不同：**⑥成片不在向导里**，在 MvDetailPage，它吃 mvDetail()；第一版我把⑥塞进向导
//  只断言了"没派单"，于是假绿 —— 判词必须打在真呈现的东西上。
//
// 写这个文件时挖出来的两条现场事实（都写成了判词，别再靠记忆）：
//  1) `resumeProject`（mv_state.dart:237-243）对 ready/shooting/composing/failed/canceled 直接抛
//     WRONG_STATE「该项目已进入制作或结束状态，请返回「我的 MV」查看进度」——所以 ④⑤ 只能拿
//     drafting/casting/scripting/previewed 态的项目进；⑥ 只能从 我的 MV → 详情页看。
//  2) 落在哪一步由 `mvWizardResumeStep`（mv_state.dart:172-183）算：castConfirmed 才有 ③ 以后；
//     有 shots 且 (previewUrl 或 estVer) 才到 ④ 之后的 ⑤。测试靠改这两个字段进不同的步，
//     不靠 initialStep（initialStep 会被恢复逻辑覆盖）。
//
// 中文字形：widget 测试默认字体没有 CJK，golden 会全是豆腐块。显式加载主机 Noto Sans CJK；
// 缺字体时如实打印警告（此时 golden 只有布局取证价值）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/mv/mv_api_client.dart';
import 'package:musicbox/features/mv/mv_state.dart';
import 'package:musicbox/features/mv/mv_wizard_page.dart';
import 'package:musicbox/features/mv/steps/step_boot.dart';
import 'package:musicbox/features/mv/mv_detail_page.dart';
import 'package:musicbox/features/mv/widgets/mv_video_player.dart';

const _cjkFont = '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc';

Map<String, dynamic> _load(String p) => Map<String, dynamic>.from(
      jsonDecode(File(p).readAsStringSync()) as Map<String, dynamic>,
    );

Map<String, dynamic> _detail() => _load('test/fixtures/mv_detail_ready.json');
Map<String, dynamic> _mv() => _load('test/fixtures/mv_mv_ready.json');
String _pid(Map<String, dynamic> d) =>
    ((d['project'] as Map)['id'] ?? 'mvp_test').toString();

class _RecordingApi extends Fake implements MvApiClient {
  _RecordingApi({this.detail = const {}, this.mv = const {}});
  Map<String, dynamic> detail;
  Map<String, dynamic> mv;
  final List<String> calls = [];

  @override
  Future<Map> project(String id) async {
    calls.add('project');
    return detail;
  }

  @override
  Future<Map> mvDetail(String id) async {
    calls.add('mvDetail');
    return mv;
  }

  @override
  dynamic noSuchMethod(Invocation inv) {
    calls.add(inv.memberName.toString());
    return Future<Map>.value(<String, dynamic>{});
  }

  List<String> get dispatches => calls
      .where((c) => c.contains('createJob') || c.contains('bootProject'))
      .toList();
}

Future<void> _pump(WidgetTester t, Widget page, _RecordingApi api) async {
  t.view.physicalSize = const Size(1080, 2400); // 小米13 真实尺寸
  t.view.devicePixelRatio = 2.75;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
  addTearDown(ws.dispose);
  // 单容器（照 mv_cast_resume_test 的台架）；嵌套 ProviderScope 会让 notifier 的 ref
  // 读不到覆盖后的 api —— 第一版就被这个坑成"零 API 调用 + 项目恢复失败"。
  final c = ProviderContainer(overrides: [
    mvApiClientProvider.overrideWithValue(api),
    wsClientProvider.overrideWithValue(ws),
  ]);
  addTearDown(c.dispose);
  await t.pumpWidget(
    MaterialApp(
      theme: ThemeData(brightness: Brightness.dark, fontFamily: 'NotoCJK'),
      home: UncontrolledProviderScope(container: c, child: page),
    ),
  );
  for (var i = 0; i < 14; i++) {
    await t.pump(const Duration(milliseconds: 300)); // 有轮询，不能用 pumpAndSettle
  }
}

/// 长页面下方未构建，滚到位才能断言
Future<void> _scrollTo(WidgetTester t, String label) async {
  for (var i = 0; i < 12 && find.textContaining(label).evaluate().isEmpty; i++) {
    await t.drag(find.byType(ListView).first, const Offset(0, -300));
  }
}

ButtonStyleButton? _buttonLabeled(WidgetTester t, String label) {
  for (final b in t.widgetList<ButtonStyleButton>(
      find.byWidgetPredicate((w) => w is ButtonStyleButton))) {
    final labels = t
        .widgetList<Text>(find.descendant(of: find.byWidget(b), matching: find.byType(Text)))
        .map((e) => e.data ?? '')
        .join('/');
    if (labels.contains(label)) return b;
  }
  return null;
}

void main() {
  setUpAll(() async {
    final f = File(_cjkFont);
    if (!f.existsSync()) {
      // ignore: avoid_print
      print('⚠ 未找到 CJK 字体 $_cjkFont —— golden 里中文不可读，仅作布局取证');
      return;
    }
    final loader = FontLoader('NotoCJK');
    final bytes = f.readAsBytesSync();
    loader.addFont(Future<ByteData>.value(ByteData.view(bytes.buffer)));
    await loader.load();
  });

  group('V52 · 步④剧本', () {
    testWidgets('V52-④a 已定妆+有分镜+无报价 → 落在步④，渲染镜卡，且进页绝不派单', (t) async {
      final d = _detail();
      (d['project'] as Map)['status'] = 'scripting';
      (d['project'] as Map)['preview_url'] = '';
      (d['project'] as Map)['est_ver'] = '';
      final api = _RecordingApi(detail: d);
      await _pump(t, MvWizardPage(workId: 'w1', projectId: _pid(d)), api);
      expect(find.textContaining('剧本 / 分镜 · 1 镜'), findsWidgets,
          reason: 'fixture 有 1 个镜头，步④却没有镜卡计数 = 空壳');
      expect(find.text('#1'), findsWidgets, reason: '镜卡序号必须呈现');
      expect(find.textContaining('补拍/重出分镜图'), findsWidgets,
          reason: '镜卡必须给出重出分镜的出口（RC1/RC2 的现场修正入口）');
      expect(api.dispatches, isEmpty, reason: '进 ④ 页不许自动派单（白烧引擎与 ⚡）');
      await expectLater(find.byType(MvWizardPage),
          matchesGoldenFile('goldens/v52_step4_script.png'));
    });

    testWidgets('V52-④b 没有分镜 → 必须给可走的引导，不许白屏', (t) async {
      final d = _detail();
      (d['project'] as Map)['status'] = 'scripting';
      (d['project'] as Map)['preview_url'] = '';
      (d['project'] as Map)['est_ver'] = '';
      d['shots'] = <dynamic>[];
      final api = _RecordingApi(detail: d);
      await _pump(t, MvWizardPage(workId: 'w1', projectId: _pid(d)), api);
      expect(find.textContaining('还没有分镜'), findsWidgets,
          reason: '空分镜态要有引导文案，否则用户对着白屏发呆');
      await expectLater(find.byType(MvWizardPage),
          matchesGoldenFile('goldens/v52_step4_empty.png'));
    });
  });

  group('V52 · 步⑤开机', () {
    testWidgets('V52-⑤a 样片没看完 → 下一步必须锁死，开机按钮不许出现（S7 硬门禁）', (t) async {
      final d = _detail(); // preview_url 有，但测试环境无网络 → 播放器如实报不可播
      (d['project'] as Map)['status'] = 'previewed';
      final api = _RecordingApi(detail: d);
      await _pump(t, MvWizardPage(workId: 'w1', projectId: _pid(d)), api);
      expect(find.textContaining('先看样片，再开机'), findsWidgets,
          reason: 'S7 硬门禁：样片先行，这行说明必须在场');
      await _scrollTo(t, '样片暂不可播');
      expect(find.textContaining('样片暂不可播'), findsWidgets,
          reason: '片源在但加载不出来要如实报"暂不可播"，不许留黑框假装在播');
      final next = _buttonLabeled(t, '下一步');
      expect(next, isNotNull);
      expect(next!.enabled, isFalse,
          reason: '样片没看成却能"下一步"= 门禁形同虚设，用户可以一路点到开机烧钱');
      expect(_buttonLabeled(t, '开机开拍'), isNull,
          reason: '没看完样片连开机按钮都不该渲染出来');
      expect(api.dispatches, isEmpty);
      await expectLater(find.byType(MvWizardPage),
          matchesGoldenFile('goldens/v52_step5_gated.png'));
    });

    testWidgets('V52-⑤b 报价齐备但样片没看成 → 仍不许提前给开机入口（StepBoot 预热验）', (t) async {
      final d = _detail();
      (d['project'] as Map)['status'] = 'previewed';
      final pid = _pid(d);
      final api = _RecordingApi(detail: d);
      final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
      addTearDown(ws.dispose);
      final c = ProviderContainer(overrides: [
        mvApiClientProvider.overrideWithValue(api),
        wsClientProvider.overrideWithValue(ws),
      ]);
      addTearDown(c.dispose);
      // 走真实的续作入口把状态填起来（不手捏 state，避免测到假象）
      final ok = await c.read(mvWizardProvider('w1').notifier).resumeProject(pid);
      expect(ok, isTrue, reason: 'previewed 项目应当能续作进步⑤');
      t.view.physicalSize = const Size(1080, 2400);
      t.view.devicePixelRatio = 2.75;
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      await t.pumpWidget(MaterialApp(
        theme: ThemeData(brightness: Brightness.dark, fontFamily: 'NotoCJK'),
        home: UncontrolledProviderScope(
            container: c, child: const StepBoot(workId: 'w1')),
      ));
      for (var i = 0; i < 14; i++) {
        await t.pump(const Duration(milliseconds: 300));
      }
      // 「开机开拍」的**可点态**不在这里覆盖：它在「下一步」之后的子阶段，而「下一步」被
      // video_player 卡住（widget 测试无插件桩，样片永远加载不出来）。这是覆盖边界，
      // 已列进真机验证清单 —— 不拿"断言不到"伪装成"验证过"。
      await _scrollTo(t, '样片暂不可播');
      expect(_buttonLabeled(t, '开机开拍'), isNull,
          reason: '报价齐备但样片没看成，也不许提前给出开机入口（S7：样片先行）');
      expect(api.dispatches, isEmpty,
          reason: '按钮在场≠自动开机；进页自动 boot 就是自动扣钱');
      await expectLater(find.byType(StepBoot),
          matchesGoldenFile('goldens/v52_step5_boot.png'));
    });

    testWidgets('V52-⑤c 已进入制作/结束的项目 → 必须挡在门外并指路，不许进得来改', (t) async {
      final d = _detail(); // 原样 status=ready
      final api = _RecordingApi(detail: d);
      await _pump(t, MvWizardPage(workId: 'w1', projectId: _pid(d)), api);
      expect(find.textContaining('已进入制作或结束状态'), findsWidgets,
          reason: '这条门禁（mv_state.dart:237）是防重复烧钱的，摘掉就会在成片项目上重派单');
      expect(api.dispatches, isEmpty);
    });
  });

  group('V52 · 步⑥成片（MvDetailPage，吃 GET /v1/mvs/:id）', () {
    testWidgets('V52-⑥a status=ready → 播放器拿到服务端给的成片地址', (t) async {
      // 两个端点给**不同**的片源地址，才能钉死播放器到底吃的是哪一个：
      // 只断言"播放器有地址"会被 project() 兜底吸收（我注入过 mvDetail 返回 {} 的变异，
      // 7 条照样全绿 —— 那种判词等于没测）。
      const fromMvs = 'http://127.0.0.1:1/from_mvs.mp4';
      const fromProjects = 'http://127.0.0.1:1/from_projects.mp4';
      final mv = _mv();
      (mv['mv'] as Map)['video_url'] = fromMvs;
      final det = _detail();
      (det['project'] as Map)['video_url'] = fromProjects;
      final api = _RecordingApi(mv: mv, detail: det);
      await _pump(t, MvDetailPage(mvId: _pid(_detail())), api);
      final players =
          t.widgetList<MvVideoPlayer>(find.byType(MvVideoPlayer)).toList();
      expect(players.map((p) => p.url), contains(fromMvs),
          reason: '播放器必须吃 GET /v1/mvs/:id 给的成片地址（不是 null、不是封面、不是别的端点兜的）');
      expect(players.map((p) => p.url), isNot(contains(fromProjects)),
          reason: '⑥ 不许拿 /v1/mv/projects/:id 的地址冒充成片');
      // 变异控制教训：只断言"播放器拿到了地址"会被 project() 兜底吸收（我注入过
      // "mvDetail 直接返回 {}"这个变异，7 条全绿 = 判词根本没盯住数据来自哪个端点）。
      // 所以这里显式钉住：⑥ 必须真的走 GET /v1/mvs/:id。
      expect(api.calls, contains('mvDetail'),
          reason: '⑥ 的数据必须来自 mvDetail()（GET /v1/mvs/:id），不是别的端点兜出来的');
      expect(api.dispatches, isEmpty,
          reason: '成片页不许自动派单（compose 双扣是真实事故 RC6）');
      await expectLater(find.byType(MvDetailPage),
          matchesGoldenFile('goldens/v52_step6_final.png'));
    });

    testWidgets('V52-⑥b 片源缺失 → 播放器必须处于"不可播"态，不许假装在播', (t) async {
      final m = _mv();
      (m['mv'] as Map)['video_url'] = '';
      final api = _RecordingApi(mv: m);
      await _pump(t, MvDetailPage(mvId: _pid(_detail())), api);
      final players =
          t.widgetList<MvVideoPlayer>(find.byType(MvVideoPlayer)).toList();
      expect(players, isNotEmpty);
      expect(players.any((p) => (p.url ?? '').isNotEmpty), isFalse,
          reason: '服务端没给片源却把播放器点着了 = 骗用户说成片好了');
      expect(players.every((p) => p.placeholderHint.isNotEmpty), isTrue,
          reason: '占位提示必须在，用户才知道是片源/服务异常而不是自己网差');
      await expectLater(find.byType(MvDetailPage),
          matchesGoldenFile('goldens/v52_step6_missing.png'));
    });
  });
}
