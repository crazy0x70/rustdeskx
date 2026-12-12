import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desktop/pages/file_manager_page.dart';
import 'package:flutter_hbb/desktop/widgets/list_search_action_listener.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/terminal_keyboard_utils.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/input_modifier_utils.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/terminal_model.dart';
import 'package:flutter_hbb/utils/relative_mouse_accumulator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

import '../support/property_check.dart';

final _sessionId = UuidValue('00000000-0000-4000-8000-000000000001');

class _DownloadFakeBinding extends Fake implements RustdeskImpl {
  final sent = <String>[];
  final created = <String>[];
  int nextId = 0;

  @override
  String mainGetCommonSync({required String key, dynamic hint}) => '${++nextId}';

  @override
  int versionToNumber({required String v, dynamic hint}) => v == '1.3.3' ? 1 : 2;

  @override
  Future<void> sessionSendFiles({
    required UuidValue sessionId,
    required int actId,
    required String path,
    required String to,
    required int fileNum,
    required bool includeHidden,
    required bool isRemote,
    required bool isDir,
    dynamic hint,
  }) async {
    sent.add(to);
  }

  @override
  Future<void> sessionCreateDir({
    required UuidValue sessionId,
    required int actId,
    required String path,
    required bool isRemote,
    dynamic hint,
  }) async {
    created.add(path);
  }

  @override
  Future<void> sessionCancelJob({
    required UuidValue sessionId,
    required int actId,
    dynamic hint,
  }) async {}

  @override
  String mainGetLocalOption({required String key, dynamic hint}) => '';
}

class _DownloadSession extends Fake implements FFI {
  @override
  final String id = 'download-prop-test';
  @override
  UuidValue get sessionId => _sessionId;
  @override
  late final ffiModel = FfiModel(WeakReference(this));
}

class _DownloadFetcher extends FileFetcher {
  _DownloadFetcher() : super(() => _sessionId);
  List<String> emptyDirectories = [];

  @override
  Future<List<FileDirectory>> readEmptyDirs(
          String path, bool isLocal, bool showHidden) async =>
      emptyDirectories.map((p) => FileDirectory()..path = p).toList();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('RelativeMouseAccumulator conservation & NaN/Inf safety (FL-CE9)', () {
    test('sub-pixel displacement conservation, maxDelta clamping, and non-finite immunity', () {
      checkProperty<List<(double, double)>>(
        'RelativeMouseAccumulator finite conservation & NaN/Inf immunity',
        Gen.listOf(
          Gen.doubleWithSpecials(min: -120.0, max: 120.0).flatMap(
            (dx) => Gen.doubleWithSpecials(min: -120.0, max: 120.0)
                .map((dy) => (dx, dy)),
          ),
          minLength: 1,
          maxLength: 32,
        ),
        (deltas) {
          const maxDelta = 64;
          final acc = RelativeMouseAccumulator();
          double finiteSumX = 0.0;
          double finiteSumY = 0.0;
          int emittedX = 0;
          int emittedY = 0;

          for (final (dx, dy) in deltas) {
            final out = acc.add(dx, dy, maxDelta: maxDelta);
            if (!dx.isFinite || !dy.isFinite) {
              expect(out, isNull);
            } else {
              finiteSumX += dx;
              finiteSumY += dy;
              if (out != null) {
                expect(out.x.abs(), lessThanOrEqualTo(maxDelta));
                expect(out.y.abs(), lessThanOrEqualTo(maxDelta));
                emittedX += out.x;
                emittedY += out.y;
              }
            }
          }
          // Drain remaining accumulated movement with zero deltas.
          for (var i = 0; i < 64; i++) {
            final drain = acc.add(0.0, 0.0, maxDelta: maxDelta);
            if (drain == null) break;
            emittedX += drain.x;
            emittedY += drain.y;
          }
          expect((finiteSumX - emittedX).abs(), lessThan(1.0 + 1e-6));
          expect((finiteSumY - emittedY).abs(), lessThan(1.0 + 1e-6));
        },
        runs: 150,
      );
    });
  });

  group('Terminal input modifiers & keyboard layout invariants', () {
    test('paste payloads NEVER apply locked Ctrl/Alt modifiers and respect bracketed paste', () {
      checkProperty<(String, bool, bool, bool)>(
        'terminal paste modifier invariance',
        Gen.adversarialString(maxLength: 32).flatMap(
          (payload) => Gen.boolGen().flatMap(
            (bracketed) => Gen.boolGen().flatMap(
              (ctrl) => Gen.boolGen().map((alt) => (payload, bracketed, ctrl, alt)),
            ),
          ),
        ),
        (sample) {
          final (payload, bracketed, ctrl, alt) = sample;
          final out = prepareTerminalInputPayload(
            payload,
            source: TerminalInputSource.paste,
            isMobileOrWebMobile: true,
            bracketedPasteMode: bracketed,
            ctrlLocked: ctrl,
            altLocked: alt,
          );
          final expected = bracketed ? '\x1B[200~$payload\x1B[201~' : payload;
          expect(out, expected);
        },
        runs: 120,
      );
    });

    test('control bytes and decomposed graphemes never trigger one-shot modifier rewriting', () {
      for (final ctrlByte in ['\x00', '\x03', '\t', '\n', '\r', '\x1B', '\x7F']) {
        expect(shouldApplyTerminalInputModifiers(ctrlByte), isFalse);
        expect(
          prepareTerminalInputPayload(
            ctrlByte,
            source: TerminalInputSource.keyboard,
            isMobileOrWebMobile: true,
            bracketedPasteMode: false,
            ctrlLocked: false,
            altLocked: true,
          ),
          ctrlByte == '\n' ? '\r' : ctrlByte,
        );
      }
      const decomposed = 'e\u0301';
      expect(
        prepareTerminalInputPayload(
          decomposed,
          source: TerminalInputSource.keyboard,
          isMobileOrWebMobile: true,
          bracketedPasteMode: false,
          ctrlLocked: true,
          altLocked: false,
        ),
        decomposed,
      );
      expect(applyTerminalInputModifiers('b', ctrlLocked: true, altLocked: true), '\x1B\x02');
      expect(
        shouldReleaseStaleMobileShift(
          isMobile: true,
          cachedShiftPressed: true,
          actualShiftPressed: false,
          logicalKey: LogicalKeyboardKey.keyD,
          hasTrackedShiftKeyDown: true,
        ),
        isTrue,
      );
      expect(terminalKeyboardRow1Keys, ['Esc', '/', '|', 'Home', '↑', 'End', r'\']);
      expect(terminalKeyboardRow2Keys, ['Tab', 'Ctrl+C', '~', '←', '↓', '→']);
      expect(terminalKeyboardRow3Keys, ['Ctrl', 'Alt', '-', 'PgUp', 'PgDn']);
    });

    test('TerminalModel initializes and disposes cleanly without live FFI', () {
      platformFFI.setBindingForTesting(_DownloadFakeBinding());
      final ffi = _DownloadSession();
      final model = TerminalModel(ffi, 0);
      expect(model.terminal, isNotNull);
      model.dispose();
      // Post-dispose output callbacks must be ignored without throwing.
      expect(model.terminal.onOutput, isNull);
      ffi.ffiModel.dispose();
    });
  });

  group('File manager selection navigation & download path traversal confinement', () {
    test('navigateSelection and pageDelta stay strictly within valid entry index bounds', () {
      checkProperty<(int, int, int, bool)>(
        'navigateSelection bounds invariant',
        Gen.intRange(1, 30).flatMap(
          (count) => Gen.intRange(-1, count - 1).flatMap(
            (start) => Gen.intRange(-40, 40).flatMap(
              (delta) => Gen.boolGen().map((shift) => (count, start, delta, shift)),
            ),
          ),
        ),
        (sample) {
          final (count, start, delta, shift) = sample;
          final entries = List<Entry>.generate(
            count,
            (i) => Entry()
              ..name = 'f$i'
              ..path = '/f$i',
          );
          final initial = start < 0 ? <Entry>[] : <Entry>[entries[start]];
          final next = navigateSelection(entries, initial, delta, shift);
          expect(next, isNotEmpty);
          for (final e in next) {
            expect(entries.contains(e), isTrue);
          }
          if (!shift) {
            expect(next.length, 1);
          }
        },
        runs: 150,
      );

      expect(pageDelta(12, 10, 19, true), 7);
      expect(pageDelta(19, 10, 19, true), 9);
      expect(pageDelta(12, 10, 19, false), -2);
      expect(pageDelta(10, 10, 19, false), -9);
    });

    testWidgets('Enter does not trigger ListSearchActionListener type-to-search', (tester) async {
      final node = FocusNode();
      addTearDown(node.dispose);
      final searched = <String>[];
      await tester.pumpWidget(MaterialApp(
        home: ListSearchActionListener(
          node: node,
          buffer: TimeoutStringBuffer(),
          onNext: searched.add,
          onSearch: searched.add,
          child: const SizedBox(),
        ),
      ));
      node.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter, character: '\r');
      expect(searched, isEmpty);
    });

    test('downloads reject adversarial traversal names, empty-dir escapes, and local symlinks', () async {
      final binding = _DownloadFakeBinding();
      platformFFI.setBindingForTesting(binding);
      final session = _DownloadSession();
      session.ffiModel.pi.version = '1.5.1';
      final fetcher = _DownloadFetcher();
      final destination =
          DirectoryData(FileDirectory()..path = '/downloads', DirectoryOptions());
      final controller = FileController(
        isLocal: false,
        getSessionID: () => _sessionId,
        rootState: WeakReference(session),
        jobController: JobController(() => _sessionId, () => null),
        fileFetcher: fetcher,
        getOtherSideDirectoryData: () => destination,
      );
      addTearDown(session.ffiModel.dispose);
      controller.directory.value.path = '/remote';

      Future<void> download(String name, {bool directory = false}) async {
        final entry = Entry()
          ..name = name
          ..path = '/remote/$name'
          ..entryType = directory ? 0 : 4;
        final items = SelectedItems(isLocal: false)..add(entry);
        await controller.sendFiles(items, destination);
      }

      for (final windows in [false, true]) {
        destination.options.isWindows = windows;
        destination.directory.path = windows ? r'C:\downloads' : '/downloads';
        for (final bad in [
          '../outside.txt',
          '/outside.txt',
          '.',
          '..',
          '',
          'bad\x00name',
          if (windows) ...[r'..\outside.txt', r'C:\outside.txt', r'\\host\share'],
        ]) {
          binding.sent.clear();
          await download(bad);
          expect(binding.sent, isEmpty, reason: 'must reject $bad (win=$windows)');
          expect(controller.jobController.jobTable.last.state, JobState.error);
        }
      }

      final temp = await Directory.systemTemp.createTemp('rustdesk_prop_dl_');
      addTearDown(() => temp.delete(recursive: true));
      final outside = await Directory('${temp.path}/outside').create();
      final downloads = await Directory('${temp.path}/downloads').create();
      await Link('${downloads.path}/docs').create(outside.path);
      destination.directory.path = downloads.path;
      destination.options.isWindows = Platform.isWindows;
      fetcher.emptyDirectories = ['/remote/docs/empty'];
      binding.created.clear();
      await download('docs', directory: true);
      expect(binding.created, isEmpty);
      expect(controller.jobController.jobTable.last.state, JobState.error);
    });
  });
}
