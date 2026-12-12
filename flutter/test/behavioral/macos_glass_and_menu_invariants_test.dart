import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/models/terminal_mouse_handler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

import '../support/property_check.dart';

const _captureMouse = '\x1b[?1007l\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?1003h';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('MacGlass design-system & tiny-container clamp safety invariants (FL-CE10)', () {
    testWidgets(
      'MacGlassCard, MacSegmentedControl, MacInlineSwitch, and LiquidGlassBar obey accessibility & tiny-size invariants',
      (tester) async {
        const configs = [
          (Brightness.light, false, false, false),
          (Brightness.dark, false, false, false),
          (Brightness.light, true, false, true),
          (Brightness.dark, false, true, true),
        ];

        for (final (brightness, highContrast, accessibleNav, disableAnim) in configs) {
          final theme = brightness == Brightness.dark
              ? MyTheme.darkTheme
              : MyTheme.lightTheme;
          var switchVal = true;
          var selectedTab = 'a';

          await tester.pumpWidget(
            MediaQuery(
              data: MediaQueryData(
                size: const Size(800, 600),
                highContrast: highContrast,
                accessibleNavigation: accessibleNav,
                disableAnimations: disableAnim,
              ),
              child: MaterialApp(
                theme: theme,
                home: Scaffold(
                  body: StatefulBuilder(
                    builder: (context, setState) {
                      final reduced = shouldReduceGlassTransparency(context);
                      expect(reduced, highContrast || accessibleNav);
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const MacGlassCard(
                            child: SizedBox(width: 120, height: 48, child: Text('Card')),
                          ),
                          // Tiny container (< 16px) exercises FL-CE10 safe .clamp bounds!
                          const SizedBox(
                            width: 12,
                            height: 6,
                            child: MacGlassCard(child: SizedBox.expand()),
                          ),
                          MacSegmentedControl<String>(
                            height: 12,
                            items: const [
                              MacSegmentedItem(value: 'a', label: 'A'),
                              MacSegmentedItem(value: 'b', label: 'B'),
                            ],
                            selectedValue: selectedTab,
                            onChanged: (v) => setState(() => selectedTab = v),
                          ),
                          MacInlineSwitch(
                            width: 10,
                            height: 6,
                            value: switchVal,
                            onChanged: (v) => setState(() => switchVal = v),
                          ),
                          const LiquidGlassBar(
                            child: Padding(
                              padding: EdgeInsets.all(4),
                              child: Text('Toolbar'),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expectZeroFlutterErrors(tester);

          // Accessibility reduced-transparency mode must disable BackdropFilter blur.
          if (highContrast || accessibleNav) {
            expect(find.byType(BackdropFilter), findsNothing);
          }

          // Verify zero nested BackdropFilter widgets anywhere in the tree.
          final backdropElements = find.byType(BackdropFilter).evaluate().toList();
          for (final el in backdropElements) {
            var ancestorHasBackdrop = false;
            el.visitAncestorElements((ancestor) {
              if (ancestor.widget is BackdropFilter) {
                ancestorHasBackdrop = true;
                return false;
              }
              return true;
            });
            expect(ancestorHasBackdrop, isFalse,
                reason: 'Nested BackdropFilter degrades GPU compositing');
          }
        }
      },
    );
  });

  group('Terminal main-screen vs alt-screen trackpad & mouse routing state machine', () {
    Future<TerminalViewState> mountTerminal(
      WidgetTester tester,
      Terminal terminal,
      TerminalController controller,
    ) async {
      await tester.pumpWidget(MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: const EdgeInsets.only(left: 30, top: 50),
            child: SizedBox(
              width: 400,
              height: 120,
              child: TerminalMouseInteraction(terminal, controller: controller),
            ),
          ),
        ),
      ));
      terminal.write(List.generate(80, (i) => 'line $i\r\n').join());
      await tester.pump();
      return tester.state<TerminalViewState>(find.byType(TerminalView));
    }

    Future<void> scrollTrackpad(WidgetTester tester, Offset point, double distance) async {
      final pointer = TestPointer(2, PointerDeviceKind.trackpad);
      await tester.sendEventToBinding(pointer.panZoomStart(point));
      await tester.sendEventToBinding(pointer.panZoomUpdate(point, pan: Offset(0, distance)));
      await tester.sendEventToBinding(
          pointer.panZoomUpdate(point, pan: Offset(0, distance * 2)));
      await tester.sendEventToBinding(pointer.panZoomEnd());
      await tester.pump();
    }

    testWidgets(
      'alt-screen switches cleanly between SGR wheel reporting, arrow fallback, and local scrollback',
      (tester) async {
        final output = <String>[];
        final terminal = Terminal()..onOutput = output.add;
        final controller = TerminalController();
        final view = await mountTerminal(tester, terminal, controller);
        final render = view.renderTerminal;
        final point = render.localToGlobal(
            Offset(render.cellSize.width * 2.5, render.lineHeight * 1.5));

        // 1. Alt-screen with SGR mouse capture -> emits SGR wheel 64 without scrolling local history.
        terminal.write('\x1b[?1049h$_captureMouse');
        await tester.pump();
        await scrollTrackpad(tester, point, render.lineHeight * 3);
        expect(output, isNotEmpty);
        expect(output, everyElement('\x1b[<64;3;2M'));
        expect(view.widget.scrollController!.offset, 0);

        // 2. Disable mouse capture in alt-screen -> simulates Down arrow (\x1b[B).
        output.clear();
        terminal.write('\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?1006l');
        await tester.pump();
        await scrollTrackpad(tester, point, -48);
        expect(output, isNotEmpty);
        expect(output, everyElement('\x1b[B'));

        // 3. Leave alt-screen -> restores local scrollback with zero terminal output.
        output.clear();
        terminal.write('\x1b[?1049l');
        await tester.pump();
        final before = view.widget.scrollController!.offset;
        await scrollTrackpad(tester, point, 48);
        expect(output, isEmpty);
        expect(view.widget.scrollController!.offset, lessThan(before));
        expectZeroFlutterErrors(tester);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  });
}
