import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/autocomplete.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_home_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/widgets/dialog.dart';
import 'package:flutter_hbb/models/file_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/native_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:uuid/uuid.dart';

import '../support/property_check.dart';

class _FakeAsyncRustdeskImpl implements RustdeskImpl {
  final Map<String, String> options;
  Future<String> Function(String key)? onGetOption;
  Future<void> Function(String key, String value)? onSetOption;

  _FakeAsyncRustdeskImpl({
    Map<String, String>? options,
    this.onGetOption,
    this.onSetOption,
  }) : options = options ?? <String, String>{};

  @override
  String translate({required String name, required String locale, dynamic hint}) =>
      name;

  @override
  bool isIncomingOnly({dynamic hint}) => true;

  @override
  bool isOutgoingOnly({dynamic hint}) => false;

  @override
  bool isDisableSettings({dynamic hint}) => false;

  @override
  bool isDisableInstallation({dynamic hint}) => true;

  @override
  bool isCustomClient({dynamic hint}) => false;

  @override
  Future<bool> isPresetPassword({dynamic hint}) async => false;

  @override
  bool mainIsInstalled({dynamic hint}) => true;

  @override
  bool mainIsInstalledDaemon({required bool prompt, dynamic hint}) => true;

  @override
  bool mainIsCanScreenRecording({required bool prompt, dynamic hint}) => true;

  @override
  bool mainIsProcessTrusted({required bool prompt, dynamic hint}) => true;

  @override
  bool mainIsCanInputMonitoring({required bool prompt, dynamic hint}) => true;

  @override
  bool mainIsOptionFixed({required String key, dynamic hint}) => false;

  @override
  String mainGetBuildinOption({required String key, dynamic hint}) => '';

  @override
  String mainGetLocalOption({required String key, dynamic hint}) =>
      key == kCommConfKeyLang ? 'en' : '';

  @override
  String getLocalFlutterOption({required String k, dynamic hint}) => '';

  @override
  String mainGetOptionSync({required String key, dynamic hint}) =>
      options[key] ?? '';

  @override
  Future<String> mainGetOption({required String key, dynamic hint}) async {
    if (onGetOption != null) return onGetOption!(key);
    return options[key] ?? '';
  }

  @override
  Future<String> mainGetOptions({dynamic hint}) async => jsonEncode(options);

  @override
  Future<void> mainSetOption({
    required String key,
    required String value,
    dynamic hint,
  }) async {
    if (onSetOption != null) {
      await onSetOption!(key, value);
      return;
    }
    options[key] = value;
  }

  @override
  Future<String> mainGetCommon({required String key, dynamic hint}) async => '';

  @override
  String mainGetCommonSync({required String key, dynamic hint}) => '';

  @override
  Future<String> mainGetMyId({dynamic hint}) async => '123456789';

  @override
  Future<String> mainGetTemporaryPassword({dynamic hint}) async => 'abc12345';

  @override
  Future<void> mainUpdateTemporaryPassword({dynamic hint}) async {}

  @override
  Future<String> mainGetError({dynamic hint}) async => '';

  @override
  Future<String> mainGetConnectStatus({dynamic hint}) async =>
      '{"status_num":-1,"video_conn_count":0}';

  @override
  bool mainCurrentIsWayland({dynamic hint}) => false;

  @override
  bool mainIsLoginWayland({dynamic hint}) => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Peer _makePeer(String id, {String alias = '', String username = '', bool online = false}) {
  final p = Peer(
    id: id,
    username: username,
    hostname: '',
    alias: alias,
    platform: '',
    tags: [],
    hash: '',
    password: '',
    forceAlwaysRelay: false,
    rdpPort: '',
    rdpUsername: '',
    loginName: '',
    device_group_name: '',
    note: '',
  );
  p.online = online;
  return p;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CustomAlertDialog focus, keyboard navigation & CJK IME safety (FL-CE8)', () {
    testWidgets(
      'Enter does NOT submit while EditableText has active IME composing range, and submits once committed',
      (tester) async {
        final ctrl = TextEditingController();
        final focus = FocusNode();
        addTearDown(() {
          ctrl.dispose();
          focus.dispose();
        });

        var submits = 0;
        var cancels = 0;

        await tester.pumpWidget(
          MaterialApp(
            theme: MyTheme.lightTheme,
            home: Scaffold(
              body: CustomAlertDialog(
                title: const Text('Server Settings'),
                content: TextField(
                  controller: ctrl,
                  focusNode: focus,
                  autofocus: true,
                ),
                onSubmit: () => submits++,
                onCancel: () => cancels++,
                actions: [
                  OutlinedButton(onPressed: () => cancels++, child: const Text('Cancel')),
                  ElevatedButton(onPressed: () => submits++, child: const Text('OK')),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(focus.hasFocus, isTrue);

        // Simulate active CJK IME composition (`composing: TextRange(start: 0, end: 2)`).
        ctrl.value = const TextEditingValue(
          text: '服务',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(submits, 0, reason: 'Enter during IME composing must not submit dialog');

        // Commit IME composition (composing becomes TextRange.empty).
        ctrl.value = const TextEditingValue(
          text: '服务器',
          selection: TextSelection.collapsed(offset: 3),
          composing: TextRange.empty,
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(submits, 1, reason: 'Enter after IME commit must submit dialog');

        // Escape cancels cleanly.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        expect(cancels, 1);

        // Unmounting disposes internal FocusScopeNode cleanly.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
        expectZeroFlutterErrors(tester);
      },
    );

    testWidgets('DialogTextField preserves caret position across focus loss/regain', (tester) async {
      final controller = TextEditingController();
      final focusNode = FocusNode();
      addTearDown(() {
        controller.dispose();
        focusNode.dispose();
      });

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: DialogTextField(
            title: '2FA code',
            controller: controller,
            focusNode: focusNode,
          ),
        ),
      ));
      await tester.enterText(find.byType(TextField), '123456');
      focusNode.unfocus();
      await tester.pump();
      focusNode.requestFocus();
      await tester.pump();
      expect(controller.selection, const TextSelection.collapsed(offset: 6));
      expectZeroFlutterErrors(tester);
    });
  });

  group('ServerSettingsDialogView responsive safety (280..1200px) & paste/save lifecycle', () {
    testWidgets('renders with zero overflow across 280px..1200px viewports and light/dark themes',
        (tester) async {
      PlatformFFI.instance.setBindingForTesting(_FakeAsyncRustdeskImpl());
      addTearDown(tester.view.reset);

      const viewports = [
        (Size(280, 620), false),
        (Size(360, 720), false),
        (Size(560, 700), true),
        (Size(1200, 820), true),
      ];
      for (final (size, desktopLayout) in viewports) {
        for (final theme in [MyTheme.lightTheme, MyTheme.darkTheme]) {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1.0;

          String? savedId;
          await tester.pumpWidget(
            MaterialApp(
              theme: theme,
              home: Scaffold(
                body: ServerSettingsDialogView(
                  initialConfig: ServerConfig(),
                  appLang: 'en',
                  desktopLayout: desktopLayout,
                  allowRelay: true,
                  readClipboard: () async =>
                      'ID Server: desk.example.com\nRelay Server: relay.example.com\nKey: mykey==',
                  onClose: () {},
                  onSave: (controllers, errMsgs, config) async {
                    savedId = config.idServer;
                    return true;
                  },
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expectZeroFlutterErrors(tester);

          // Tap Paste Config and verify form populates without error.
          await tester.tap(find.text('Paste Config'));
          await tester.pumpAndSettle();
          expect(find.text('desk.example.com'), findsOneWidget);
          expectZeroFlutterErrors(tester);
          expect(savedId, isNull);
        }
      }
      expect(
        PeerTabIndex.values,
        const [PeerTabIndex.recent, PeerTabIndex.fav, PeerTabIndex.lan],
      );
    });
  });

  group('ControlledAsyncQueue lifecycle safety (DesktopHomePage & AllPeersLoader & FileFetcher)', () {
    testWidgets(
      'DesktopHomePage tolerates out-of-order async option completions and unmount while in-flight',
      (tester) async {
        final queue = ControlledAsyncQueue<String>();
        final fake = _FakeAsyncRustdeskImpl(
          options: {
            'direct-server': 'Y',
            'local-ip-addr': '192.168.1.50',
          },
          onGetOption: (key) {
            if (key == 'direct-server') return queue.enqueue();
            return Future.value(key == 'local-ip-addr' ? '192.168.1.50' : '');
          },
        );

        final prevIsTest = isTest;
        isTest = true;
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        const channels = [
          MethodChannel('window_manager'),
          MethodChannel('uni_links/messages'),
          MethodChannel('uni_links/events'),
          MethodChannel('plugins.flutter.io/url_launcher'),
          MethodChannel('plugins.flutter.io/url_launcher_macos'),
        ];
        for (final channel in channels) {
          messenger.setMockMethodCallHandler(channel, (_) async => null);
        }
        PlatformFFI.instance.setBindingForTesting(fake);
        if (!Get.isRegistered<FFI>()) {
          await initGlobalFFI();
        }
        if (Get.isRegistered<DesktopTabController>()) {
          Get.delete<DesktopTabController>();
        }
        final tabController = DesktopTabController(tabType: DesktopTabType.main);
        tabController.state.value.selected = 1;
        Get.put<DesktopTabController>(tabController);
        addTearDown(() {
          for (final channel in channels) {
            messenger.setMockMethodCallHandler(channel, null);
          }
          if (Get.isRegistered<DesktopTabController>()) {
            Get.delete<DesktopTabController>();
          }
          if (Get.isRegistered<RxBool>(tag: 'stop-service')) {
            Get.delete<RxBool>(tag: 'stop-service');
          }
          isTest = prevIsTest;
          tester.view.reset();
        });

        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            theme: MyTheme.lightTheme,
            home: Scaffold(
              body: const DesktopHomePage(),
            ),
          ),
        );
        await tester.pump();

        // Unmount BEFORE pending async option queries resolve: must NOT throw setState-after-dispose!
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        queue.completeAllWith('Y');
        await tester.pump(const Duration(milliseconds: 50));
        expectZeroFlutterErrors(tester);
      },
    );

    test('AllPeersLoader merges metadata, filters direct LAN IPs, and skips unconfigured ID server',
        () async {
      final merged = mergeAutocompletePeers(
        addressBookPeers: [_makePeer('123456789', alias: 'Office', username: 'ab')],
        lanPeers: [_makePeer('123456789', username: 'lan', online: true)],
      );
      expect(merged.single.alias, 'Office');
      expect(merged.single.username, 'ab');
      expect(merged.single.online, isTrue);

      final peers = [
        _makePeer('192.168.1.42'),
        _makePeer('[2001:db8::1]:21118'),
        _makePeer('123456789'),
      ];
      expect(autocompleteOnlineQueryIds(peers, limit: 20), ['123456789']);

      PlatformFFI.instance.setBindingForTesting(_FakeAsyncRustdeskImpl());
      final queries = <List<String>>[];
      final loader = AllPeersLoader(
        queryOnlines: (ids) async => queries.add(ids),
        queryOnlineDebounce: const Duration(milliseconds: 1),
      );
      loader.queryOnlines(peers);
      await Future.delayed(const Duration(milliseconds: 15));
      expect(queries, isEmpty);
    });

    test('FileFetcher cancels superseded directory reads cleanly', () async {
      final sid = UuidValue('00000000-0000-4000-8000-000000000042');
      final fetcher = FileFetcher(
        () => sid,
        readRemoteDirectory: (_, __, ___) async {},
      );
      final req1 = fetcher.fetchDirectory('/dir1', false, false);
      final req2 = fetcher.fetchDirectory('/dir2', false, false);
      // Complete out-of-order (LIFO) without throwing.
      fetcher.tryCompleteTask(
        jsonEncode({'id': 0, 'path': '/dir2', 'entries': <dynamic>[]}),
        'false',
      );
      expect((await req2).path, '/dir2');
      fetcher.tryCompleteTask(
        jsonEncode({'id': 0, 'path': '/dir1', 'entries': <dynamic>[]}),
        'false',
      );
      expect((await req1).path, '/dir1');

      // Session switch must cancel any in-flight reads with StateError.
      final staleReq = fetcher.fetchDirectory('/stale', false, false);
      Object? caught;
      unawaited(staleReq.catchError((Object e) {
        caught = e;
        return FileDirectory();
      }));
      fetcher.beginRemoteSession();
      await Future<void>.delayed(Duration.zero);
      expect(caught, isA<StateError>());
    });
  });
}
