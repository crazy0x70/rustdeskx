import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_home_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

import '../../common/shared_state.dart';

class DesktopTabPage extends StatefulWidget {
  const DesktopTabPage({Key? key}) : super(key: key);

  @override
  State<DesktopTabPage> createState() => _DesktopTabPageState();

  static void onAddSetting(
      {SettingsTabKey initialPage = SettingsTabKey.general}) {
    if (bind.isDisableSettings()) {
      return;
    }
    try {
      final DesktopTabController tabController =
          Get.find<DesktopTabController>();
      tabController.add(TabInfo(
          key: kTabLabelSettingPage,
          label: kTabLabelSettingPage,
          selectedIcon: Icons.settings_rounded,
          unselectedIcon: Icons.settings_outlined,
          page: DesktopSettingPage(
            key: const ValueKey(kTabLabelSettingPage),
            initialTabkey: initialPage,
          )));
    } catch (e) {
      debugPrintStack(label: '$e');
    }
  }

  static void onSelectHome() {
    try {
      final DesktopTabController tabController =
          Get.find<DesktopTabController>();
      tabController.jumpTo(0);
    } catch (e) {
      debugPrintStack(label: '$e');
    }
  }

  static void onToggleSetting(
      {SettingsTabKey initialPage = SettingsTabKey.general}) {
    if (bind.isDisableSettings()) {
      return;
    }
    try {
      final DesktopTabController tabController =
          Get.find<DesktopTabController>();
      final state = tabController.state.value;
      final isSettingsOpen = state.selected >= 0 &&
          state.selected < state.tabs.length &&
          state.tabs[state.selected].key == kTabLabelSettingPage;
      if (isSettingsOpen) {
        onSelectHome();
      } else {
        onAddSetting(initialPage: initialPage);
      }
    } catch (e) {
      debugPrintStack(label: '$e');
    }
  }
}

class _DesktopTabPageState extends State<DesktopTabPage> with WindowListener {
  final tabController = DesktopTabController(tabType: DesktopTabType.main);
  Timer? _macOSCheckRestoreTimer;
  int _macOSCheckRestoreCounter = 0;

  _DesktopTabPageState() {
    RemoteCountState.init();
    Get.put<DesktopTabController>(tabController);
    tabController.add(TabInfo(
        key: kTabLabelHomePage,
        label: kTabLabelHomePage,
        selectedIcon: Icons.desktop_mac_rounded,
        unselectedIcon: Icons.desktop_mac_outlined,
        closable: false,
        page: const DesktopHomePage(
          key: ValueKey(kTabLabelHomePage),
        )));
    if (bind.isIncomingOnly()) {
      tabController.onSelected = (key) {
        if (key == kTabLabelHomePage) {
          windowManager.setSize(getIncomingOnlyHomeSize());
          setResizable(false);
        } else {
          windowManager.setSize(getIncomingOnlySettingsSize());
          setResizable(true);
        }
      };
    }
  }

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    Future.delayed(const Duration(milliseconds: 500), () {
      if (!mounted) return;
      runZonedGuarded(() {
        windowManager.isMaximized().then((maximized) {
          if (!mounted) return;
          if (stateGlobal.isMaximized.value != maximized) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              setState(() => stateGlobal.setMaximized(maximized));
            });
          }
        }).catchError((_) {});
      }, (_, __) {});
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    _macOSCheckRestoreTimer?.cancel();
    if (Get.isRegistered<DesktopTabController>()) {
      Get.delete<DesktopTabController>();
    }
    super.dispose();
  }

  void _setMaximized(bool maximize) {
    stateGlobal.setMaximized(maximize);
    _saveFrame();
    if (mounted) {
      setState(() {});
    }
  }

  Future<void> _saveFrame({bool? flush}) async {
    try {
      await saveWindowPosition(WindowType.Main, flush: flush);
    } catch (e) {
      debugPrint('Error saving window position: $e');
    }
  }

  Future<bool> _isLinuxWindowClosed() async =>
      isLinux && !await windowManager.isPreventClose();

  @override
  void onWindowFocus() {
    stateGlobal.isFocused.value = true;
  }

  @override
  void onWindowBlur() {
    stateGlobal.isFocused.value = false;
  }

  @override
  void onWindowMinimize() {
    stateGlobal.setMinimized(true);
    if (!isLinux) {
      stateGlobal.setMaximized(false);
    }
    super.onWindowMinimize();
  }

  @override
  void onWindowMaximize() {
    stateGlobal.setMinimized(false);
    _setMaximized(true);
    super.onWindowMaximize();
  }

  @override
  void onWindowUnmaximize() {
    stateGlobal.setMinimized(false);
    _setMaximized(false);
    super.onWindowUnmaximize();
  }

  @override
  void onWindowMoved() {
    _saveFrame();
    super.onWindowMoved();
  }

  @override
  void onWindowResized() {
    _saveFrame();
    super.onWindowResized();
  }

  @override
  void onWindowClose() async {
    Future<void> mainWindowClose() async => await windowManager.hide();

    Future<void> macOSWindowClose(
      Future<bool> Function() checkFullscreen,
      Future<void> Function() closeFunc,
    ) async {
      _macOSCheckRestoreCounter = 0;
      _macOSCheckRestoreTimer?.cancel();
      _macOSCheckRestoreTimer =
          Timer.periodic(const Duration(milliseconds: 30), (timer) async {
        _macOSCheckRestoreCounter++;
        if (!await checkFullscreen() || _macOSCheckRestoreCounter >= 30) {
          _macOSCheckRestoreTimer?.cancel();
          _macOSCheckRestoreTimer = null;
          Timer(const Duration(milliseconds: 700), () async => await closeFunc());
        }
      });
    }

    if (await _isLinuxWindowClosed()) return;

    await _saveFrame(flush: true);

    if (rustDeskWinManager.getActiveWindows().contains(kMainWindowId)) {
      await rustDeskWinManager.unregisterActiveWindow(kMainWindowId);
    }
    if (await _isLinuxWindowClosed()) return;

    if (isMacOS && await windowManager.isFullScreen()) {
      await windowManager.setFullScreen(false);
      await macOSWindowClose(
        () async => await windowManager.isFullScreen(),
        mainWindowClose,
      );
    } else {
      await mainWindowClose();
    }
    super.onWindowClose();
  }

  Widget _buildIncomingOnlyShell() {
    return Obx(() {
      final state = tabController.state.value;
      final tabs = state.tabs;
      final pages = <Widget>[
        for (final tab in tabs) tab.page,
      ];
      final safeIndex =
          pages.isEmpty ? 0 : state.selected.clamp(0, pages.length - 1);
      return IndexedStack(
        index: safeIndex,
        children: pages.isEmpty
            ? const [DesktopHomePage(key: ValueKey(kTabLabelHomePage))]
            : pages,
      );
    });
  }

  Widget _buildNonMacWindowControls(BuildContext context) {
    final isIncomingHomePage = bind.isIncomingOnly() && isInHomePage();
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ActionIcon(
          message: 'Minimize',
          icon: IconFont.min,
          onTap: () => windowManager.minimize(),
          isClose: false,
        ),
        Obx(() => ActionIcon(
              message: stateGlobal.isMaximized.isTrue ? 'Restore' : 'Maximize',
              icon: stateGlobal.isMaximized.isTrue
                  ? IconFont.restore
                  : IconFont.max,
              onTap: isIncomingHomePage
                  ? null
                  : () {
                      toggleMaximize(true).then(
                        (maximize) => stateGlobal.setMaximized(maximize),
                      );
                    },
              isClose: false,
            )),
        ActionIcon(
          message: 'Close',
          icon: IconFont.close,
          onTap: () {
            Future.delayed(Duration.zero, () async {
              await windowManager.close();
            });
          },
          isClose: true,
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final isIncomingOnly = bind.isIncomingOnly();
    final content = isIncomingOnly
        ? _buildIncomingOnlyShell()
        : const DesktopHomePage(key: ValueKey(kTabLabelHomePage));

    final shellBody = (!isMacOS && !kUseCompatibleUiMode)
        ? Stack(
            children: [
              Positioned.fill(child: content),
              Positioned(
                top: 6,
                right: 8,
                child: _buildNonMacWindowControls(context),
              ),
            ],
          )
        : content;

    final tabWidget = Scaffold(
      backgroundColor: isMacOS ? Colors.transparent : tokens.workspaceFill,
      body: shellBody,
    );

    return isMacOS || kUseCompatibleUiMode
        ? tabWidget
        : Obx(
            () => DragToResizeArea(
              resizeEdgeSize: stateGlobal.resizeEdgeSize.value,
              enableResizeEdges: windowManagerEnableResizeEdges,
              child: tabWidget,
            ),
          );
  }
}
