import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/mv/steps/step_look.dart';
import 'dart:io';

import 'package:musicbox/core/models.dart';
import 'package:musicbox/features/mv/mv_api_client.dart';
import 'package:musicbox/features/mv/mv_state.dart';

// V46 · 后台任务态必须走到终态（2026-11-28）
//
// 真机缺陷：cast_image 任务失败后，步③永久显示「定妆照任务已提交，等待剧组出图」。
// 链条是：jobNote 只在派发那一刻写一次 → castImages 永远为空 → 兜底文案永远命中 →
// lookBusy = castImages.isEmpty 永远为 true → 用户既看不到失败，也没有重试入口。
// 修法是端上拿 GET /v1/jobs/:id 把任务盯到终态（服务端 error.{code,message} 原文照抄）。
//
// 判词纪律（§6.3）：跑真的 Notifier 与 provider 覆盖，不测字符串常量；
// 「查不到 ≠ 失败」与「原因不许被吞」各钉一条，都是可破坏验证的硬性质。

class _FakeMvApi extends Fake implements MvApiClient {
  Map<String, dynamic> projectMap = const {'id': 'p1', 'status': 'casting'};
  Map<String, dynamic> createJobBody = const {'job_id': 'j_cast'};
  Object? jobError;
  Job? jobValue;
  int jobCalls = 0;
  int createJobCalls = 0;
  List<String?> jobIdsSeen = [];

  @override
  dynamic noSuchMethod(Invocation inv) {
    switch (inv.memberName) {
      case #createProject:
        return Future<Map>.value(projectMap);
      case #createJob:
        createJobCalls++;
        return Future<Map>.value(createJobBody);
      case #job:
        jobCalls++;
        jobIdsSeen.add(inv.positionalArguments.isNotEmpty
            ? inv.positionalArguments[0] as String?
            : null);
        if (jobError != null) return Future<Job>.error(jobError!);
        return Future<Job>.value(jobValue);
      case #project:
        return Future<Map>.value(projectMap);
      default:
        return super.noSuchMethod(inv);
    }
  }
}

Job _job(String status, {Map? error}) => Job(
      id: 'j_cast',
      type: 'cast_image',
      status: status,
      progress: 0,
      error: error,
    );

void main() {
  group('V46 · 任务态真源', () {
    test('V46-① 真值表：没有 job 句柄不许算失败；未终态才算在跑', () {
      const noId = MvWizardState(step: 2, castJobState: 'failed');
      expect(noId.castJobFailed, isFalse, reason: '没派发过任务，凭什么说失败');
      expect(const MvWizardState(step: 2, castJobId: 'j1', castJobState: 'failed')
          .castJobFailed, isTrue);
      expect(const MvWizardState(step: 2, castJobId: 'j1', castJobState: 'canceled')
          .castJobFailed, isTrue);
      expect(const MvWizardState(step: 2, castJobId: 'j1', castJobState: 'queued')
          .castJobInFlight, isTrue);
      expect(const MvWizardState(step: 2, castJobId: 'j1', castJobState: 'running')
          .castJobInFlight, isTrue);
      expect(const MvWizardState(step: 2, castJobId: 'j1', castJobState: 'done')
          .castJobInFlight, isFalse);
      expect(const MvWizardState(step: 2, castJobId: 'j1', castJobState: 'failed')
          .castJobInFlight, isFalse,
          reason: '失败态还算在跑＝页面永远转圈');
    });

    test('V46-② 失败终态：文案说失败，且把服务端原因原文端出来（不许吞）', () async {
      final api = _FakeMvApi()
        ..jobValue = _job('failed',
            error: const {'code': 'COMFY_FAILED', 'message': '引擎显存不足，权重装不进显存'});
      final st = (await _dispatchAndSync(api, 'failed')).state;
      expect(st.castJobState, 'failed');
      expect(st.castJobFailed, isTrue);
      expect(st.jobNote, isNotNull);
      expect(st.jobNote!, contains('定妆照生成失败'),
          reason: '还在说「已提交，等待出图」＝把失败说成排队，实际就是这次的用户可见缺陷');
      expect(st.jobNote!, contains('COMFY_FAILED'), reason: '错误码是排查线索，不许丢');
      expect(st.castJobError, contains('COMFY_FAILED'),
          reason: '页面读的是 castJobError；只写 jobNote 会退化成「引擎未回报原因」');
      expect(st.castJobError, contains('引擎显存不足'));
      expect(st.jobNote!, contains('引擎显存不足'), reason: '服务端 message 必须原样可见');
    });

    test('V46-③ 成功终态：过期文案必须清掉，交回数据驱动的文案', () async {
      final api = _FakeMvApi()..jobValue = _job('done');
      final st = (await _dispatchAndSync(api, 'done')).state;
      expect(st.castJobState, 'done');
      expect(st.jobNote, isNull,
          reason: 'done 之后还挂着「已提交，等待出图」，页面就永远读不到真实进度');
    });

    test('V46-④ 查不到 ≠ 失败：job 查询抛错时不许把任务判死', () async {
      final api = _FakeMvApi()..jobError = 'network down';
      final st = (await _dispatchAndSync(api, 'queued')).state;
      expect(st.castJobState, 'queued', reason: '查询失败却把状态改成 failed＝另一种撒谎');
      expect(st.castJobFailed, isFalse);
      expect(st.jobNote, contains('已提交'),
          reason: '维持原状，等下一轮轮询，不许凭空宣判');
    });

    test('V46-⑤ 在跑时重拍必须被挡（白烧算力与额度），失败后必须放行', () async {
      final api = _FakeMvApi()..jobValue = _job('running');
      final container = ProviderContainer(overrides: [
        mvApiClientProvider.overrideWithValue(api),
      ]);
      addTearDown(container.dispose);
      final n = container.read(mvWizardProvider('w1').notifier);
      n.setWork(Work.fromMap(const {'id': 'w1', 'title': '测试曲', 'status': 'done'}));
      n.setBrief('夜色里的对唱');
      n.setGender('f');
      n.setChannel('ai');
      expect(await n.submitCast(), isTrue);
      expect(n.state.castJobId, 'j_cast', reason: 'job 句柄丢了＝②③④全成摆设');

      expect(await n.retryCastImage(), contains('仍在进行中'),
          reason: 'running 时再派一次＝同一张定妆照白烧两份算力');
      expect(api.createJobCalls, 1, reason: '被挡住了就不该产生第二次派发');

      api.jobValue = _job('failed', error: const {'code': 'COMFY_TIMEOUT'});
      await n.syncJobs();
      expect(n.state.castJobFailed, isTrue);
      api.createJobBody = const {'job_id': 'j_cast_2'};
      expect(await n.retryCastImage(), isNull, reason: '失败后必须给得出路');
      expect(api.createJobCalls, 2, reason: '失败后重拍必须真的重新派发');
      expect(n.state.castJobId, 'j_cast_2');
      expect(n.state.castJobState, 'queued');
      expect(n.state.castJobError, anyOf(isNull, isNot(contains('COMFY_TIMEOUT'))),
          reason: '重拍后旧的失败原因不许继续挂着');
    });

    test('V46-⑥ 页面接线锁：轮询要刷任务态、失败要有终态文案与重拍入口、忙态不许拿"没图"当依据', () {
      final page = _read('lib/features/mv/steps/step_look.dart');
      final state = _read('lib/features/mv/mv_state.dart');
      expect(page, contains('syncJobs()'),
          reason: '3 秒轮询里必须刷任务态，否则失败永远显示不出来');
      expect(page, contains('定妆照生成失败'));
      expect(page, contains('定妆视频生成失败'));
      expect(page, contains('重拍定妆照'));
      expect(page, contains('重拍定妆视频'));
      expect(page, contains('!wizard.castJobFailed'),
          reason: 'lookBusy 必须排除失败终态，否则失败后页面永远转圈');
      expect(page, contains('!wizard.videoJobFailed'));
      expect(state, contains('_api.job(id)'),
          reason: '任务态真源＝GET /v1/jobs/:id，不许退回"没等到图就算失败"');
    });

    test('V46-⑦ 终态之后不再重复打接口（别把服务端当轮询靶子）', () async {
      final api = _FakeMvApi()..jobValue = _job('failed', error: const {'code': 'X'});
      final n = await _dispatchAndSync(api, 'failed');
      final callsAfterFirst = api.jobCalls;
      await n.syncJobs();
      expect(api.jobCalls, callsAfterFirst,
          reason: '已终态的任务不该再被反复查询：一次定性，之后靠重拍重新起句柄');
    });

    testWidgets('V46-⑧ 失败终态必须真渲染出失败文案与可点的重拍入口（不是只写在源码里）',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 2400);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final api = _FakeMvApi()
        ..jobValue = _job('failed',
            error: const {'code': 'COMFY_FAILED', 'message': '引擎显存不足，权重装不进显存'});
      final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
      final container = ProviderContainer(overrides: [
        mvApiClientProvider.overrideWithValue(api),
        wsClientProvider.overrideWithValue(ws),
      ]);
      addTearDown(ws.dispose);
      addTearDown(container.dispose);
      final n = container.read(mvWizardProvider('w1').notifier);
      n.setWork(Work.fromMap(const {'id': 'w1', 'title': '测试曲', 'status': 'done'}));
      n.setBrief('夜色里的对唱');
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
      expect(find.textContaining('定妆照生成失败'), findsOneWidget,
          reason: '失败必须出现在这一屏，不是只在状态里');
      expect(find.textContaining('COMFY_FAILED'), findsWidgets,
          reason: '错误码要看得见，用户报障时能直接念给我们听');
      expect(find.textContaining('等待剧组出图'), findsNothing,
          reason: '已经失败了还挂"等待出图"＝把失败说成排队，就是这次的缺陷本体');
      final label = find.text('重拍定妆照');
      expect(label, findsOneWidget, reason: '失败必须给得出路');
      final btn = find.ancestor(
          of: label, matching: find.byWidgetPredicate((w) => w is ButtonStyleButton));
      expect(btn, findsOneWidget);
      expect(tester.widget<ButtonStyleButton>(btn).onPressed, isNotNull,
          reason: '按钮渲染出来却置灰＝给了个按不动的入口，比不给更坏');
    });
  });
}

/// 走真实派发路径（submitCast）拿到带 job 句柄的状态，并同步一次任务态。
Future<MvWizardNotifier> _dispatchAndSync(_FakeMvApi api, String status) async {
  api.jobValue = _job(status,
      error: status == 'failed'
          ? const {'code': 'COMFY_FAILED', 'message': '引擎显存不足，权重装不进显存'}
          : null);
  final container = ProviderContainer(overrides: [
    mvApiClientProvider.overrideWithValue(api),
  ]);
  addTearDown(container.dispose);
  final n = container.read(mvWizardProvider('w1').notifier);
  n.setWork(Work.fromMap(const {'id': 'w1', 'title': '测试曲', 'status': 'done'}));
  n.setBrief('夜色里的对唱');
  n.setGender('f');
  n.setChannel('ai');
  final ok = await n.submitCast();
  if (!ok) throw StateError('V46 前置失败：submitCast 未通过（步②门槛没过）');
  await n.syncJobs();
  return n;
}

String _read(String rel) {
  final f = File(rel);
  if (!f.existsSync()) throw StateError('V46 读不到 $rel（请在 src/app 下跑）');
  return f.readAsStringSync();
}
