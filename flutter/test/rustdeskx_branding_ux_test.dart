import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('loadLogo renders native RustDeskX brand header by default',
      (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: MyTheme.lightTheme,
        home: Scaffold(
          body: loadLogo(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(SvgPicture), findsOneWidget);
    final richTextFinder = find.byType(RichText);
    expect(richTextFinder, findsWidgets);
    final hasBrandWordmark = tester
        .widgetList<RichText>(richTextFinder)
        .any((w) => w.text.toPlainText() == 'RustDeskX');
    expect(hasBrandWordmark, isTrue);
  });

  test('macOS MainMenu.xib and brand icon.svg carry RustDeskX branding', () {
    final mainMenu = File('macos/Runner/Base.lproj/MainMenu.xib');
    expect(mainMenu.existsSync(), isTrue);
    final mainMenuContent = mainMenu.readAsStringSync();
    expect(mainMenuContent.contains('APP_NAME'), isFalse);
    expect(mainMenuContent.contains('About RustDeskX'), isTrue);
    expect(mainMenuContent.contains('Quit RustDeskX'), isTrue);

    final iconSvg = File('assets/icon.svg');
    expect(iconSvg.existsSync(), isTrue);
    final iconContent = iconSvg.readAsStringSync();
    expect(iconContent.contains('#3B66F5'), isTrue);
    expect(iconContent.contains('#06B6D4'), isTrue);
  });

  test('MyTheme uses refined RustDeskX accent and responsive tooltip delay',
      () {
    expect(MyTheme.accent, const Color(0xFF3B66F5));
    expect(
      MyTheme.tooltipTheme().waitDuration,
      const Duration(milliseconds: 450),
    );
  });
}
