/// 2026-11-29 redmi11 真机现场（序列号 75wgvgby7dmf89uk）：从「我的 → 声音与人格」进这页，
/// 整页字炸成 48px monospace、标题红字、每行一道黄色双下划线 —— 那不是"手机把字调大了"
/// （`settings get system font_scale` = 1.0、secure = null，实测证据
/// `tmp/evidence/redmi11-e2e/31-voice-persona-page.png`，量到字形色 (208,0,0)、下划线色 (255,255,0)），
/// 而是 **Flutter 自己的兜底样式**：material/app.dart 的 `_errorTextStyle`
/// （color 0xD0FF0000、fontSize 48、monospace、w900、decoration underline、decorationColor 0xFFFFFF00）。
/// 它的触发条件是"文字没落在 Material 里"：这页当时根节点是 SafeArea，而它现在只能被
/// `Navigator.push(MaterialPageRoute(...))` 顶栈（伴创灰度命中后 tab 槽被顶掉），
/// MaterialPageRoute 不替你包 Material，于是整页吃兜底样式。
///
/// 这里钉的就是这条线：页内文字必须继承到 Material 的正文样式，不许吃到兜底样式。
library;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:musicbox/core/state.dart';
import 'package:musicbox/features/persona/persona_page.dart';

/// 不联网的人格列表：把这页从"要打服务端"里摘出来，只测样式归属。
class _NoNetPersonas extends PersonasNotifier {
  _NoNetPersonas(super.ref);
  @override
  Future<void> load({bool force = false}) async {}
}

TextStyle _styleOf(WidgetTester tester, String text) =>
    tester.renderObject<RenderParagraph>(find.text(text)).text.style!;

void main() {
  Future<void> pumpPersona(WidgetTester tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        personasProvider.overrideWith((ref) => _NoNetPersonas(ref)),
        defaultPersonaProvider.overrideWith((ref) => null),
      ],
      // 与真机入口同形：push 出来的路由，页本身没有 Scaffold 时才会暴露这个缺陷。
      child: MaterialApp(
        home: Builder(builder: (ctx) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => Navigator.of(ctx).push(MaterialPageRoute(
                      builder: (_) => const PersonaPage())),
                  child: const Text('进人格页'),
                ),
              ),
            )),
      ),
    ));
    await tester.tap(find.text('进人格页'));
    await tester.pumpAndSettle();
  }

  testWidgets('空态大字不许吃 Flutter 的兜底样式（48px monospace + 黄色双下划线）',
      (tester) async {
    await pumpPersona(tester);

    final body = _styleOf(tester, '还没有人格，录一段 20-40 秒的干净人声试试');
    expect(body.fontSize, lessThanOrEqualTo(20),
        reason: '兜底样式是 48px；真机量到单行 ~200px 行高，字大到横向被裁 (x 1..1051)');
    expect(body.fontFamily, isNot('monospace'),
        reason: '兜底样式唯一的字体族是 monospace（中文机上退化成超大方块字）');
    expect(body.decoration, isNot(TextDecoration.underline),
        reason: '黄色双下划线就是兜底样式的签名，正文不该带装饰');
  });

  testWidgets('页标题也不许带兜底样式的红字黄下划线', (tester) async {
    await pumpPersona(tester);

    final title = _styleOf(tester, '声音人格');
    expect(title.decoration, isNot(TextDecoration.underline));
    expect(title.color, isNot(const Color(0xD0FF0000)),
        reason: '0xD0FF0000 是 _errorTextStyle 的红，出现在页面上就是"这页没 Material"');
  });
}
