import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/self_hosted_utils.dart';
import 'package:flutter_hbb/common/widgets/custom_password.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/connection_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:flutter_hbb/utils/multi_window_manager.dart';
import 'package:flutter_hbb/utils/platform_channel.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:window_manager/window_manager.dart';
import 'package:window_size/window_size.dart' as window_size;

class DesktopHomePage extends StatefulWidget {
  const DesktopHomePage({Key? key}) : super(key: key);

  @override
  State<DesktopHomePage> createState() => _DesktopHomePageState();
}

const borderColor = Color(0xFF2F65BA);

// Matches MainFlutterWindow.swift's native NSGlassEffectView frame pixel-for-pixel:
// standard window (> 320pt): NSRect(x: 10, y: 10, width: 268, height: H - 20), r = 20
// incomingOnly window (<= 320pt): bounds.insetBy(dx: 8, dy: 8), r = 20
const double _kFloatingSidebarWidth = 268.0;
const double _kFloatingSidebarInset = 10.0;
const double _kFloatingSidebarSlotWidth =
    _kFloatingSidebarWidth + _kFloatingSidebarInset;
const double _kFloatingSidebarRadius = 20.0;
const double _kIncomingSidebarInset = 8.0;

class _DesktopHomePageState extends State<DesktopHomePage>
    with AutomaticKeepAliveClientMixin, WidgetsBindingObserver {
  final _leftPaneScrollController = ScrollController();

  @override
  bool get wantKeepAlive => true;
  var systemError = '';
  StreamSubscription? _uniLinksSubscription;
  var svcStopped = false.obs;
  var watchIsCanScreenRecording = false;
  var watchIsProcessTrust = false;
  var watchIsInputMonitoring = false;
  var watchIsCanRecordAudio = false;
  Timer? _updateTimer;
  bool isCardClosed = false;
  bool _directServerEnabled = false;
  String _directAccessPort = '';
  String _localLanIp = '';
  DateTime _lastLanIpRefresh = DateTime.fromMillisecondsSinceEpoch(0);
  int _lanDirectRev = 0;
  int _lanDirectPendingWrites = 0;
  bool _obscurePassword = false;
  double _refreshPwdTurns = 0.0;

  final RxBool _block = false.obs;

  final GlobalKey _childKey = GlobalKey();

  bool _isSettingsSelected() {
    if (!Get.isRegistered<DesktopTabController>()) {
      return false;
    }
    final state = Get.find<DesktopTabController>().state.value;
    if (state.selected < 0 || state.selected >= state.tabs.length) {
      return false;
    }
    return state.tabs[state.selected].key == kTabLabelSettingPage;
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final tokens = MacGlassTokens.of(context);
    final isIncomingOnly = bind.isIncomingOnly();
    if (isIncomingOnly) {
      return _buildBlock(child: buildLeftPane(context));
    }
    return _buildBlock(
      child: Stack(
        children: [
          Positioned(
            top: 0,
            bottom: 0,
            left: 0,
            width: _kFloatingSidebarSlotWidth,
            child: IgnorePointer(
              child: CustomPaint(
                painter: _SidebarCanvasCutoutPainter(
                  color: tokens.workspaceFill,
                  inset: _kFloatingSidebarInset,
                  borderRadius: _kFloatingSidebarRadius,
                ),
              ),
            ),
          ),
          Positioned.fill(
            left: _kFloatingSidebarSlotWidth,
            child: buildRightPane(context),
          ),
          Positioned(
            top: 0,
            bottom: 0,
            left: 0,
            width: _kFloatingSidebarSlotWidth,
            child: buildLeftPane(context),
          ),
        ],
      ),
    );
  }

  Widget _buildBlock({required Widget child}) {
    return buildRemoteBlock(
        block: _block, mask: true, use: canBeBlocked, child: child);
  }

  Widget buildLeftPane(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final isIncomingOnly = bind.isIncomingOnly();
    final isOutgoingOnly = bind.isOutgoingOnly();
    final disableSettings = bind.isDisableSettings();

    final scrollChildren = <Widget>[
      if (!isOutgoingOnly) buildPresetPasswordWarning(),
      if (isOutgoingOnly) buildOutgoingOnlyTip(context),
      if (!isOutgoingOnly) buildCredentialsCard(context),
      if (!isOutgoingOnly) buildLanDirectBoard(context),
      FutureBuilder<Widget>(
        future: Future.value(Obx(() => buildHelpCards(svcStopped.value))),
        builder: (_, data) {
          if (data.hasData) {
            if (isIncomingOnly) {
              if (isInHomePage()) {
                Future.delayed(const Duration(milliseconds: 300), () {
                  _updateWindowSize();
                });
              }
            }
            return data.data!;
          } else {
            return const Offstage();
          }
        },
      ),
    ];
    if (isIncomingOnly) {
      scrollChildren.addAll([
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
          child: Container(height: 1, color: tokens.hairline),
        ),
        OnlineStatusWidget(
          onSvcStatusChanged: () {
            if (isInHomePage()) {
              Future.delayed(const Duration(milliseconds: 300), () {
                _updateWindowSize();
              });
            }
          },
        ).marginOnly(bottom: 6, right: 6)
      ]);
    }

    final headerArea = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Top draggable chrome inside the floating sidebar island: on macOS,
        // concentric traffic lights sit centered 18pt from the window top
        // (8pt below the floating sidebar top edge), so a 28px strip inside
        // the 10px-inset sidebar provides 38px total top breathing room and
        // guarantees zero collision with loadLogo().
        MacWindowDragRegion(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(height: isMacOS ? 28 : 10),
              if (bind.isCustomClient())
                Align(
                  alignment: Alignment.center,
                  child: loadPowered(context),
                ),
              Align(
                alignment:
                    isIncomingOnly ? Alignment.center : Alignment.centerLeft,
                child: loadLogo(),
              ),
            ],
          ),
        ),
        if (!isIncomingOnly && !disableSettings)
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 6),
            child: MacSidebarNavButton(
              icon: Icons.desktop_mac_outlined,
              label: selfHostedText('Remote Control', '远程控制'),
              staticAppearance: true,
              borderRadius: 12.0,
              onTap: DesktopTabPage.onSelectHome,
            ),
          )
        else
          const SizedBox(height: 8),
      ],
    );

    final footerArea = !disableSettings
        ? Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Container(height: 1, color: tokens.hairline),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                child: Obx(() {
                  final settingsOpen = _isSettingsSelected();
                  return MacSidebarNavButton(
                    icon: Icons.settings_outlined,
                    label:
                        isChineseLocale() ? '偏好设置' : translate('Settings'),
                    selected: settingsOpen,
                    borderRadius: 12.0,
                    onTap: DesktopTabPage.onToggleSetting,
                  );
                }),
              ),
            ],
          )
        : const SizedBox.shrink();

    if (isIncomingOnly) {
      return ChangeNotifierProvider.value(
        value: gFFI.serverModel,
        child: MacGlassSidebar(
          margin: const EdgeInsets.all(_kIncomingSidebarInset),
          borderRadius: _kFloatingSidebarRadius,
          floating: true,
          showRightBorder: false,
          child: SingleChildScrollView(
            controller: _leftPaneScrollController,
            child: Column(
              key: _childKey,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                headerArea,
                ...scrollChildren,
                footerArea,
              ],
            ),
          ),
        ),
      );
    }

    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: MacGlassSidebar(
        width: _kFloatingSidebarWidth,
        margin: const EdgeInsets.fromLTRB(
          _kFloatingSidebarInset,
          _kFloatingSidebarInset,
          0,
          _kFloatingSidebarInset,
        ),
        borderRadius: _kFloatingSidebarRadius,
        floating: true,
        showRightBorder: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            headerArea,
            Expanded(
              child: SingleChildScrollView(
                controller: _leftPaneScrollController,
                padding: const EdgeInsets.only(bottom: 10),
                child: Column(
                  key: _childKey,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: scrollChildren,
                ),
              ),
            ),
            footerArea,
          ],
        ),
      ),
    );
  }

  Widget buildRightPane(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    if (!Get.isRegistered<DesktopTabController>()) {
      return Container(
        color: tokens.workspaceFill,
        child: const ConnectionPage(key: ValueKey('desktop_connection_page')),
      );
    }
    final tabController = Get.find<DesktopTabController>();
    return Container(
      color: tokens.workspaceFill,
      child: Obx(() {
        final state = tabController.state.value;
        final settingsTab = state.tabs
            .firstWhereOrNull((t) => t.key == kTabLabelSettingPage);
        final isSettingsSelected = settingsTab != null &&
            state.selected >= 0 &&
            state.selected < state.tabs.length &&
            state.tabs[state.selected].key == kTabLabelSettingPage;
        return IndexedStack(
          index: isSettingsSelected ? 1 : 0,
          children: [
            const ConnectionPage(key: ValueKey('desktop_connection_page')),
            if (settingsTab != null) settingsTab.page,
          ],
        );
      }),
    );
  }

  Widget buildOutgoingOnlyTip(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    return LiquidSidebarSection(
      margin: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      padding: const EdgeInsets.all(12),
      borderRadius: 13.0,
      child: Text(
        translate('outgoing_only_desk_tip'),
        style: TextStyle(
          fontSize: 12.5,
          height: 1.5,
          color: tokens.inkSecondary,
        ),
      ),
    );
  }

  Widget buildCredentialsCard(BuildContext context) {
    return ChangeNotifierProvider.value(
      value: gFFI.serverModel,
      child: Consumer<ServerModel>(
        builder: (context, model, _) {
          return _buildCredentialsCardContent(context, model);
        },
      ),
    );
  }

  Widget _buildCredentialsCardContent(BuildContext context, ServerModel model) {
    final tokens = MacGlassTokens.of(context);
    final showOneTime = model.approveMode != 'click' &&
        model.verificationMethod != kUsePermanentPassword;

    void copyId() {
      if (model.serverId.text.trim().isEmpty) return;
      Clipboard.setData(ClipboardData(text: model.serverId.text));
      showToast(translate("Copied"));
    }

    void copyPassword() {
      if (showOneTime && model.serverPasswd.text.trim().isNotEmpty) {
        Clipboard.setData(ClipboardData(text: model.serverPasswd.text));
        showToast(translate("Copied"));
      }
    }

    return LiquidSidebarSection(
      margin: const EdgeInsets.fromLTRB(10, 4, 10, 10),
      padding: const EdgeInsets.fromLTRB(12, 11, 8, 11),
      borderRadius: 13.0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  selfHostedText('Device ID', '本机 ID'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: tokens.inkMuted,
                  ),
                ),
              ),
              MacIconButton(
                icon: Icons.copy_rounded,
                tooltip: translate('Copy'),
                size: 26,
                iconSize: 14.5,
                onPressed: copyId,
              ),
            ],
          ),
          GestureDetector(
            onDoubleTap: copyId,
            child: TextFormField(
              controller: model.serverId,
              readOnly: true,
              decoration: const InputDecoration(
                filled: false,
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: EdgeInsets.only(top: 2, bottom: 2, right: 4),
              ),
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                letterSpacing: 0.5,
                color: tokens.inkPrimary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ).workaroundFreezeLinuxMint(),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 10, bottom: 10, right: 4),
            child: Container(height: 1, color: tokens.hairline),
          ),
          Row(
            children: [
              Expanded(
                child: Text(
                  selfHostedText('Access Password', '访问密码'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: tokens.inkMuted,
                  ),
                ),
              ),
              if (showOneTime)
                MacIconButton(
                  icon: _obscurePassword
                      ? Icons.visibility_outlined
                      : Icons.visibility_off_outlined,
                  tooltip: _obscurePassword
                      ? selfHostedText('Show Password', '显示密码')
                      : selfHostedText('Hide Password', '隐藏密码'),
                  size: 26,
                  iconSize: 14.5,
                  onPressed: () {
                    setState(() => _obscurePassword = !_obscurePassword);
                  },
                ),
              if (showOneTime)
                MacIconButton(
                  icon: Icons.copy_rounded,
                  tooltip: translate('Copy'),
                  size: 26,
                  iconSize: 14.5,
                  onPressed: copyPassword,
                ),
              if (showOneTime)
                MacIconButton(
                  icon: Icons.refresh_rounded,
                  tooltip: translate('Refresh Password'),
                  size: 26,
                  iconSize: 15,
                  iconTurns: _refreshPwdTurns,
                  onPressed: () {
                    setState(() => _refreshPwdTurns += 1.0);
                    bind.mainUpdateTemporaryPassword();
                  },
                ),
              if (!bind.isDisableSettings())
                MacIconButton(
                  icon: Icons.edit_outlined,
                  tooltip: selfHostedText('Set Permanent Password', '设置固定密码'),
                  size: 26,
                  iconSize: 14.5,
                  onPressed: () =>
                      DesktopSettingPage.switch2page(SettingsTabKey.safety),
                ),
            ],
          ),
          GestureDetector(
            onDoubleTap: copyPassword,
            child: TextFormField(
              controller: model.serverPasswd,
              readOnly: true,
              obscureText: showOneTime && _obscurePassword,
              decoration: const InputDecoration(
                filled: false,
                isDense: true,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: EdgeInsets.only(top: 2, bottom: 2, right: 4),
              ),
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.7,
                color: tokens.inkPrimary,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ).workaroundFreezeLinuxMint(),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleLanDirect(bool nextValue) async {
    final prev = _directServerEnabled;
    final rev = ++_lanDirectRev;
    _lanDirectPendingWrites++;
    if (mounted) {
      setState(() {
        _directServerEnabled = nextValue;
      });
    }
    try {
      await bind.mainSetOption(
        key: kOptionDirectServer,
        value: bool2option(kOptionDirectServer, nextValue),
      );
    } catch (e) {
      if (mounted && rev == _lanDirectRev) {
        setState(() {
          _directServerEnabled = prev;
        });
      }
      debugPrint('Failed to toggle direct-server: $e');
      return;
    } finally {
      _lanDirectPendingWrites--;
    }
    if (mounted && rev == _lanDirectRev) {
      await _refreshLanDirectState(forceIpLookup: nextValue);
    }
  }

  Future<void> _editLanDirectPort() async {
    final updatedPort =
        await changeDirectAccessPort(_localLanIp, _directAccessPort);
    if (!mounted) return;
    if (updatedPort.trim() != _directAccessPort) {
      setState(() {
        _directAccessPort = updatedPort.trim();
      });
    }
    await _refreshLanDirectState();
  }

  Widget buildLanDirectBoard(BuildContext context) {
    final canManageDirect = !bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideSecuritySetting) != 'Y';
    final isDirectFixed = isOptionFixed(kOptionDirectServer);
    final isPortFixed = isOptionFixed(kOptionDirectAccessPort);
    return LanDirectQuickCard(
      enabled: _directServerEnabled,
      localIp: _localLanIp,
      port: _directAccessPort,
      canConfigure: canManageDirect && !isPortFixed,
      canQuickEnable: canManageDirect && !isDirectFixed,
      onToggleEnabled: _toggleLanDirect,
      onEditPort: _editLanDirectPort,
    );
  }

  Future<void> _refreshLanDirectState({bool forceIpLookup = false}) async {
    if (_lanDirectPendingWrites > 0) return;
    final rev = ++_lanDirectRev;
    final enabled = option2bool(
      kOptionDirectServer,
      await bind.mainGetOption(key: kOptionDirectServer),
    );
    final port = (await bind.mainGetOption(key: kOptionDirectAccessPort)).trim();
    final now = DateTime.now();
    var ip = _localLanIp;
    final shouldLookupIp = forceIpLookup ||
        (enabled &&
            (ip.isEmpty ||
                now.difference(_lastLanIpRefresh) >=
                    const Duration(seconds: 10)));
    if (shouldLookupIp) {
      ip = await resolveLocalLanIp();
    }
    if (!mounted || rev != _lanDirectRev) return;
    if (shouldLookupIp) _lastLanIpRefresh = now;
    if (enabled != _directServerEnabled ||
        port != _directAccessPort ||
        ip != _localLanIp) {
      setState(() {
        _directServerEnabled = enabled;
        _directAccessPort = port;
        _localLanIp = ip;
      });
    }
  }

  Widget buildHelpCards(bool isSvcStopped) {
    if (isWindows &&
        !bind.isDisableInstallation() &&
        bind.mainIsInstalled() &&
        !bind.isOutgoingOnly() &&
        !mainGetBoolOptionSync(kOptionStopService) &&
        !bind.mainIsInstalledDaemon(prompt: false)) {
      return buildInstallCard("", "install_daemon_tip", "Install", () async {
        await rustDeskWinManager.closeAllSubWindows();
        await start_service(true);
      });
    }
    if (systemError.isNotEmpty) {
      return buildInstallCard("", systemError, "", () {});
    }

    if (isWindows && !bind.isDisableInstallation()) {
      if (!bind.mainIsInstalled()) {
        return buildInstallCard(
            "", bind.isOutgoingOnly() ? "" : "install_tip", "Install",
            () async {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainGotoInstall();
        });
      } else if (bind.mainIsInstalledLowerVersion()) {
        return buildInstallCard(
            "Status", "Your installation is lower version.", "Click to upgrade",
            () async {
          await rustDeskWinManager.closeAllSubWindows();
          bind.mainUpdateMe();
        });
      }
    } else if (isMacOS) {
      final isOutgoingOnly = bind.isOutgoingOnly();
      if (!(isOutgoingOnly || bind.mainIsCanScreenRecording(prompt: false))) {
        return buildInstallCard("Permissions", "config_screen", "Configure",
            () async {
          bind.mainIsCanScreenRecording(prompt: true);
          // macOS shows the request prompt only once per app, so later
          // presses would do nothing without opening the settings pane.
          launchUrl(Uri.parse(
              'x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture'));
          watchIsCanScreenRecording = true;
        });
      } else if (!isOutgoingOnly && !bind.mainIsProcessTrusted(prompt: false)) {
        return buildInstallCard("Permissions", "config_acc", "Configure",
            () async {
          bind.mainIsProcessTrusted(prompt: true);
          watchIsProcessTrust = true;
        });
      } else if (!bind.mainIsCanInputMonitoring(prompt: false)) {
        return buildInstallCard("Permissions", "config_input", "Configure",
            () async {
          bind.mainIsCanInputMonitoring(prompt: true);
          watchIsInputMonitoring = true;
        });
      } else if (!isOutgoingOnly &&
          !isSvcStopped &&
          bind.mainIsInstalled() &&
          !bind.mainIsInstalledDaemon(prompt: false)) {
        return buildInstallCard("", "install_daemon_tip", "Install", () async {
          bind.mainIsInstalledDaemon(prompt: true);
        });
      }
    } else if (isLinux) {
      if (bind.isOutgoingOnly()) {
        return const SizedBox.shrink();
      }
      final linuxCards = <Widget>[];
      final drmSupported = bind.mainIsInstalled() &&
          bind.mainGetCommonSync(key: 'is-drm-capture-supported') == 'true';
      if (drmSupported && mainGetBoolOptionSync(kOptionAllowDrmCapture)) {
        // DRM capture reaches the session and the login screen: no warning.
      } else if (drmSupported &&
          !isOptionFixed(kOptionAllowDrmCapture) &&
          !bind.isDisableSettings()) {
        final currentIsWayland = bind.mainCurrentIsWayland();
        if (currentIsWayland || bind.mainIsLoginWayland()) {
          linuxCards.add(buildInstallCard(
              "Warning",
              currentIsWayland ? "wayland-drm-tip" : "login-wayland-drm-tip",
              "Enable", () async {
            await mainSetBoolOption(kOptionAllowDrmCapture, true);
            setState(() {});
          }, marginTop: linuxCards.isEmpty ? 6.0 : 8.0));
        }
      } else if (bind.mainCurrentIsWayland()) {
        linuxCards.add(buildInstallCard(
            "Warning", "wayland_experiment_tip", "", () async {},
            marginTop: linuxCards.isEmpty ? 6.0 : 8.0));
      } else if (bind.mainIsLoginWayland()) {
        linuxCards.add(buildInstallCard("Warning",
            "Login screen using Wayland is not supported", "", () async {},
            marginTop: linuxCards.isEmpty ? 6.0 : 8.0));
      }
      if (linuxCards.isNotEmpty) {
        return Column(
          children: linuxCards,
        );
      }
    }
    if (bind.isIncomingOnly()) {
      final quitButtonText =
          bind.mainGetBuildinOption(key: kOptionQuitButtonText).trim();
      return Align(
        alignment: Alignment.centerRight,
        child: OutlinedButton(
          onPressed: () {
            SystemNavigator.pop();
            if (isWindows) {
              exit(0);
            }
          },
          child:
              Text(quitButtonText.isEmpty ? translate('Quit') : quitButtonText),
        ),
      ).marginAll(14);
    }
    return const SizedBox.shrink();
  }

  Widget buildInstallCard(String title, String content, String btnText,
      GestureTapCallback onPressed,
      {double marginTop = 4.0,
      String? help,
      String? link,
      bool? closeButton,
      String? closeOption}) {
    if (bind.mainGetBuildinOption(key: kOptionHideHelpCards) == 'Y' &&
        content != 'install_daemon_tip') {
      return const SizedBox.shrink();
    }
    void closeCard() async {
      if (closeOption != null) {
        await bind.mainSetLocalOption(key: closeOption, value: 'N');
        if (bind.mainGetLocalOption(key: closeOption) == 'N') {
          setState(() {
            isCardClosed = true;
          });
        }
      } else {
        setState(() {
          isCardClosed = true;
        });
      }
    }

    final tokens = MacGlassTokens.of(context);
    final isWarningOrPermission =
        title == 'Permissions' || title == 'Warning' || systemError.isNotEmpty;

    return LiquidSidebarSection(
      margin: EdgeInsets.fromLTRB(
        10,
        marginTop,
        10,
        bind.isIncomingOnly() ? 10 : 12,
      ),
      padding: const EdgeInsets.all(12),
      borderRadius: 13.0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                isWarningOrPermission
                    ? Icons.shield_outlined
                    : Icons.info_outline_rounded,
                size: 15,
                color: tokens.inkSecondary,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  title.isNotEmpty
                      ? translate(title)
                      : selfHostedText('System Notice', '系统提示'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: tokens.inkPrimary,
                  ),
                ),
              ),
              if (closeButton == true)
                MacIconButton(
                  icon: Icons.close_rounded,
                  size: 22,
                  iconSize: 13,
                  onPressed: closeCard,
                ),
            ],
          ),
          if (content.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              translate(content),
              style: TextStyle(
                height: 1.45,
                color: tokens.inkSecondary,
                fontSize: 12,
              ),
            ),
          ],
          if (btnText.isNotEmpty) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              height: 30,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: tokens.recessedFill,
                  foregroundColor: tokens.inkPrimary,
                  elevation: 0,
                  shadowColor: Colors.transparent,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  side: BorderSide(color: tokens.hairlineStrong, width: 1),
                  shape: const StadiumBorder(),
                ),
                onPressed: onPressed,
                child: Text(
                  translate(btnText),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: tokens.inkPrimary,
                  ),
                ),
              ),
            ),
          ],
          if (help != null && link != null) ...[
            const SizedBox(height: 6),
            Center(
              child: InkWell(
                borderRadius: BorderRadius.circular(4),
                onTap: () async => await launchUrl(Uri.parse(link)),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  child: Text(
                    translate(help),
                    style: const TextStyle(
                      decoration: TextDecoration.underline,
                      color: MyTheme.accent,
                      fontSize: 11.5,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _updateTimer = periodic_immediate(const Duration(seconds: 1), () async {
      if (!mounted) return;
      await gFFI.serverModel.fetchID();
      if (!mounted) return;
      final error = await bind.mainGetError();
      if (!mounted) return;
      if (systemError != error) {
        systemError = error;
        setState(() {});
      }
      final v = await mainGetBoolOption(kOptionStopService);
      if (!mounted) return;
      if (v != svcStopped.value) {
        svcStopped.value = v;
        setState(() {});
      }
      if (!bind.isOutgoingOnly()) {
        await _refreshLanDirectState();
        if (!mounted) return;
      }
      if (watchIsCanScreenRecording) {
        if (bind.mainIsCanScreenRecording(prompt: false)) {
          watchIsCanScreenRecording = false;
          setState(() {});
        }
      }
      if (watchIsProcessTrust) {
        if (bind.mainIsProcessTrusted(prompt: false)) {
          watchIsProcessTrust = false;
          setState(() {});
        }
      }
      if (watchIsInputMonitoring) {
        if (bind.mainIsCanInputMonitoring(prompt: false)) {
          watchIsInputMonitoring = false;
          setState(() {});
        }
      }
      if (watchIsCanRecordAudio) {
        if (isMacOS) {
          Future.microtask(() async {
            if ((await osxCanRecordAudio() ==
                PermissionAuthorizeType.authorized)) {
              if (!mounted) return;
              watchIsCanRecordAudio = false;
              setState(() {});
            }
          });
        } else {
          watchIsCanRecordAudio = false;
          setState(() {});
        }
      }
    });
    Get.put<RxBool>(svcStopped, tag: 'stop-service');
    rustDeskWinManager.registerActiveWindowListener(onActiveWindowChanged);

    screenToMap(window_size.Screen screen) => {
          'frame': {
            'l': screen.frame.left,
            't': screen.frame.top,
            'r': screen.frame.right,
            'b': screen.frame.bottom,
          },
          'visibleFrame': {
            'l': screen.visibleFrame.left,
            't': screen.visibleFrame.top,
            'r': screen.visibleFrame.right,
            'b': screen.visibleFrame.bottom,
          },
          'scaleFactor': screen.scaleFactor,
        };

    bool isChattyMethod(String methodName) {
      switch (methodName) {
        case kWindowBumpMouse:
          return true;
      }

      return false;
    }

    rustDeskWinManager.setMethodHandler((call, fromWindowId) async {
      if (!isChattyMethod(call.method)) {
        debugPrint(
            "[Main] call ${call.method} with args ${call.arguments} from window $fromWindowId");
      }
      if (call.method == kWindowMainWindowOnTop) {
        windowOnTop(null);
      } else if (call.method == kWindowGetScreenList) {
        return jsonEncode(
            (await window_size.getScreenList()).map(screenToMap).toList());
      } else if (call.method == kWindowActionRebuild) {
        reloadCurrentWindow();
      } else if (call.method == kWindowEventShow) {
        await rustDeskWinManager.registerActiveWindow(call.arguments["id"]);
      } else if (call.method == kWindowEventHide) {
        await rustDeskWinManager.unregisterActiveWindow(call.arguments['id']);
      } else if (call.method == kWindowConnect) {
        await connectMainDesktop(
          call.arguments['id'],
          isFileTransfer: call.arguments['isFileTransfer'],
          isViewCamera: call.arguments['isViewCamera'],
          isTerminal: call.arguments['isTerminal'],
          isTcpTunneling: call.arguments['isTcpTunneling'],
          isRDP: call.arguments['isRDP'],
          password: call.arguments['password'],
          forceRelay: call.arguments['forceRelay'],
          connToken: call.arguments['connToken'],
          loginMethod: call.arguments['loginMethod'] ?? '',
        );
      } else if (call.method == kWindowBumpMouse) {
        return RdPlatformChannel.instance.bumpMouse(
            dx: call.arguments['dx'], dy: call.arguments['dy']);
      } else if (call.method == kWindowEventMoveTabToNewWindow) {
        final args = call.arguments.split(',');
        int? windowId;
        try {
          windowId = int.parse(args[0]);
        } catch (e) {
          debugPrint("Failed to parse window id '${call.arguments}': $e");
        }
        WindowType? windowType;
        try {
          windowType = WindowType.values.byName(args[3]);
        } catch (e) {
          debugPrint("Failed to parse window type '${call.arguments}': $e");
        }
        if (windowId != null && windowType != null) {
          await rustDeskWinManager.moveTabToNewWindow(
              windowId, args[1], args[2], windowType);
        }
      } else if (call.method == kWindowEventOpenMonitorSession) {
        final args = jsonDecode(call.arguments);
        final windowId = args['window_id'] as int;
        final peerId = args['peer_id'] as String;
        final display = args['display'] as int;
        final displayCount = args['display_count'] as int;
        final windowType = args['window_type'] as int;
        final screenRect = parseParamScreenRect(args);
        await rustDeskWinManager.openMonitorSession(
            windowId, peerId, display, displayCount, screenRect, windowType);
      } else if (call.method == kWindowEventRemoteWindowCoords) {
        final windowId = int.tryParse(call.arguments);
        if (windowId != null) {
          return jsonEncode(
              await rustDeskWinManager.getOtherRemoteWindowCoords(windowId));
        }
      }
    });
    _uniLinksSubscription = listenUniLinks();

    if (bind.isIncomingOnly()) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _updateWindowSize();
      });
    }
    WidgetsBinding.instance.addObserver(this);
  }

  void _updateWindowSize() {
    RenderObject? renderObject = _childKey.currentContext?.findRenderObject();
    if (renderObject == null) {
      return;
    }
    if (renderObject is RenderBox) {
      final size = Size(
        280.0,
        renderObject.size.height + _kIncomingSidebarInset * 2,
      );
      if (size != imcomingOnlyHomeSize) {
        imcomingOnlyHomeSize = size;
        windowManager.setSize(getIncomingOnlyHomeSize());
      }
    }
  }

  @override
  void dispose() {
    _leftPaneScrollController.dispose();
    _uniLinksSubscription?.cancel();
    if (Get.isRegistered<RxBool>(tag: 'stop-service')) {
      Get.delete<RxBool>(tag: 'stop-service');
    }
    _updateTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (state == AppLifecycleState.resumed) {
      shouldBeBlocked(_block, canBeBlocked);
    }
  }
}

class LanDirectQuickCard extends StatelessWidget {
  final bool enabled;
  final String localIp;
  final String port;
  final String? endpoint;
  final bool canConfigure;
  final bool canQuickEnable;
  final VoidCallback? onEnable;
  final VoidCallback? onConfigure;
  final ValueChanged<bool>? onToggleEnabled;
  final VoidCallback? onEditPort;
  final void Function(String endpoint)? onCopied;
  final String? appLang;

  const LanDirectQuickCard({
    super.key,
    required this.enabled,
    this.localIp = '',
    this.port = '',
    this.endpoint,
    this.canConfigure = true,
    this.canQuickEnable = true,
    this.onEnable,
    this.onConfigure,
    this.onToggleEnabled,
    this.onEditPort,
    this.onCopied,
    this.appLang,
  });

  String _text(String en, String zh) =>
      selfHostedText(en, zh, appLang: appLang);

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final effectivePort =
        port.trim().isEmpty ? kDefaultDirectAccessPort : port.trim();
    final explicitEndpoint = endpoint?.trim() ?? '';
    final resolvedEndpoint = explicitEndpoint.isNotEmpty
        ? explicitEndpoint
        : formatDirectEndpoint(localIp, effectivePort);
    final displayEndpoint =
        resolvedEndpoint.isNotEmpty ? resolvedEndpoint : ':$effectivePort';

    void copyEndpoint() {
      if (!enabled || resolvedEndpoint.isEmpty) return;
      if (onCopied != null) {
        onCopied!(resolvedEndpoint);
      } else {
        Clipboard.setData(ClipboardData(text: resolvedEndpoint));
        showToast(translate('Copied'));
      }
    }

    final bool canToggleSwitch =
        canQuickEnable && (onToggleEnabled != null || (!enabled && onEnable != null));
    final bool showLegacyEnableButton =
        !enabled && canQuickEnable && onEnable != null && onToggleEnabled == null;

    return LiquidSidebarSection(
      margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
      padding: const EdgeInsets.fromLTRB(12, 11, 8, 11),
      borderRadius: 13.0,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              MacStatusDot(
                color: enabled
                    ? kColorStatusReady
                    : tokens.inkMuted.withOpacity(0.5),
                size: 7.0,
              ),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  _text('LAN Direct', '局域网直连'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: enabled ? tokens.inkPrimary : tokens.inkSecondary,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: MacInlineSwitch(
                  value: enabled,
                  enabled: canToggleSwitch,
                  tooltip: enabled
                      ? _text('Disable LAN Direct', '关闭局域网直连')
                      : _text('Enable LAN Direct', '开启局域网直连'),
                  onChanged: canToggleSwitch
                      ? (next) {
                          if (onToggleEnabled != null) {
                            onToggleEnabled!(next);
                          } else if (next) {
                            onEnable?.call();
                          }
                        }
                      : null,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (enabled)
            Row(
              children: [
                Expanded(
                  child: GestureDetector(
                    onDoubleTap: copyEndpoint,
                    child: Tooltip(
                      message: resolvedEndpoint.isNotEmpty
                          ? _text('Double-click or copy to connect via LAN IP',
                              '双击或复制以使用局域网 IP 直连')
                          : _text('Local LAN IP unavailable', '未检测到局域网 IP'),
                      child: SelectableText(
                        displayEndpoint,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: tokens.inkPrimary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                ),
                if (resolvedEndpoint.isNotEmpty)
                  MacIconButton(
                    icon: Icons.copy_rounded,
                    tooltip: _text('Copy IP:Port', '复制 IP:端口'),
                    size: 26,
                    iconSize: 14.5,
                    onPressed: copyEndpoint,
                  ),
                if (canConfigure && onEditPort != null)
                  MacIconButton(
                    icon: Icons.edit_outlined,
                    tooltip: _text('Edit Port', '修改端口'),
                    size: 26,
                    iconSize: 14.5,
                    onPressed: onEditPort,
                  ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: Text(
                    _text('Direct IP access disabled', '未开启 IP 直接访问'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: tokens.inkSecondary,
                    ),
                  ),
                ),
                if (showLegacyEnableButton)
                  InkWell(
                    borderRadius: BorderRadius.circular(6),
                    onTap: onEnable,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 2),
                      child: Text(
                        _text('Enable', '开启'),
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: MyTheme.accent,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }
}

class _SidebarCanvasCutoutPainter extends CustomPainter {
  const _SidebarCanvasCutoutPainter({
    required this.color,
    required this.inset,
    required this.borderRadius,
  });

  final Color color;
  final double inset;
  final double borderRadius;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final paint = Paint()..color = color;
    final islandWidth = (size.width - inset).clamp(0.0, size.width);
    final islandHeight = (size.height - inset * 2).clamp(0.0, size.height);
    if (islandWidth <= 0 || islandHeight <= 0) {
      canvas.drawRect(Offset.zero & size, paint);
      return;
    }
    final islandRect = Rect.fromLTWH(inset, inset, islandWidth, islandHeight);
    final cutoutPath = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(Offset.zero & size)
      ..addPath(
        liquidSquircle(borderRadius).getOuterPath(islandRect),
        Offset.zero,
      );
    canvas.drawPath(cutoutPath, paint);
  }

  @override
  bool shouldRepaint(covariant _SidebarCanvasCutoutPainter oldDelegate) {
    return oldDelegate.color != color ||
        oldDelegate.inset != inset ||
        oldDelegate.borderRadius != borderRadius;
  }
}

void setPasswordDialog({VoidCallback? notEmptyCallback}) async {
  final p0 = TextEditingController(text: "");
  final p1 = TextEditingController(text: "");
  var errMsg0 = "";
  var errMsg1 = "";
  final localPasswordSet =
      (await bind.mainGetCommon(key: "local-permanent-password-set")) == "true";
  final permanentPasswordSet =
      (await bind.mainGetCommon(key: "permanent-password-set")) == "true";
  final presetPassword = permanentPasswordSet && !localPasswordSet;
  var canSubmit = false;
  final RxString rxPass = "".obs;
  final rules = [
    DigitValidationRule(),
    UppercaseValidationRule(),
    LowercaseValidationRule(),
    // SpecialCharacterValidationRule(),
    MinCharactersValidationRule(8),
  ];
  final maxLength = bind.mainMaxEncryptLen();
  final statusTip = localPasswordSet
      ? translate('password-hidden-tip')
      : (presetPassword ? translate('preset-password-in-use-tip') : '');
  final showStatusTipOnMobile =
      statusTip.isNotEmpty && !isDesktop && !isWebDesktop;

  gFFI.dialogManager.show((setState, close, context) {
    updateCanSubmit() {
      canSubmit = p0.text.trim().isNotEmpty || p1.text.trim().isNotEmpty;
    }

    submit() async {
      if (!canSubmit) {
        return;
      }
      setState(() {
        errMsg0 = "";
        errMsg1 = "";
      });
      final pass = p0.text.trim();
      if (pass.isNotEmpty) {
        final Iterable violations = rules.where((r) => !r.validate(pass));
        if (violations.isNotEmpty) {
          setState(() {
            errMsg0 =
                '${translate('Prompt')}: ${violations.map((r) => r.name).join(', ')}';
          });
          return;
        }
      }
      if (p1.text.trim() != pass) {
        setState(() {
          errMsg1 =
              '${translate('Prompt')}: ${translate("The confirmation is not identical.")}';
        });
        return;
      }
      final ok = await bind.mainSetPermanentPasswordWithResult(password: pass);
      if (!ok) {
        setState(() {
          errMsg0 = '${translate('Prompt')}: ${translate("Failed")}';
        });
        return;
      }
      if (pass.isNotEmpty) {
        notEmptyCallback?.call();
      }
      close();
    }

    return CustomAlertDialog(
      title: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.key, color: MyTheme.accent),
          Text(translate("Set Password")).paddingOnly(left: 10),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 500),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 6.0,
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    obscureText: true,
                    decoration: InputDecoration(
                        labelText: translate('Password'),
                        errorText: errMsg0.isNotEmpty ? errMsg0 : null),
                    controller: p0,
                    autofocus: true,
                    onChanged: (value) {
                      rxPass.value = value.trim();
                      setState(() {
                        errMsg0 = '';
                        updateCanSubmit();
                      });
                    },
                    maxLength: maxLength,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ),
            Row(
              children: [
                Expanded(child: PasswordStrengthIndicator(password: rxPass)),
              ],
            ).marginOnly(top: 2, bottom: showStatusTipOnMobile ? 2 : 8),
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 8.0,
            ),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    obscureText: true,
                    decoration: InputDecoration(
                        labelText: translate('Confirmation'),
                        errorText: errMsg1.isNotEmpty ? errMsg1 : null),
                    controller: p1,
                    onChanged: (value) {
                      setState(() {
                        errMsg1 = '';
                        updateCanSubmit();
                      });
                    },
                    maxLength: maxLength,
                  ).workaroundFreezeLinuxMint(),
                ),
              ],
            ),
            if (statusTip.isNotEmpty)
              Row(
                children: [
                  const Icon(Icons.info, color: Colors.amber, size: 18)
                      .marginOnly(right: 6),
                  Expanded(
                      child: Text(
                    statusTip,
                    style: const TextStyle(fontSize: 13, height: 1.1),
                  ))
                ],
              ).marginOnly(top: 6, bottom: 2),
            SizedBox(
              height: showStatusTipOnMobile ? 0.0 : 8.0,
            ),
            Obx(() => Wrap(
                  runSpacing: showStatusTipOnMobile ? 2.0 : 8.0,
                  spacing: 4,
                  children: rules.map((e) {
                    var checked = e.validate(rxPass.value.trim());
                    return Chip(
                        label: Text(
                          e.name,
                          style: TextStyle(
                              color: checked
                                  ? const Color(0xFF0A9471)
                                  : const Color.fromARGB(255, 198, 86, 157)),
                        ),
                        backgroundColor: checked
                            ? const Color(0xFFD0F7ED)
                            : const Color.fromARGB(255, 247, 205, 232));
                  }).toList(),
                ))
          ],
        ),
      ),
      actions: (() {
        final cancelButton = dialogButton(
          "Cancel",
          icon: const Icon(Icons.close_rounded),
          onPressed: close,
          isOutline: true,
        );
        final removeButton = dialogButton(
          "Remove",
          icon: const Icon(Icons.delete_outline_rounded),
          onPressed: () async {
            setState(() {
              errMsg0 = "";
              errMsg1 = "";
            });
            final ok =
                await bind.mainSetPermanentPasswordWithResult(password: "");
            if (!ok) {
              setState(() {
                errMsg0 = '${translate('Prompt')}: ${translate("Failed")}';
              });
              return;
            }
            close();
          },
          buttonStyle: const ButtonStyle(
              backgroundColor: MaterialStatePropertyAll(Colors.red)),
        );
        final okButton = dialogButton(
          "OK",
          icon: const Icon(Icons.done_rounded),
          onPressed: canSubmit ? submit : null,
        );
        if (!isDesktop && !isWebDesktop && localPasswordSet) {
          return [
            Align(
              alignment: Alignment.centerRight,
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerRight,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    cancelButton,
                    const SizedBox(width: 4),
                    removeButton,
                    const SizedBox(width: 4),
                    okButton,
                  ],
                ),
              ),
            ),
          ];
        }
        return [
          cancelButton,
          if (localPasswordSet) removeButton,
          okButton,
        ];
      })(),
      onSubmit: canSubmit ? submit : null,
      onCancel: close,
    );
  });
}
