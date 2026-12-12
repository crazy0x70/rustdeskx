import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_actions.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_constants.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/shortcut_utils.dart';
import 'package:flutter_hbb/common/widgets/remote_input.dart';
import 'package:flutter_hbb/desktop/widgets/windows_cm_window_position.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/widgets/floating_mouse_widgets.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/local_flutter_shortcuts.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/property_check.dart';

class _FloatingButtonFakeBinding extends Fake implements RustdeskImpl {
  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  Future<void> setLocalFlutterOption({
    required String k,
    required String v,
    dynamic hint,
  }) async {}
}

class _HoldFakeInput extends Fake implements InputModel {
  final events = <(String, MouseButtons)>[];

  @override
  Future<void> tapDown(MouseButtons button) async => events.add(('down', button));

  @override
  Future<void> tapUp(MouseButtons button) async => events.add(('up', button));
}

class _HoldFakeFFI extends Fake implements FFI {}

class _HoldFakeCursor extends CursorModel {
  _HoldFakeCursor(FFI ffi) : super(WeakReference(ffi));
  final syncs = <Completer<void>>[];

  @override
  Future<void> syncCursorPosition() {
    final c = Completer<void>();
    syncs.add(c);
    return c.future;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Cross-language Rust/Dart shortcut fixtures parity (all 4 fixtures)', () {
    test('default_keyboard_shortcuts.json matches kDefaultShortcutBindings', () {
      final fixture = jsonDecode(
        File('test/fixtures/default_keyboard_shortcuts.json').readAsStringSync(),
      ) as List<dynamic>;
      expect(kDefaultShortcutBindings, equals(fixture));
    });

    test('supported_shortcut_keys.json and shortcut_key_usb_hid.json match physicalKeyName', () {
      final supported = (jsonDecode(
        File('test/fixtures/supported_shortcut_keys.json').readAsStringSync(),
      ) as List<dynamic>)
          .cast<String>()
          .toSet();
      final pairs = (jsonDecode(
        File('test/fixtures/shortcut_key_usb_hid.json').readAsStringSync(),
      ) as List<dynamic>)
          .cast<List<dynamic>>();

      for (final pair in pairs) {
        final name = pair[0] as String;
        final usage = pair[1] as int;
        expect(physicalKeyName(PhysicalKeyboardKey(0x00070000 | usage)), equals(name));
      }
      expect(pairs.map((p) => p[0] as String).toSet(), equals(supported));
      expect(physicalKeyName(PhysicalKeyboardKey.shiftLeft), isNull);
      expect(physicalKeyName(PhysicalKeyboardKey.escape), isNull);
    });

    test('key_up_shortcut_actions.json matches kShortcutActionsRunOnKeyUp', () {
      final fixture = (jsonDecode(
        File('test/fixtures/key_up_shortcut_actions.json').readAsStringSync(),
      ) as List<dynamic>)
          .cast<String>()
          .toSet();
      expect(kShortcutActionsRunOnKeyUp, equals(fixture));
      final actions = <String>{
        for (final g in kKeyboardShortcutActionGroups)
          for (final child in g.children)
            ...switch (child) {
              KeyboardShortcutActionEntry(:final id) => [id],
              KeyboardShortcutActionSubgroup(:final entries) =>
                entries.map((e) => e.id),
            },
      };
      for (final id in kShortcutActionsRunOnKeyUp) {
        expect(actions, contains(id));
      }
    });
  });

  group('Shortcut parsing & LocalFlutterShortcutDispatcher state machine', () {
    test('shortcutBindingMapsFrom filters malformed inputs and preserves canonical modifier save order', () {
      expect(shortcutBindingMapsFrom('invalid'), isEmpty);
      expect(
        canonicalShortcutModsForSave({'shift', 'ctrl', 'primary', 'alt'}),
        ['primary', 'ctrl', 'alt', 'shift'],
      );
      expect(shouldSeedDefaultShortcutBindings(<String, dynamic>{}), isTrue);
      expect(
        shouldSeedDefaultShortcutBindings(<String, dynamic>{'bindings': <dynamic>[]}),
        isFalse,
      );
    });

    test('dispatcher releases held forwarded keys and suppresses duplicate repeats across actions', () async {
      final triggered = <String>[];
      final released = <String>[];
      final dispatcher = LocalFlutterShortcutDispatcher(onTriggered: triggered.add);
      addTearDown(() {
        dispatcher.clear();
        LocalFlutterShortcutDispatcher.resetFiredKeys();
      });

      dispatcher.recordForwardedKey(
        PhysicalKeyboardKey.keyW,
        down: true,
        release: () async => released.add('W'),
      );

      final keyDown = const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyP,
        logicalKey: LogicalKeyboardKey.keyP,
        timeStamp: Duration.zero,
      );
      final keyRepeat = const KeyRepeatEvent(
        physicalKey: PhysicalKeyboardKey.keyP,
        logicalKey: LogicalKeyboardKey.keyP,
        timeStamp: Duration.zero,
      );
      final keyUp = const KeyUpEvent(
        physicalKey: PhysicalKeyboardKey.keyP,
        logicalKey: LogicalKeyboardKey.keyP,
        timeStamp: Duration.zero,
      );

      expect(
        dispatcher.tryDispatch(keyDown, match: () => kShortcutActionToggleViewOnly),
        isTrue,
      );
      // KeyRepeat while held must be swallowed without re-firing.
      expect(
        dispatcher.tryDispatch(keyRepeat, match: () => kShortcutActionToggleViewOnly),
        isTrue,
      );
      expect(
        dispatcher.tryDispatch(keyUp, match: () => kShortcutActionToggleViewOnly),
        isTrue,
      );
      await pumpEventQueue();
      expect(triggered, [kShortcutActionToggleViewOnly]);
      expect(released, ['W']);
    });
  });

  group('FloatingLeftRightButton hold/cancel/dispose & tiny-screen clamp safety (FL-CE10)', () {
    late bool prevIsMobile;
    setUp(() {
      prevIsMobile = isMobile;
      isMobile = true;
      isSpecialHoldDragActive = false;
      platformFFI.setBindingForTesting(_FloatingButtonFakeBinding());
    });
    tearDown(() {
      isMobile = prevIsMobile;
      isSpecialHoldDragActive = false;
    });

    for (final end in ['release', 'cancel', 'dispose']) {
      testWidgets('pending hold cannot fire stale tapDown after $end (native Dart VM)', (tester) async {
        final cancel = end == 'cancel';
        final ffi = _HoldFakeFFI();
        final input = _HoldFakeInput();
        final cursor = _HoldFakeCursor(ffi);
        final button = cancel ? MouseButtons.right : MouseButtons.left;

        await tester.pumpWidget(MaterialApp(
          home: Stack(children: [
            FloatingLeftRightButton(
              isLeft: !cancel,
              inputModel: input,
              cursorModel: cursor,
            ),
          ]),
        ));
        await tester.pump();

        final target = find.byType(FloatingLeftRightButton);
        final first = await tester.startGesture(tester.getCenter(target));
        await tester.pump(const Duration(milliseconds: 201));
        expect(cursor.syncs, hasLength(1));

        if (end == 'dispose') {
          await tester.pumpWidget(const SizedBox());
          cursor.syncs.single.complete();
          await tester.pump(const Duration(milliseconds: 1));
          expect(input.events, isEmpty);
          return;
        }
        if (cancel) {
          await first.cancel();
        } else {
          await first.up();
        }
        final second = await tester.startGesture(tester.getCenter(target));
        await tester.pump(const Duration(milliseconds: 201));
        cursor.syncs.first.complete();
        await tester.pump();
        expect(input.events, isEmpty);
        cursor.syncs.last.complete();
        await tester.pump();
        expect(input.events, [('down', button)]);
        await second.up();
        expect(input.events, [('down', button), ('up', button)]);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 1));
        expectZeroFlutterErrors(tester);
      });
    }

    testWidgets('dragging FloatingLeftRightButton on tiny viewport never throws clamp ArgumentError',
        (tester) async {
      tester.view.physicalSize = const Size(40, 40);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final ffi = _HoldFakeFFI();
      final input = _HoldFakeInput();
      final cursor = _HoldFakeCursor(ffi);
      await tester.pumpWidget(MaterialApp(
        home: Stack(children: [
          FloatingLeftRightButton(
            isLeft: true,
            inputModel: input,
            cursorModel: cursor,
          ),
        ]),
      ));
      await tester.pump();
      await tester.drag(find.byType(FloatingLeftRightButton), const Offset(200, 200),
          warnIfMissed: false);
      await tester.pump();
      expectZeroFlutterErrors(tester);
    });
  });

  group('Windows CM window positioning multi-DPI single-setBounds invariants', () {
    testWidgets('side-panel toggle executes single setBounds across 100%, 125%, 150%, 200% DPI',
        (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      const windowChannel = MethodChannel('window_manager');
      const screenChannel = MethodChannel('flutter/windowsize');
      addTearDown(() {
        messenger.setMockMethodCallHandler(windowChannel, null);
        messenger.setMockMethodCallHandler(screenChannel, null);
      });

      for (final scale in [1.0, 1.25, 1.5, 2.0]) {
        final monW = 1920.0 * scale;
        final monH = 1080.0 * scale;
        final closedW = 300.0 * scale;
        final openW = 700.0 * scale;
        final h = 490.0 * scale;
        var bounds = Rect.fromLTWH(monW - closedW, 0, closedW, h);
        final expectedOpen = Rect.fromLTWH(monW - openW, 0, openW, h);
        final expectedClosed = bounds;
        var calls = 0;

        messenger.setMockMethodCallHandler(
          screenChannel,
          (_) async => {
            'frame': [bounds.left, bounds.top, bounds.width, bounds.height],
            'scaleFactor': scale,
            'screen': {
              'frame': [0.0, 0.0, monW, monH],
              'visibleFrame': [0.0, 0.0, monW, monH - 40.0 * scale],
              'scaleFactor': scale,
            },
          },
        );
        messenger.setMockMethodCallHandler(windowChannel, (call) async {
          if (call.method == 'setBounds') {
            final args = call.arguments as Map;
            final ratio = args['devicePixelRatio'] as double;
            calls++;
            bounds = Rect.fromLTWH(
              args['x'] == null ? bounds.left : (args['x'] as double) * ratio,
              args['y'] == null ? bounds.top : (args['y'] as double) * ratio,
              args['width'] == null ? bounds.width : (args['width'] as double) * ratio,
              args['height'] == null ? bounds.height : (args['height'] as double) * ratio,
            );
          }
          return null;
        });

        await setWindowsCmWindowBounds(const Size(700, 490));
        expect(calls, 1, reason: 'scale=$scale open');
        expect(bounds, expectedOpen);

        calls = 0;
        await setWindowsCmWindowBounds(const Size(300, 490));
        expect(calls, 1, reason: 'scale=$scale close');
        expect(bounds, expectedClosed);
      }
    });
  });
}
