// V50 · 定妆照成功后必须还能「再拍一组」（2026-11-29 真机验证暴露）
//
// 真机现场：小米13 上选子女主演走到步③，三张定妆照出来了，但屏幕上**没有任何重拍入口**——
// 唯一的按钮被 `if (!confirmed && (castJobFailed || videoJobFailed))` 关在失败态里。
// 于是用户对着一组不满意的脸只能干看着。服务端其实早就支持重派（POST /v1/mv/projects/:id/jobs
// {"type":"cast_image"} 实测返回 202 且 idempotent:false，新建任务、正常扣费），
// App 侧 retryCastImage() 也只挡「已拍板固化」和「任务在飞」两种情形。
// 所以缺的只有入口。判词纪律（§6.3）：跑真 Notifier + 真 provider 覆盖，
// 断言打在"渲染出来的按钮 + 真调用了几次 createJob"上，不测字符串常量。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:musicbox/core/models.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/mv/mv_api_client.dart';
import 'package:musicbox/features/mv/mv_state.dart';
import 'package:musicbox/features/mv/steps/step_look.dart';

const _cands = [
  {'url': 'http://127.0.0.1/c1.png', 'score': 0.72},
  {'url': 'http://127.0.0.1/c2.png', 'score': 0.61},
  {'url': 'http://127.0.0.1/c3.png', 'score': 0.55},
];

class _FakeMvApi extends Fake implements MvApiClient {
  bool confirmed = false;
  Map<String, dynamic> createJobBody = const {'job_id': 'j_reroll'};
  Job? jobValue;
  int createJobCalls = 0;

  Map<String, dynamic> get projectMap => {
        'id': 'p1',
        'status': 'casting',
        'characters': [
          {
            'id': 'c_char',
            'project_id': 'p1',
            'gender': 'f',
            // 拍板固化在模型里是由 confirmed_at 非空推导的（MvCharacter.confirmed），
            // 不是布尔字段 —— 第一版判词这里传了 'confirmed': false，等于没测到。
            'confirmed_at': confirmed ? '2026-11-29T10:00:00Z' : null,
            'cast_images': _cands,
          }
        ],
      };

  @override
  dynamic noSuchMethod(Invocation inv) {
    switch (inv.memberName) {
      case #createProject:
        return Future<Map>.value(projectMap);
      case #project:
        return Future<Map>.value(projectMap);
      case #createJob:
        createJobCalls++;
        return Future<Map>.value(createJobBody);
      case #job:
        return Future<Job>.value(jobValue);
      default:
        return super.noSuchMethod(inv);
    }
  }
}

Job _job(String status) =>
    Job(id: 'j_cast', type: 'cast_image', status: status, progress: 0);

/// 走到步③且定妆照已出：真派发（不是塞 state），保证 job 句柄是真的。
Future<({ProviderContainer container, _FakeMvApi api, MvWizardNotifier n})>
    pumpLook(WidgetTester tester,
        {String castJobState = 'done', bool confirmed = false}) async {
  tester.view.physicalSize = const Size(1200, 2400);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final api = _FakeMvApi()
    ..confirmed = confirmed
    ..jobValue = _job(castJobState);
  final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
  final container = ProviderContainer(overrides: [
    mvApiClientProvider.overrideWithValue(api),
    wsClientProvider.overrideWithValue(ws),
  ]);
  addTearDown(ws.dispose);
  addTearDown(container.dispose);
  final n = container.read(mvWizardProvider('w1').notifier);
  n.setWork(Work.fromMap(const {'id': 'w1', 'title': '夜色候选', 'status': 'done'}));
  n.setBrief('微醺夜色');
  n.setGender('f');
  n.setChannel('ai');
  expect(await n.submitCast(), isTrue, reason: '前置：选角提交必须成功');
  await n.syncJobs();
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: const MaterialApp(home: Scaffold(body: StepLook(workId: 'w1'))),
  ));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
  return (container: container, api: api, n: n);
}

ButtonStyleButton? buttonOf(WidgetTester tester, String label) {
  final l = find.text(label);
  if (l.evaluate().isEmpty) return null;
  final btn = find.ancestor(
      of: l, matching: find.byWidgetPredicate((w) => w is ButtonStyleButton));
  return btn.evaluate().isEmpty ? null : tester.widget<ButtonStyleButton>(btn);
}

void main() {
  group('V50 · 定妆成功也要给得出重拍', () {
    testWidgets('V50-① 三张定妆照都出来了，屏幕上必须有可点的「再拍一组定妆照」', (tester) async {
      await pumpLook(tester);
      expect(find.byIcon(Icons.refresh_rounded), findsWidgets,
          reason: '成功态连刷新入口都没有＝用户只能干看着');
      final b = buttonOf(tester, '再拍一组定妆照');
      expect(b, isNotNull, reason: '对一组不满意的脸，唯一的出路必须是按钮，不是重开项目');
      expect(b!.onPressed, isNotNull, reason: '渲染出来却按不动＝比不给更坏');
    });

    testWidgets('V50-② 点它必须真再派一次任务（不是只弹个 snackbar）', (tester) async {
      final ctx = await pumpLook(tester);
      expect(ctx.api.createJobCalls, 1, reason: '前置：submitCast 派过一次');
      await tester.tap(find.text('再拍一组定妆照'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(ctx.api.createJobCalls, 2, reason: '不真调 createJob 的重拍是假重拍');
      expect(ctx.n.state.castJobState, 'queued',
          reason: '重拍后必须回到在飞态，否则页面还挂着旧结论');
    });

    testWidgets('V50-③ 任务还在飞时不许出现入口（防连点白烧算力与 ⚡）', (tester) async {
      await pumpLook(tester, castJobState: 'running');
      expect(buttonOf(tester, '再拍一组定妆照'), isNull,
          reason: '在跑还让你再派一张＝白烧引擎与算力（发起人反复强调过）');
    });

    testWidgets('V50-④ 已拍板固化后不许再出现（改脸会让已确认角色失效）', (tester) async {
      await pumpLook(tester, confirmed: true);
      expect(buttonOf(tester, '再拍一组定妆照'), isNull,
          reason: '固化之后再改脸＝已确认的角色与首帧对不上');
    });

    testWidgets('V50-⑤ 失败态的老入口不许被我挤掉（回归）', (tester) async {
      final api = _FakeMvApi()
        ..jobValue = Job(
            id: 'j_cast',
            type: 'cast_image',
            status: 'failed',
            progress: 0,
            error: const {'code': 'COMFY_FAILED', 'message': '显存不足'});
      final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
      final container = ProviderContainer(overrides: [
        mvApiClientProvider.overrideWithValue(api),
        wsClientProvider.overrideWithValue(ws),
      ]);
      addTearDown(ws.dispose);
      addTearDown(container.dispose);
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final n = container.read(mvWizardProvider('w1').notifier);
      n.setWork(Work.fromMap(const {'id': 'w1', 'title': '夜色候选', 'status': 'done'}));
      n.setGender('f');
      n.setChannel('ai');
      expect(await n.submitCast(), isTrue);
      await n.syncJobs();
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: Scaffold(body: StepLook(workId: 'w1'))),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final b = buttonOf(tester, '重拍定妆照');
      expect(b, isNotNull, reason: '失败态的出路是 V46 钉过的，不许被新分支挤掉');
      expect(b!.onPressed, isNotNull);
    });

    testWidgets('V50-⑥ 只有定妆照成功时不许冒出「重拍定妆视频」', (tester) async {
      await pumpLook(tester);
      expect(find.text('重拍定妆视频'), findsNothing,
          reason: '视频根本没失败，冒出它的重拍＝文案错位，用户会以为视频出过事');
    });
  });
}
