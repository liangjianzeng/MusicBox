// 步①选曲卡片的命中判据。
// 起因：真机（小米13 98fc9410）上点 MV 剧场与向导步①里的歌曲卡片都没反应，
// 而同页的 FilledButton 正常 —— 「看着能点、点了没反应」是 D1 演示第一步就断的缺陷。
// 这条判词把「点卡片必须选中」钉成可重放的机器判据：绿了才算能演示。
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:musicbox/core/api_client.dart';
import 'package:musicbox/core/models.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/core/ws_client.dart';
import 'package:musicbox/features/mv/mv_state.dart';
import 'package:musicbox/features/mv/steps/step_work.dart';

/// 只满足 StepWork 用到的一条接口：works(mine:true) 返回一首有音轨的歌。
class _FakeApi extends Fake implements ApiClient {
  @override
  dynamic noSuchMethod(Invocation invocation) {
    switch (invocation.memberName) {
      case #works:
        return Future.value((<Work>[
          Work.fromMap(const {
            'id': 'w_song_1',
            'title': '夜色候选',
            'status': 'draft',
            'audio_url': 'http://127.0.0.1/f/a.mp3',
            'duration_sec': 45,
            'mood': '中性',
            'genres': ['female vocal', 'synth'],
          })
        ], null));
      default:
        return super.noSuchMethod(invocation);
    }
  }
}

Widget _host(ProviderContainer container) => UncontrolledProviderScope(
      container: container,
      child: const MaterialApp(home: Scaffold(body: StepWork(workId: null))),
    );

void main() {
  const phone = Size(1080, 2400);

  ProviderContainer makeContainer() {
    final ws = WsClient(wsUrl: 'ws://127.0.0.1:1/ws', tokenProvider: () => null);
    final container = ProviderContainer(overrides: [
      apiClientProvider.overrideWithValue(_FakeApi()),
      wsClientProvider.overrideWithValue(ws),
    ]);
    addTearDown(ws.dispose);
    addTearDown(container.dispose);
    return container;
  }

  testWidgets('V47-① 步①能列出有音轨的歌（否则判据本身是空的）', (tester) async {
    tester.view.physicalSize = phone;
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = makeContainer();
    await tester.pumpWidget(_host(container));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('夜色候选'), findsOneWidget,
        reason: '列表都没渲染出来，后面的点击判据就无从谈起');
  });

  testWidgets('V47-② 点卡片正文必须选中这首歌（真机发现的死控件）', (tester) async {
    tester.view.physicalSize = phone;
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = makeContainer();
    await tester.pumpWidget(_host(container));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(container.read(mvWizardProvider(null)).workId, isNot('w_song_1'),
        reason: '起点必须是未选中，否则这条判据恒真');
    // 点标题文字：命中区应覆盖整张卡片，而不是只有那个单选圈
    await tester.tap(find.text('夜色候选'));
    await tester.pump();
    expect(container.read(mvWizardProvider(null)).workId, 'w_song_1',
        reason: '点卡片选不中＝选曲这一步走不下去，D1 演示第一步就断');
  });

  testWidgets('V47-③ 点卡片右侧单选圈也要能选中', (tester) async {
    tester.view.physicalSize = phone;
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = makeContainer();
    await tester.pumpWidget(_host(container));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    // 那个「单选圈」其实是 Icon(circle_outlined)（选中后变 check_circle_rounded）
    final radio = find.byIcon(Icons.circle_outlined);
    expect(radio, findsWidgets, reason: '卡片上得有那个单选圈');
    await tester.tap(radio.first);
    await tester.pump();
    expect(container.read(mvWizardProvider(null)).workId, 'w_song_1',
        reason: '单选圈是卡片上最显眼的可点暗示，点了不生效最伤');
  });

  testWidgets('V47-④ 点歌卡空白边距也要能选中（卡面任何位置都得能点）', (tester) async {
    tester.view.physicalSize = phone;
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final container = makeContainer();
    await tester.pumpWidget(_host(container));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final ink = find.ancestor(
        of: find.text('夜色候选'),
        matching: find.byWidgetPredicate((w) => w is InkWell));
    expect(ink, findsOneWidget);
    final r = tester.getRect(ink.first);
    await tester.tapAt(Offset(r.left + 6, r.top + 6)); // 纯 padding，不在任何字上
    await tester.pump();
    expect(container.read(mvWizardProvider(null)).workId, 'w_song_1',
        reason: '卡面边距是死区＝用户随手一点就"没反应"');
  });
}
