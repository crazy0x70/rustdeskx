import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show getRadio;
import 'package:flutter_hbb/desktop/widgets/remote_toolbar.dart'
    show RdoMenuButton;
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('RdoMenuButton reselectable toggles and preserves selected value',
      (tester) async {
    final received = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RdoMenuButton<String>(
            value: 'custom',
            groupValue: 'custom',
            reselectable: true,
            ffi: null,
            onChanged: received.add,
            child: const Text('Custom'),
          ),
        ),
      ),
    );

    final reselectableRadio = tester
        .widget<RadioMenuButton<String>>(find.byType(RadioMenuButton<String>));
    expect(reselectableRadio.toggleable, isTrue);

    await tester.tap(find.text('Custom'));
    await tester.pumpAndSettle();
    expect(received, ['custom']);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RdoMenuButton<String>(
            value: 'custom',
            groupValue: 'custom',
            reselectable: false,
            ffi: null,
            onChanged: received.add,
            child: const Text('Custom'),
          ),
        ),
      ),
    );

    // Flutter 3.24.5's RadioMenuButton.build omits the groupValue != value
    // guard in MenuItemButton.onPressed, so assert the forwarded flag directly.
    final defaultRadio = tester
        .widget<RadioMenuButton<String>>(find.byType(RadioMenuButton<String>));
    expect(defaultRadio.toggleable, isFalse);
  });

  testWidgets('getRadio reselectable invokes onChange only when enabled',
      (tester) async {
    final reselectableCalls = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: getRadio<String>(
            const Text('Custom'),
            'custom',
            'custom',
            reselectableCalls.add,
            reselectable: true,
          ),
        ),
      ),
    );

    final reselectableTile = tester
        .widget<RadioListTile<String>>(find.byType(RadioListTile<String>));
    expect(reselectableTile.toggleable, isTrue);

    await tester.tap(find.text('Custom'));
    await tester.pumpAndSettle();
    expect(reselectableCalls, ['custom']);

    final defaultCalls = <String?>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: getRadio<String>(
            const Text('Custom'),
            'custom',
            'custom',
            defaultCalls.add,
            reselectable: false,
          ),
        ),
      ),
    );

    final defaultTile = tester
        .widget<RadioListTile<String>>(find.byType(RadioListTile<String>));
    expect(defaultTile.toggleable, isFalse);

    await tester.tap(find.text('Custom'));
    await tester.pumpAndSettle();
    expect(defaultCalls, isEmpty);
  });
}
