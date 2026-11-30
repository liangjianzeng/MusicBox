/// 构建号那一行（「我的」页底部，2026-11-30）。
///
/// 起因（老板原话）：「小米13 上怎么有一堆 musicbox，搞不清楚哪个是哪个，别搞那么乱好不好。」
/// 根子：这条线每验一轮换一个新包名后缀（.ag5→.ag7→.ag8），防住了「偷别人构建」，
/// 却造出六颗长得一样的图标 —— 包名成了唯一区分手段，而它在桌面上不可读。
/// 拍板：**一条线一个包名（永久固定 com.musicbox.musicbox.agent），版本靠屏幕上看得见，不靠包名**。
/// 于是屏幕上必须能答「这台跑的是哪个构建」，且这个答案必须是安装清单里的**真值**
/// （运行期向 PackageManager 取，不是编译期写死的字符串 —— 写死的假数跟 aapt dump badging 对不上）。
///
/// 钉住的三条判词：
///  ① 「我的」页能读到构建号文本（git 短哈希-时间戳 格式 + 包名，原样）
///  ② 长按那一行会把那串文本送进剪贴板（Clipboard 断言，mock platform channel）
///  ③ 构建号缺失/未知时**不许崩溃**，要显示 `unknown-…`
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/config.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/me/build_number.dart';
import 'package:musicbox/features/me/me_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 真机形态的安装清单回包（gradle 注入 versionName，MainActivity 的 musicbox/build_info 原样回吐）。
const String _realVersionName = 'a1b2c3d-202611301115';
const String _realPackage = 'com.musicbox.musicbox.agent';

/// 不联网、不 bootstrap 的会话：本判词只关心底部那一格，不许被登录流程牵着走。
class _QuietSession extends SessionNotifier {
  _QuietSession(super.ref);
}

/// 不刷远程配置的副本：构造期不发请求，测试里也不留 pending future。
class _QuietRemoteConfig extends RemoteConfigNotifier {
  _QuietRemoteConfig(super.ref);
  @override
  Future<void> refresh() async {}
}

void _mockBuildInfo(WidgetTester tester, Future<Object?> Function(MethodCall call) handler) {
  tester.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(kBuildInfoChannel, handler);
}

/// 抓 SystemChannels.platform 上的 Clipboard.setData。
List<MethodCall> _captureClipboard(WidgetTester tester) {
  final calls = <MethodCall>[];
  tester.binding.defaultBinaryMessenger
      .setMockMethodCallHandler(SystemChannels.platform, (call) async {
    calls.add(call);
    return null;
  });
  return calls;
}

Future<void> _pumpTile(WidgetTester tester,
    {required Future<Object?> Function(MethodCall call) buildInfo}) async {
  _mockBuildInfo(tester, buildInfo);
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(body: ListView(children: const [BuildNumberTile()])),
  ));
  await tester.pumpAndSettle();
}

Future<void> _pumpMePage(WidgetTester tester,
    {required Future<Object?> Function(MethodCall call) buildInfo}) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = Prefs(await SharedPreferences.getInstance());
  _mockBuildInfo(tester, buildInfo);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      prefsProvider.overrideWithValue(prefs),
      sessionProvider.overrideWith((ref) => _QuietSession(ref)),
      remoteConfigProvider.overrideWith((ref) => _QuietRemoteConfig(ref)),
    ],
    child: const MaterialApp(home: Scaffold(body: MePage())),
  ));
  await tester.pumpAndSettle();
  // ListView 是懒构建的：底部那一格不在首屏视口里就压根没被 build 出来，
  // 直接 find 会得到 0 个 —— 必须先滚到底（真机上老板也是滚到底才看见它）。
  await tester.dragUntilVisible(
    find.byKey(BuildNumberTile.labelKey),
    find.byType(ListView),
    const Offset(0, -240),
    maxIteration: 30,
  );
  await tester.pumpAndSettle();
}

String _labelText(WidgetTester tester) {
  final found = find.byKey(BuildNumberTile.labelKey);
  expect(found, findsOneWidget, reason: '底部构建号那一格必须在屏上（老板要的就是它能答"哪个构建"）');
  return tester.widget<Text>(found).data!;
}

void main() {
  group('构建号那一行（我的页底部，一条线一个包名之后靠它认构建）', () {
    // ── 判词① ──────────────────────────────────────────────────────────
    testWidgets('判词①「我的」页能读到构建号：git 短哈希-时间戳 + 包名，原样', (tester) async {
      await _pumpMePage(tester, buildInfo: (_) async {
        return <String, Object>{
          'versionName': _realVersionName,
          'packageName': _realPackage,
          'versionCode': 1,
        };
      });

      final label = _labelText(tester);
      expect(label, '$_realVersionName $_realPackage',
          reason: '屏幕上就是 versionName + 包名 原样，不许加前后缀/翻译/截断改写');
      expect(find.text('构建号'), findsOneWidget);
      // 格式本身钉死：7~40 位 hex 短哈希 + '-' + 12 位时间戳（与 gradle 侧 mbVersionName 同形）。
      final parts = label.split(' ');
      expect(parts, hasLength(2), reason: '取证脚本按空格 split，多余空格会打坏对账');
      expect(RegExp(r'^[0-9a-f]{7,40}-\d{12}$').hasMatch(parts.first), isTrue,
          reason: 'versionName 必须是 <git 短哈希>-<yyyyMMddHHmm>，取证要跟 aapt dump badging 逐字对上');
      expect(parts.last, _realPackage, reason: '包名必须原样可见 —— 六颗图标事故就是因为看不见它');
    });

    // ── 判词② ──────────────────────────────────────────────────────────
    testWidgets('判词② 长按那一行 → 同一串文本进剪贴板（逐字等于屏幕所见）', (tester) async {
      final clipboard = _captureClipboard(tester);
      await _pumpTile(tester, buildInfo: (_) async {
        return <String, Object>{
          'versionName': _realVersionName,
          'packageName': _realPackage,
          'versionCode': 1,
        };
      });

      final shown = _labelText(tester);
      await tester.longPress(find.byKey(BuildNumberTile.labelKey));
      await tester.pumpAndSettle();

      final sets = clipboard
          .where((c) => c.method == 'Clipboard.setData')
          .map((c) => (c.arguments as Map)['text'])
          .toList();
      expect(sets, hasLength(1), reason: '一次长按恰好一次写入，别顺手多写或漏写');
      expect(sets.single, shown,
          reason: '复制的内容必须与屏幕上那行一字不差（含包名），否则 adb shell cmd clipboard get 无法对账');
      expect(sets.single, '$_realVersionName $_realPackage');
    });

    // ── 判词③ ──────────────────────────────────────────────────────────
    testWidgets('判词③ 构建号取不到（无原生实现/返回 null/异常）不许崩，显示 unknown-…', (tester) async {
      // (a) 完全没有 handler：MissingPluginException
      await _pumpTile(tester, buildInfo: (_) async => throw MissingPluginException());
      expect(tester.takeException(), isNull, reason: '取不到构建身份是允许的现实，不许把页面崩掉');
      expect(_labelText(tester), startsWith('unknown-'),
          reason: '取不到也要老实回答 unknown-…，不许留白让人误以为没装包');
      expect(_labelText(tester), contains('unknown'),
          reason: '包名同样不许伪造，取不到就 unknown');

      // (b) 回了个空 map / versionName 空串（老包、release 未注入等）
      await _pumpTile(tester, buildInfo: (_) async => <String, Object>{'versionName': '', 'packageName': ''});
      expect(tester.takeException(), isNull);
      expect(_labelText(tester), startsWith('unknown-'));

      // (c) 原生侧主动报错
      await _pumpTile(tester,
          buildInfo: (_) async => throw PlatformException(code: 'build_info_unavailable'));
      expect(tester.takeException(), isNull);
      expect(_labelText(tester), startsWith('unknown-'));
    });

    // ── 回归护栏：git 缺失但时间戳在（gradle 的退路），照实显示不崩 ──
    testWidgets('护栏：拿不到 git 时 versionName 是 unknown-<时间戳>，屏幕照实显示且不崩',
        (tester) async {
      await _pumpTile(tester, buildInfo: (_) async {
        return <String, Object>{
          'versionName': 'unknown-202611301115',
          'packageName': _realPackage,
        };
      });
      expect(tester.takeException(), isNull);
      expect(_labelText(tester), 'unknown-202611301115 $_realPackage');
      expect(RegExp(r'^unknown-\d{12}$').hasMatch(_labelText(tester).split(' ').first), isTrue);
    });
  });
}
