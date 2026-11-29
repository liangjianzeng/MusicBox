// 选角步可点区与选中态的判词（小米13 真机验证引出）。
// 真机现象：选角步的性别片与两张通道卡收不到点击（临时探针 0 条日志），而同页按钮能点。
// 该真机现象尚未根因，先在 headless 里把"应当成立的行为"钉住：
//   · 卡片各处（含 padding / 文字 / 单选圈）都必须能点中并改变状态；
//   · 选中必须留得住，不许被后台轮询或 copyWith 吃掉。
// 本文件顺带暴露并已修掉一个真实异常：_UploadBody 里 OutlinedButton 在半屏宽的卡内
// 溢出 0.7px，debug 下抛 RenderFlex overflow —— 它会让这个状态一渲染就炸，等于永远测不到。
// 注意：不要把这里曾经的"deferToChild 死区"当成结论 —— 那个说法后来没能证明，包裹已撤。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/mv/mv_api_client.dart';
import 'package:musicbox/features/mv/mv_state.dart';
import 'package:musicbox/features/mv/steps/step_cast.dart';

class _FakeApi extends Fake implements ApiClient {}

class _FakeMvApi extends Fake implements MvApiClient {}

Widget _host(ProviderContainer container) => UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: StepCast(workId: 'w1'))),
    );

void main() {
  ProviderContainer makeContainer() {
    final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
    final container = ProviderContainer(overrides: [
      apiClientProvider.overrideWithValue(_FakeApi()),
      mvApiClientProvider.overrideWithValue(_FakeMvApi()),
      wsClientProvider.overrideWithValue(ws),
    ]);
    addTearDown(ws.dispose);
    addTearDown(container.dispose);
    return container;
  }

  Future<void> pumpCast(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = makeContainer();
    await tester.pumpWidget(_host(container));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
  }

  Rect cardRect(WidgetTester tester, String title) {
    final ink = find.ancestor(
        of: find.text(title),
        matching: find.byWidgetPredicate((w) => w is InkWell));
    expect(ink, findsWidgets, reason: '$title 那张卡必须是个可点容器');
    return tester.getRect(ink.first);
  }

  testWidgets('V48-① 点 AI 通道卡右下角空白必须选中 ai 通道', (tester) async {
    await pumpCast(tester);
    final container = tester
        .widget<UncontrolledProviderScope>(find.byType(UncontrolledProviderScope))
        .container;
    expect(container.read(mvWizardProvider('w1')).channel, isNot('ai'),
        reason: '起点必须未选中');
    final r = cardRect(tester, 'AI 生成歌手');
    // 右下角：离字至少 20px 的 padding 区
    await tester.tapAt(Offset(r.right - 8, r.bottom - 8));
    await tester.pump();
    expect(container.read(mvWizardProvider('w1')).channel, 'ai',
        reason: '点卡片空白选不中＝真机上这张卡有一半面积是死的（小米13 实测）');
  });

  testWidgets('V48-② 点上传通道卡左上空白必须选中 upload 通道', (tester) async {
    await pumpCast(tester);
    final container = tester
        .widget<UncontrolledProviderScope>(find.byType(UncontrolledProviderScope))
        .container;
    final r = cardRect(tester, '拍照 / 上传照片');
    await tester.tapAt(Offset(r.left + 8, r.top + 8));
    await tester.pump();
    expect(container.read(mvWizardProvider('w1')).channel, 'upload',
        reason: '同上：卡面任何位置都该能点');
  });

  testWidgets('V48-③ 点卡片上的字也要能选中（别把唯一能点的路改坏）', (tester) async {
    await pumpCast(tester);
    final container = tester
        .widget<UncontrolledProviderScope>(find.byType(UncontrolledProviderScope))
        .container;
    await tester.tap(find.text('AI 生成歌手'), warnIfMissed: true);
    await tester.pump();
    expect(container.read(mvWizardProvider('w1')).channel, 'ai');
  });

  testWidgets('V48-⑤ 选中必须留得住（防止轮询/copyWith 把选择吃掉）', (tester) async {
    await pumpCast(tester);
    final container = tester
        .widget<UncontrolledProviderScope>(find.byType(UncontrolledProviderScope))
        .container;
    await tester.tap(find.text('AI 生成歌手'));
    await tester.pump();
    expect(container.read(mvWizardProvider('w1')).channel, 'ai',
        reason: '点字面必须选中');
    // 真机上"点了亮一下又变回去"：把时间往前推，轮询/copyWith 不许把选择吃掉
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(seconds: 3));
    expect(container.read(mvWizardProvider('w1')).channel, 'ai',
        reason: '选中被后台轮询/reset 吃掉＝用户看到的现象是"点了没反应"');
    expect(find.text('AI 生成歌手'), findsOneWidget);
  });

  testWidgets('V48-④ 性别片点左侧 padding 也要能选中', (tester) async {
    await pumpCast(tester);
    final container = tester
        .widget<UncontrolledProviderScope>(find.byType(UncontrolledProviderScope))
        .container;
    final chip = find.ancestor(
        of: find.text('男'), matching: find.byWidgetPredicate((w) => w is ChoiceChip));
    expect(chip, findsOneWidget, reason: '性别是 ChoiceChip');
    final r = tester.getRect(chip.first);
    await tester.tapAt(Offset(r.left + 2, r.center.dy));
    await tester.pump();
    expect(container.read(mvWizardProvider('w1')).gender, 'm',
        reason: '芯片边缘点不动＝又是半个热区');
  });
}
