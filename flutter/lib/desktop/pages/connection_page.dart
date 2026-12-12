// main window right pane

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/self_hosted_utils.dart';
import 'package:flutter_hbb/common/widgets/connection_page_title.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/desktop/widgets/popup_menu.dart';
import 'package:flutter_hbb/mobile/widgets/dialog.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';
import 'package:flutter_hbb/models/peer_model.dart';

import '../../common.dart';
import '../../common/formatter/id_formatter.dart';
import '../../common/widgets/peer_tab_page.dart';
import '../../common/widgets/autocomplete.dart';
import '../../models/platform_model.dart';
import '../../desktop/widgets/material_mod_popup_menu.dart' as mod_menu;

class OnlineStatusWidget extends StatefulWidget {
  const OnlineStatusWidget({
    Key? key,
    this.onSvcStatusChanged,
    this.onConfigureServer,
    this.enablePolling = true,
    this.idServerConfiguredOverride,
  }) : super(key: key);

  final VoidCallback? onSvcStatusChanged;
  final VoidCallback? onConfigureServer;
  final bool enablePolling;
  final bool? idServerConfiguredOverride;

  @override
  State<OnlineStatusWidget> createState() => _OnlineStatusWidgetState();
}

/// State for the connection page footer status bar.
class _OnlineStatusWidgetState extends State<OnlineStatusWidget> {
  final _svcStopped = Get.find<RxBool>(tag: 'stop-service');
  final RxBool _idServerConfigured = false.obs;
  Timer? _updateTimer;
  bool _hasStatusUpdate = false;

  double get em => 12.5;
  double? get height => bind.isIncomingOnly() ? null : 42.0;

  void onOpenServerSettings() {
    if (widget.onConfigureServer != null) {
      widget.onConfigureServer!();
      return;
    }
    final hideServer =
        bind.mainGetBuildinOption(key: kOptionHideServerSetting) == 'Y';
    if (!hideServer && !bind.mainIsInstalled()) {
      showServerSettings(gFFI.dialogManager, (_) {
        if (mounted) updateStatus();
      });
    } else {
      DesktopSettingPage.switch2page(SettingsTabKey.network);
    }
  }

  @override
  void initState() {
    super.initState();
    _idServerConfigured.value =
        widget.idServerConfiguredOverride ?? isIdServerConfiguredSync();
    if (widget.enablePolling) {
      _updateTimer = periodic_immediate(const Duration(seconds: 1), () async {
        updateStatus();
      });
    }
  }

  @override
  void didUpdateWidget(covariant OnlineStatusWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.idServerConfiguredOverride != null &&
        widget.idServerConfiguredOverride != _idServerConfigured.value) {
      _idServerConfigured.value = widget.idServerConfiguredOverride!;
    }
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  Color _dotColor(ServerOnlineState state) {
    switch (state) {
      case ServerOnlineState.serviceStopped:
      case ServerOnlineState.connecting:
        return kColorWarn;
      case ServerOnlineState.unconfigured:
        return kColorStatusNeutral;
      case ServerOnlineState.ready:
        return kColorStatusReady;
      case ServerOnlineState.error:
        return kColorStatusError;
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final isIncomingOnly = bind.isIncomingOnly();
    final canOpenNetworkSettings = !isIncomingOnly &&
        !bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideNetworkSetting) != 'Y';

    Widget startServiceWidget() => Offstage(
          offstage: !_svcStopped.value,
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: () async {
              await start_service(true);
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              child: Text(
                translate("Start service"),
                style: TextStyle(
                  decoration: TextDecoration.underline,
                  fontSize: em,
                  fontWeight: FontWeight.w500,
                  color: MyTheme.accent,
                ),
              ),
            ),
          ).marginOnly(left: 8),
        );

    Widget setupServerWidget(ServerOnlineState onlineState) {
      final isUnconfigured = onlineState == ServerOnlineState.unconfigured;
      final fgColor = isUnconfigured ? MyTheme.accent : tokens.inkSecondary;

      return Tooltip(
        message: translate('ID/Relay Server'),
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(999),
            hoverColor: tokens.hoverFill,
            onTap: onOpenServerSettings,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Text(
                isUnconfigured
                    ? selfHostedText('Configure Server', '配置服务器')
                    : translate('ID/Relay Server'),
                style: TextStyle(
                  fontSize: 12,
                  color: fgColor,
                  fontWeight: FontWeight.w500,
                  height: 1.15,
                ),
              ),
            ),
          ),
        ),
      );
    }

    Widget basicWidget() {
      final onlineState = resolveServerOnlineState(
        serviceStopped: _svcStopped.value,
        idServerConfigured: _idServerConfigured.value,
        svcStatus: stateGlobal.svcStatus.value,
      );
      return Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          MacStatusDot(
            size: 7.5,
            color: _dotColor(onlineState),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: SizedBox(
                    width: isIncomingOnly ? 226 : null,
                    child: _buildConnStatusMsg(
                      tokens,
                      isIncomingOnly,
                      onlineState,
                      canOpenNetworkSettings,
                    ),
                  ),
                ),
                if (!isIncomingOnly) startServiceWidget(),
              ],
            ),
          ),
          if (canOpenNetworkSettings) ...[
            const SizedBox(width: 10),
            setupServerWidget(onlineState),
          ],
        ],
      );
    }

    return Container(
      height: height,
      padding: isIncomingOnly
          ? const EdgeInsets.symmetric(horizontal: 12, vertical: 6)
          : const EdgeInsets.symmetric(horizontal: 22),
      decoration: BoxDecoration(
        color: isIncomingOnly ? Colors.transparent : tokens.workspaceFill,
        border: isIncomingOnly
            ? null
            : Border(
                top: BorderSide(color: tokens.hairline, width: 1),
              ),
      ),
      child: Obx(() => isIncomingOnly
          ? Column(
              children: [
                basicWidget(),
                Align(
                  alignment: Alignment.centerLeft,
                  child: startServiceWidget(),
                ).marginOnly(top: 2.0, left: 10.0),
              ],
            )
          : basicWidget()),
    );
  }

  Widget _buildConnStatusMsg(
    MacGlassTokens tokens,
    bool isIncomingOnly,
    ServerOnlineState onlineState,
    bool canOpenNetworkSettings,
  ) {
    final String label;
    switch (onlineState) {
      case ServerOnlineState.serviceStopped:
        label = translate("Service is not running");
        break;
      case ServerOnlineState.unconfigured:
        label = selfHostedText(
          'ID Server not configured (LAN Direct available)',
          '未配置 ID 服务器（可使用局域网直连）',
        );
        break;
      case ServerOnlineState.connecting:
        label = translate("connecting_status");
        break;
      case ServerOnlineState.ready:
        label = translate('Ready');
        break;
      case ServerOnlineState.error:
        label = translate("not_ready_status");
        break;
    }

    final Color textColor;
    switch (onlineState) {
      case ServerOnlineState.error:
        textColor = kColorStatusError;
        break;
      case ServerOnlineState.ready:
        textColor = tokens.inkPrimary;
        break;
      case ServerOnlineState.serviceStopped:
      case ServerOnlineState.connecting:
      case ServerOnlineState.unconfigured:
        textColor = tokens.inkSecondary;
        break;
    }

    final textWidget = Text(
      label,
      overflow: isIncomingOnly ? null : TextOverflow.ellipsis,
      maxLines: isIncomingOnly ? null : 1,
      style: TextStyle(
        fontSize: em,
        fontWeight: FontWeight.w500,
        color: textColor,
        height: 1.2,
      ),
    );

    if (onlineState == ServerOnlineState.unconfigured &&
        canOpenNetworkSettings) {
      return InkWell(
        borderRadius: BorderRadius.circular(999),
        hoverColor: tokens.hoverFill,
        onTap: onOpenServerSettings,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          child: textWidget,
        ),
      );
    }
    return textWidget;
  }

  updateStatus() async {
    final prevStatus = stateGlobal.svcStatus.value;
    final prevConfigured = _idServerConfigured.value;
    if (widget.idServerConfiguredOverride == null) {
      final configured = await isIdServerConfiguredAsync();
      if (!mounted) return;
      _idServerConfigured.value = configured;
    }
    try {
      final raw = await bind.mainGetConnectStatus();
      if (!mounted) return;
      if (raw.trim().isNotEmpty) {
        final status = jsonDecode(raw) as Map<String, dynamic>;
        final statusNum = status['status_num'] as int? ?? -1;
        if (statusNum == 0) {
          stateGlobal.svcStatus.value = SvcStatus.connecting;
        } else if (statusNum == -1) {
          stateGlobal.svcStatus.value = SvcStatus.notReady;
        } else if (statusNum == 1) {
          stateGlobal.svcStatus.value = SvcStatus.ready;
        } else {
          stateGlobal.svcStatus.value = SvcStatus.notReady;
        }
        final connCount = status['video_conn_count'];
        if (connCount is int) {
          stateGlobal.videoConnCount.value = connCount;
        }
      }
    } catch (_) {}
    if (!_hasStatusUpdate ||
        prevStatus != stateGlobal.svcStatus.value ||
        prevConfigured != _idServerConfigured.value) {
      _hasStatusUpdate = true;
      widget.onSvcStatusChanged?.call();
    }
  }
}

/// Connection page for connecting to a remote peer.
class ConnectionPage extends StatefulWidget {
  const ConnectionPage({Key? key}) : super(key: key);

  @override
  State<ConnectionPage> createState() => _ConnectionPageState();
}

/// State for the connection page.
class _ConnectionPageState extends State<ConnectionPage>
    with SingleTickerProviderStateMixin, WindowListener {
  /// Controller for the id input bar.
  final _idController = IDTextEditingController();

  final RxBool _idInputFocused = false.obs;
  final RxBool _idEmpty = true.obs;
  final RxBool _isDirectIpInput = false.obs;
  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  void _onIdChanged() {
    final trimmed = _idController.text.trim();
    _idEmpty.value = trimmed.isEmpty;
    _isDirectIpInput.value = isDirectIpAddress(_idController.id);
  }

  String selectedConnectionType = 'Connect';

  bool isWindowMinimized = false;

  final AllPeersLoader _allPeersLoader = AllPeersLoader();

  // https://github.com/flutter/flutter/issues/157244
  Iterable<Peer> _autocompleteOpts = [];

  final _menuOpen = false.obs;

  @override
  void initState() {
    super.initState();
    _allPeersLoader.init(setState);
    _idFocusNode.addListener(onFocusChanged);
    _idEmpty.value = _idController.text.trim().isEmpty;
    _idController.addListener(_onIdChanged);
    if (_idController.text.isEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final lastRemoteId = await bind.mainGetLastRemoteId();
        if (lastRemoteId != _idController.id) {
          setState(() {
            _idController.id = lastRemoteId;
          });
        }
      });
    }
    Get.put<TextEditingController>(_idEditingController);
    Get.put<IDTextEditingController>(_idController);
    windowManager.addListener(this);
  }

  @override
  void dispose() {
    _idController.removeListener(_onIdChanged);
    _idController.dispose();
    windowManager.removeListener(this);
    _allPeersLoader.clear();
    _idFocusNode.removeListener(onFocusChanged);
    _idFocusNode.dispose();
    _idEditingController.dispose();
    if (Get.isRegistered<IDTextEditingController>()) {
      Get.delete<IDTextEditingController>();
    }
    if (Get.isRegistered<TextEditingController>()) {
      Get.delete<TextEditingController>();
    }
    super.dispose();
  }

  @override
  void onWindowEvent(String eventName) {
    super.onWindowEvent(eventName);
    if (eventName == 'minimize') {
      isWindowMinimized = true;
    } else if (eventName == 'maximize' || eventName == 'restore') {
      if (isWindowMinimized && isWindows) {
        // windows can't update when minimized.
        Get.forceAppUpdate();
      }
      isWindowMinimized = false;
    }
  }

  @override
  void onWindowEnterFullScreen() {
    // Remove edge border by setting the value to zero.
    stateGlobal.resizeEdgeSize.value = 0;
  }

  @override
  void onWindowLeaveFullScreen() {
    // Restore edge border to default edge size.
    stateGlobal.resizeEdgeSize.value = stateGlobal.isMaximized.isTrue
        ? kMaximizeEdgeSize
        : windowResizeEdgeSize;
  }

  @override
  void onWindowClose() {
    super.onWindowClose();
    bind.mainOnMainWindowClose();
  }

  void onFocusChanged() {
    _idInputFocused.value = _idFocusNode.hasFocus;
    if (_idFocusNode.hasFocus) {
      if (_allPeersLoader.needLoad) {
        _allPeersLoader.getAllPeers();
      }

      final textLength = _idEditingController.value.text.length;
      // Select all to facilitate removing text, just following the behavior of address input of chrome.
      _idEditingController.selection =
          TextSelection(baseOffset: 0, extentOffset: textLength);
    }
  }

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final isOutgoingOnly = bind.isOutgoingOnly();
    return Container(
      color: tokens.workspaceFill,
      child: Column(
        children: [
          const MacWindowDragRegion(
            child: SizedBox(height: 20, width: double.infinity),
          ),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 22),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildRemoteIDTextField(context),
                  const SizedBox(height: 18),
                  const Expanded(child: PeerTabPage()),
                ],
              ),
            ),
          ),
          if (!isOutgoingOnly) const OnlineStatusWidget(),
        ],
      ),
    );
  }

  /// Callback for the connect button.
  /// Connects to the selected peer.
  void onConnect(
      {bool isFileTransfer = false,
      bool isViewCamera = false,
      bool isTerminal = false,
      bool isTcpTunneling = false}) {
    var id = _idController.id;
    connect(context, id,
        isFileTransfer: isFileTransfer,
        isViewCamera: isViewCamera,
        isTerminal: isTerminal,
        isTcpTunneling: isTcpTunneling);
  }

  MenuEntrySubMenu<String> _requestApprovalMenu(BuildContext context) {
    MenuEntryButton<String> action(String title,
            {bool isFileTransfer = false,
            bool isViewCamera = false,
            bool isTerminal = false,
            bool isTcpTunneling = false}) =>
        MenuEntryButton<String>(
          childBuilder: (style) => Text(translate(title), style: style),
          proc: () => connect(context, _idController.id,
              loginMethod: 'request-approval',
              isFileTransfer: isFileTransfer,
              isViewCamera: isViewCamera,
              isTerminal: isTerminal,
              isTcpTunneling: isTcpTunneling),
          padding: EdgeInsets.symmetric(horizontal: kDesktopMenuPadding.left),
          dismissOnClicked: true,
        );

    return MenuEntrySubMenu<String>(
      text: translate('Request approval'),
      dismissParentOnCanceled: true,
      padding: EdgeInsets.symmetric(horizontal: kDesktopMenuPadding.left),
      arrowScale: MenuConfig.iconScale,
      entries: [
        action('Connect'),
        action('Transfer file', isFileTransfer: true),
        action('View camera', isViewCamera: true),
        action('${translate('Terminal')} (beta)', isTerminal: true),
        if (isDesktop) action('TCP tunneling', isTcpTunneling: true),
      ],
    );
  }

  Future<void> _showQuickConnectMenu(
    BuildContext buttonContext,
    Offset? tapPosition,
  ) async {
    _menuOpen.value = true;
    Offset position;
    if (tapPosition != null) {
      position = tapPosition;
    } else {
      final renderBox = buttonContext.findRenderObject() as RenderBox?;
      position = renderBox != null
          ? renderBox.localToGlobal(Offset(0, renderBox.size.height + 4))
          : Offset.zero;
    }
    final x = position.dx;
    final y = position.dy;
    try {
      await mod_menu.showMenu(
        context: buttonContext,
        position: RelativeRect.fromLTRB(x, y, x, y),
        items: [
          ('Transfer file', () => onConnect(isFileTransfer: true)),
          ('View camera', () => onConnect(isViewCamera: true)),
          ('${translate('Terminal')} (beta)', () => onConnect(isTerminal: true)),
          // `connect` routes this through the desktop path only; the peer card
          // gates it the same way.
          if (isDesktop)
            ('TCP tunneling', () => onConnect(isTcpTunneling: true)),
        ]
            .map<MenuEntryBase<String>>((e) => MenuEntryButton<String>(
                  childBuilder: (TextStyle? style) => Text(
                    translate(e.$1),
                    style: style,
                  ),
                  proc: () => e.$2(),
                  padding: EdgeInsets.symmetric(
                    horizontal: kDesktopMenuPadding.left,
                  ),
                  dismissOnClicked: true,
                ))
            .followedBy([
              MenuEntryDivider<String>(),
              _requestApprovalMenu(buttonContext),
            ])
            .map((e) => e.build(
                buttonContext,
                const MenuConfig(
                    commonColor: CustomPopupMenuTheme.commonColor,
                    height: CustomPopupMenuTheme.height,
                    dividerHeight: CustomPopupMenuTheme.dividerHeight)))
            .expand((i) => i)
            .toList(),
        elevation: 8,
      );
    } finally {
      _menuOpen.value = false;
    }
  }

  /// Floating Apple Liquid Glass command dock for remote ID / LAN IP connections.
  Widget _buildRemoteIDTextField(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final disableMotion =
        MediaQuery.maybeOf(context)?.disableAnimations == true;
    final inputFill = reduceTransparency
        ? tokens.recessedFill
        : (tokens.isDark
            ? const Color(0xCC12151E)
            : const Color(0xE0F1F4F9));
    final moreBg = reduceTransparency
        ? tokens.recessedFill
        : (tokens.isDark
            ? const Color(0x99161A25)
            : const Color(0xCCF1F4F9));

    return Align(
      alignment: Alignment.centerLeft,
      child: LiquidGlassBar(
        borderRadius: 22,
        maxWidth: 820,
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MacWindowDragRegion(
              child: Row(
                children: [
                  Flexible(child: getConnectionPageTitle(context, false)),
                ],
              ),
            ),
            const SizedBox(height: 12),
            LayoutBuilder(
              builder: (context, dockConstraints) {
                final compactDock = dockConstraints.maxWidth < 340;
                final inputField = LayoutBuilder(
                  builder: (context, fieldConstraints) {
                    final dropdownWidth =
                        fieldConstraints.maxWidth.clamp(240.0, 560.0);
                    return RawAutocomplete<Peer>(
                      optionsBuilder: (TextEditingValue textEditingValue) {
                        if (textEditingValue.text == '') {
                          _autocompleteOpts = const Iterable<Peer>.empty();
                        } else if (_allPeersLoader.peers.isEmpty &&
                            !_allPeersLoader.isPeersLoaded) {
                          Peer emptyPeer = Peer(
                            id: '',
                            username: '',
                            hostname: '',
                            alias: '',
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
                          _autocompleteOpts = [emptyPeer];
                        } else {
                          String textWithoutSpaces =
                              textEditingValue.text.replaceAll(" ", "");
                          if (int.tryParse(textWithoutSpaces) != null) {
                            textEditingValue = TextEditingValue(
                              text: textWithoutSpaces,
                              selection: textEditingValue.selection,
                            );
                          }
                          String textToFind =
                              textEditingValue.text.toLowerCase();
                          _autocompleteOpts = _allPeersLoader.peers
                              .where((peer) =>
                                  peer.id
                                      .toLowerCase()
                                      .contains(textToFind) ||
                                  peer.username
                                      .toLowerCase()
                                      .contains(textToFind) ||
                                  peer.hostname
                                      .toLowerCase()
                                      .contains(textToFind) ||
                                  peer.alias
                                      .toLowerCase()
                                      .contains(textToFind))
                              .toList();
                          _allPeersLoader.queryOnlines(_autocompleteOpts);
                        }
                        return _autocompleteOpts;
                      },
                      focusNode: _idFocusNode,
                      textEditingController: _idEditingController,
                      fieldViewBuilder: (
                        BuildContext context,
                        TextEditingController fieldTextEditingController,
                        FocusNode fieldFocusNode,
                        VoidCallback onFieldSubmitted,
                      ) {
                        updateTextAndPreserveSelection(
                            fieldTextEditingController, _idController.text);
                        return Obx(() {
                          final focused = _idInputFocused.value;
                          final isDirect = _isDirectIpInput.value;
                          final isEmpty = _idEmpty.value;
                          return AnimatedContainer(
                            duration: disableMotion
                                ? Duration.zero
                                : const Duration(milliseconds: 160),
                            curve: Curves.easeOutCubic,
                            height: 42,
                            decoration: BoxDecoration(
                              color: inputFill,
                              borderRadius: BorderRadius.circular(999),
                              border: Border.all(
                                color: focused
                                    ? MyTheme.accent
                                    : tokens.hairlineStrong,
                                width: focused ? 1.5 : 1.0,
                              ),
                              boxShadow: focused
                                  ? [
                                      BoxShadow(
                                        color:
                                            MyTheme.accent.withOpacity(0.11),
                                        blurRadius: 0,
                                        spreadRadius: 2,
                                      ),
                                    ]
                                  : null,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.only(
                                      left: 14, right: 8),
                                  child: Tooltip(
                                    message: isDirect
                                        ? selfHostedText(
                                            'LAN Direct IP', '局域网直连 IP')
                                        : translate('Remote ID'),
                                    child: Icon(
                                      isDirect
                                          ? Icons.lan_outlined
                                          : Icons.desktop_mac_outlined,
                                      size: 17.5,
                                      color: focused || isDirect
                                          ? MyTheme.accent
                                          : tokens.inkSecondary,
                                    ),
                                  ),
                                ),
                                Expanded(
                                  child: TextField(
                                    autocorrect: false,
                                    enableSuggestions: false,
                                    keyboardType:
                                        TextInputType.visiblePassword,
                                    focusNode: fieldFocusNode,
                                    style: TextStyle(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w600,
                                      fontFamily: isEmpty
                                          ? null
                                          : (isMacOS ? 'Menlo' : 'monospace'),
                                      fontFamilyFallback: isEmpty
                                          ? null
                                          : const [
                                              'SF Mono',
                                              'Menlo',
                                              'Consolas',
                                              'monospace',
                                            ],
                                      color: tokens.inkPrimary,
                                      height: 1.25,
                                      letterSpacing: isEmpty ? 0.0 : 0.2,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                    maxLines: 1,
                                    cursorColor: MyTheme.accent,
                                    decoration: InputDecoration(
                                      isDense: true,
                                      filled: false,
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      disabledBorder: InputBorder.none,
                                      counterText: '',
                                      hintText: focused
                                          ? null
                                          : selfHostedText(
                                              'Remote ID or LAN IP (:Port)',
                                              '远程 ID 或局域网 IP(:端口)',
                                            ),
                                      hintStyle: TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w400,
                                        color: tokens.inkMuted,
                                      ),
                                      contentPadding:
                                          const EdgeInsets.symmetric(
                                        vertical: 9,
                                      ),
                                    ),
                                    controller: fieldTextEditingController,
                                    inputFormatters: [IDTextInputFormatter()],
                                    onChanged: (v) {
                                      _idController.id = v;
                                    },
                                    onSubmitted: (_) {
                                      onConnect();
                                    },
                                  ).workaroundFreezeLinuxMint(),
                                ),
                                Padding(
                                  padding: const EdgeInsets.only(right: 6),
                                  child: isEmpty
                                      ? MacIconButton(
                                          icon: Icons.content_paste_rounded,
                                          size: 30,
                                          iconSize: 15.5,
                                          capsule: true,
                                          tooltip: translate('Paste'),
                                          onPressed: () async {
                                            final data =
                                                await Clipboard.getData(
                                                    Clipboard.kTextPlain);
                                            if (!mounted) return;
                                            final pasted =
                                                data?.text?.trim() ?? '';
                                            if (pasted.isNotEmpty) {
                                              _idController.id = pasted;
                                              fieldFocusNode.requestFocus();
                                              updateTextAndPreserveSelection(
                                                  fieldTextEditingController,
                                                  _idController.text);
                                              fieldTextEditingController
                                                      .selection =
                                                  TextSelection.collapsed(
                                                offset:
                                                    fieldTextEditingController
                                                        .text.length,
                                              );
                                            }
                                          },
                                        )
                                      : MacIconButton(
                                          icon: Icons.close_rounded,
                                          size: 30,
                                          iconSize: 15.5,
                                          capsule: true,
                                          tooltip: translate('Clear'),
                                          onPressed: () {
                                            _idController.clear();
                                            fieldTextEditingController.clear();
                                            fieldFocusNode.requestFocus();
                                          },
                                        ),
                                ),
                              ],
                            ),
                          );
                        });
                      },
                      onSelected: (option) {
                        setState(() {
                          _idController.id = option.id;
                          FocusScope.of(context).unfocus();
                        });
                      },
                      optionsViewBuilder: (BuildContext context,
                          AutocompleteOnSelected<Peer> onSelected,
                          Iterable<Peer> options) {
                        options = _autocompleteOpts;
                        final bool isLoading =
                            _allPeersLoader.peers.isEmpty &&
                                !_allPeersLoader.isPeersLoaded;
                        final double maxHeight = isLoading
                            ? 84.0
                            : (options.length * 56.0 + 12.0)
                                .clamp(60.0, 244.0);

                        return Align(
                          alignment: Alignment.topLeft,
                          child: Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxHeight: maxHeight,
                                maxWidth: dropdownWidth,
                              ),
                              child: LiquidGlassBar(
                                borderRadius: 16,
                                enablePointerSheen: false,
                                shadows: tokens.dialogShadows,
                                child: Material(
                                  type: MaterialType.transparency,
                                  child: isLoading
                                      ? const SizedBox(
                                          height: 76,
                                          child: Center(
                                            child: SizedBox(
                                              width: 18,
                                              height: 18,
                                              child:
                                                  CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            ),
                                          ),
                                        )
                                      : ListView(
                                          padding: const EdgeInsets.symmetric(
                                              vertical: 6),
                                          shrinkWrap: true,
                                          children: options
                                              .map((peer) =>
                                                  AutocompletePeerTile(
                                                    onSelect: () =>
                                                        onSelected(peer),
                                                    peer: peer,
                                                  ))
                                              .toList(),
                                        ),
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    );
                  },
                );

                final connectButton = Obx(() {
                  final disabled = _idEmpty.value;
                  return SizedBox(
                    height: 42,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        minimumSize: const Size(0, 42),
                        fixedSize: const Size.fromHeight(42),
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        backgroundColor: MyTheme.accent,
                        foregroundColor: Colors.white,
                        disabledBackgroundColor: tokens.isDark
                            ? const Color(0xFF2B3140)
                            : const Color(0xFFE2E8F0),
                        disabledForegroundColor: tokens.inkMuted,
                        elevation: 0,
                        shadowColor: Colors.transparent,
                        shape: const StadiumBorder(),
                      ),
                      onPressed: disabled ? null : () => onConnect(),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Text(
                            translate("Connect"),
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.1,
                            ),
                          ),
                          const SizedBox(width: 6),
                          const Icon(Icons.arrow_forward_rounded, size: 15.5),
                        ],
                      ),
                    ),
                  );
                });

                final moreButton = Builder(
                  builder: (buttonContext) => Obx(() {
                    final isOpen = _menuOpen.value;
                    return DecoratedBox(
                      position: DecorationPosition.foreground,
                      decoration: ShapeDecoration(
                        shape: StadiumBorder(
                          side: BorderSide(
                            color: isOpen
                                ? tokens.hairlineStrong
                                : tokens.hairline,
                            width: 1.0,
                          ),
                        ),
                      ),
                      child: MacIconButton(
                        icon: Icons.more_horiz_rounded,
                        size: 42,
                        iconSize: 19,
                        capsule: true,
                        selected: isOpen,
                        backgroundColor: isOpen ? tokens.hoverFill : moreBg,
                        color: isOpen ? tokens.inkPrimary : tokens.inkSecondary,
                        tooltip: translate('More'),
                        onPressed: () =>
                            _showQuickConnectMenu(buttonContext, null),
                      ),
                    );
                  }),
                );

                if (compactDock) {
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      inputField,
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(child: connectButton),
                          const SizedBox(width: 8),
                          moreButton,
                        ],
                      ),
                    ],
                  );
                }

                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(child: inputField),
                    const SizedBox(width: 10),
                    connectButton,
                    const SizedBox(width: 8),
                    moreButton,
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
