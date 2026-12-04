import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/overlay.dart'
    show QualityMonitor, qualityDelayColor;
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

final _sessionId = UuidValue('00000000-0000-0000-0000-000000000000');

class _FakeFFI implements FFI {
  @override
  UuidValue get sessionId => _sessionId;

  @override
  late final FfiModel ffiModel = FfiModel(WeakReference(this));

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _VisibleQualityMonitorModel extends QualityMonitorModel {
  _VisibleQualityMonitorModel(super.parent);

  @override
  bool get show => true;

  void refresh() => notifyListeners();
}

void main() {
  test('the quality monitor names the WebRTC transport only on web', () {
    final ffi = _FakeFFI();
    ffi.ffiModel.cachedPeerData.streamType = 'WebRTC';
    final model = QualityMonitorModel(WeakReference(ffi));
    // Off the web the session tab's tooltip already names the transport.
    expect(isWeb, isFalse);
    expect(model.webrtcTransport, isNull);
  });

  test('qualityDelayColor grades latency thresholds', () {
    expect(qualityDelayColor(null), Colors.white);
    expect(qualityDelayColor('4'), Colors.green);
    expect(qualityDelayColor('80'), Colors.orangeAccent);
    expect(qualityDelayColor('180'), Colors.redAccent);
  });

  testWidgets('QualityMonitor shows real delay at 0 fps and dash when null',
      (tester) async {
    final ffi = _FakeFFI();
    final model = _VisibleQualityMonitorModel(WeakReference(ffi));
    addTearDown(model.dispose);
    model.data.fps = '0';
    model.data.delay = '48';

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: QualityMonitor(model),
        ),
      ),
    );

    final delayRow =
        find.ancestor(of: find.text('Delay'), matching: find.byType(Row));
    expect(find.descendant(of: delayRow, matching: find.text('48ms')),
        findsOneWidget);
    expect(find.text('0ms'), findsNothing);
    expect(
        tester
            .widget<Text>(
                find.descendant(of: delayRow, matching: find.text('48ms')))
            .style
            ?.color,
        Colors.green);

    model.data.delay = null;
    model.refresh();
    await tester.pump();

    expect(find.descendant(of: delayRow, matching: find.text('-')),
        findsOneWidget);
    expect(find.text('-ms'), findsNothing);
    expect(find.text('0ms'), findsNothing);
    expect(
        tester
            .widget<Text>(
                find.descendant(of: delayRow, matching: find.text('-')))
            .style
            ?.color,
        Colors.white);
  });
}
