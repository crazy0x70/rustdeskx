// main window right pane

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/widgets/connection_page_title.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/desktop_setting_page.dart';
import 'package:flutter_hbb/desktop/widgets/popup_menu.dart';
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
  const OnlineStatusWidget({Key? key, this.onSvcStatusChanged})
      : super(key: key);

  final VoidCallback? onSvcStatusChanged;

  @override
  State<OnlineStatusWidget> createState() => _OnlineStatusWidgetState();
}

/// State for the connection page.
class _OnlineStatusWidgetState extends State<OnlineStatusWidget> {
  final _svcStopped = Get.find<RxBool>(tag: 'stop-service');
  Timer? _updateTimer;
  bool _hasStatusUpdate = false;

  double get em => 14.0;
  double? get height => bind.isIncomingOnly() ? null : em * 3;

  void onOpenServerSettings() {
    DesktopSettingPage.switch2page(SettingsTabKey.network);
  }

  @override
  void initState() {
    super.initState();
    _updateTimer = periodic_immediate(Duration(seconds: 1), () async {
      updateStatus();
    });
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isIncomingOnly = bind.isIncomingOnly();
    final canOpenNetworkSettings = !isIncomingOnly &&
        !bind.isDisableSettings() &&
        bind.mainGetBuildinOption(key: kOptionHideNetworkSetting) != 'Y';

    startServiceWidget() => Offstage(
          offstage: !_svcStopped.value,
          child: InkWell(
                  onTap: () async {
                    await start_service(true);
                  },
                  child: Text(translate("Start service"),
                      style: TextStyle(
                          decoration: TextDecoration.underline, fontSize: em)))
              .marginOnly(left: em),
        );

    setupServerWidget() => Tooltip(
          message: translate('ID/Relay Server'),
          child: InkWell(
            borderRadius: BorderRadius.circular(6),
            onTap: onOpenServerSettings,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.dns_outlined,
                      size: 15, color: MyTheme.accent),
                  const SizedBox(width: 5),
                  Text(
                    translate('ID/Relay Server'),
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: MyTheme.accent,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ).marginOnly(right: 12);

    basicWidget() => Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Container(
              height: 8,
              width: 8,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                color: _svcStopped.value ||
                        stateGlobal.svcStatus.value == SvcStatus.connecting
                    ? kColorWarn
                    : (stateGlobal.svcStatus.value == SvcStatus.ready
                        ? Color.fromARGB(255, 50, 190, 166)
                        : Color.fromARGB(255, 224, 79, 95)),
              ),
            ).marginSymmetric(horizontal: em),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Container(
                      width: isIncomingOnly ? 226 : null,
                      child: _buildConnStatusMsg(isIncomingOnly),
                    ),
                  ),
                  // stop
                  if (!isIncomingOnly) startServiceWidget(),
                ],
              ),
            ),
            if (canOpenNetworkSettings) setupServerWidget(),
          ],
        );

    return Container(
      height: height,
      child: Obx(() => isIncomingOnly
          ? Column(
              children: [
                basicWidget(),
                Align(
                        child: startServiceWidget(),
                        alignment: Alignment.centerLeft)
                    .marginOnly(top: 2.0, left: 22.0),
              ],
            )
          : basicWidget()),
    ).paddingOnly(right: isIncomingOnly ? 8 : 0);
  }

  _buildConnStatusMsg(bool isIncomingOnly) {
    return Text(
      _svcStopped.value
          ? translate("Service is not running")
          : stateGlobal.svcStatus.value == SvcStatus.connecting
              ? translate("connecting_status")
              : stateGlobal.svcStatus.value == SvcStatus.notReady
                  ? translate("not_ready_status")
                  : translate('Ready'),
      overflow: isIncomingOnly ? null : TextOverflow.ellipsis,
      style: TextStyle(fontSize: em),
    );
  }

  updateStatus() async {
    final prevStatus = stateGlobal.svcStatus.value;
    final status =
        jsonDecode(await bind.mainGetConnectStatus()) as Map<String, dynamic>;
    if (!mounted) return;
    final statusNum = status['status_num'] as int;
    if (statusNum == 0) {
      stateGlobal.svcStatus.value = SvcStatus.connecting;
    } else if (statusNum == -1) {
      stateGlobal.svcStatus.value = SvcStatus.notReady;
    } else if (statusNum == 1) {
      stateGlobal.svcStatus.value = SvcStatus.ready;
    } else {
      stateGlobal.svcStatus.value = SvcStatus.notReady;
    }
    try {
      stateGlobal.videoConnCount.value = status['video_conn_count'] as int;
    } catch (_) {}
    if (!_hasStatusUpdate || prevStatus != stateGlobal.svcStatus.value) {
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
  final FocusNode _idFocusNode = FocusNode();
  final TextEditingController _idEditingController = TextEditingController();

  void _onIdChanged() {
    _idEmpty.value = _idController.text.trim().isEmpty;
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
    final isOutgoingOnly = bind.isOutgoingOnly();
    return Column(
      children: [
        Expanded(
            child: Column(
          children: [
            Row(
              children: [
                Flexible(child: _buildRemoteIDTextField(context)),
              ],
            ).marginOnly(top: 22),
            SizedBox(height: 12),
            Divider().paddingOnly(right: 12),
            Expanded(child: PeerTabPage()),
          ],
        ).paddingOnly(left: 12.0)),
        if (!isOutgoingOnly) const Divider(height: 1),
        if (!isOutgoingOnly) OnlineStatusWidget()
      ],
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

  /// UI for the remote ID TextField.
  /// Search for a peer.
  Widget _buildRemoteIDTextField(BuildContext context) {
    final cardChild = Ink(
      child: Column(
        children: [
          getConnectionPageTitle(context, false).marginOnly(bottom: 14),
          Row(
            children: [
              Expanded(
                  child: RawAutocomplete<Peer>(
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
                    String textToFind = textEditingValue.text.toLowerCase();
                    _autocompleteOpts = _allPeersLoader.peers
                        .where((peer) =>
                            peer.id.toLowerCase().contains(textToFind) ||
                            peer.username.toLowerCase().contains(textToFind) ||
                            peer.hostname.toLowerCase().contains(textToFind) ||
                            peer.alias.toLowerCase().contains(textToFind))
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
                  return Obx(() => TextField(
                        autocorrect: false,
                        enableSuggestions: false,
                        keyboardType: TextInputType.visiblePassword,
                        focusNode: fieldFocusNode,
                        style: const TextStyle(
                          fontFamily: 'WorkSans',
                          fontSize: 21,
                          height: 1.4,
                        ),
                        maxLines: 1,
                        cursorColor:
                            Theme.of(context).textTheme.titleLarge?.color,
                        decoration: InputDecoration(
                            filled: false,
                            counterText: '',
                            hintText: _idInputFocused.value
                                ? null
                                : translate('Enter Remote ID'),
                            prefixIcon: Icon(
                              Icons.desktop_windows_outlined,
                              size: 20,
                              color: _idInputFocused.value
                                  ? MyTheme.accent
                                  : MyTheme.darkGray,
                            ),
                            suffixIcon: _idEmpty.value
                                ? IconButton(
                                    tooltip: translate('Paste'),
                                    icon: const Icon(
                                        Icons.content_paste_rounded,
                                        size: 18),
                                    color: MyTheme.darkGray,
                                    onPressed: () async {
                                      final data = await Clipboard.getData(
                                          Clipboard.kTextPlain);
                                      if (!mounted) return;
                                      final pasted = data?.text?.trim() ?? '';
                                      if (pasted.isNotEmpty) {
                                        _idController.id = pasted;
                                        fieldFocusNode.requestFocus();
                                        updateTextAndPreserveSelection(
                                            fieldTextEditingController,
                                            _idController.text);
                                        fieldTextEditingController.selection =
                                            TextSelection.collapsed(
                                                offset:
                                                    fieldTextEditingController
                                                        .text.length);
                                      }
                                    },
                                  )
                                : IconButton(
                                    tooltip: translate('Clear'),
                                    icon: const Icon(Icons.close_rounded,
                                        size: 18),
                                    color: MyTheme.darkGray,
                                    onPressed: () {
                                      _idController.clear();
                                      fieldTextEditingController.clear();
                                      fieldFocusNode.requestFocus();
                                    },
                                  ),
                            contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 12)),
                        controller: fieldTextEditingController,
                        inputFormatters: [IDTextInputFormatter()],
                        onChanged: (v) {
                          _idController.id = v;
                        },
                        onSubmitted: (_) {
                          onConnect();
                        },
                      ).workaroundFreezeLinuxMint());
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
                  double maxHeight = options.length * 50;
                  if (options.length == 1) {
                    maxHeight = 52;
                  } else if (options.length == 3) {
                    maxHeight = 146;
                  } else if (options.length == 4) {
                    maxHeight = 193;
                  }
                  maxHeight = maxHeight.clamp(0, 200);

                  return Align(
                    alignment: Alignment.topLeft,
                    child: Container(
                        decoration: BoxDecoration(
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withOpacity(0.3),
                              blurRadius: 5,
                              spreadRadius: 1,
                            ),
                          ],
                        ),
                        child: ClipRRect(
                            borderRadius: BorderRadius.circular(5),
                            child: Material(
                              elevation: 4,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxHeight: maxHeight,
                                  maxWidth: 350,
                                ),
                                child: _allPeersLoader.peers.isEmpty &&
                                        !_allPeersLoader.isPeersLoaded
                                    ? Container(
                                        height: 80,
                                        child: Center(
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        ))
                                    : Padding(
                                        padding: const EdgeInsets.only(top: 5),
                                        child: ListView(
                                          children: options
                                              .map((peer) =>
                                                  AutocompletePeerTile(
                                                      onSelect: () =>
                                                          onSelected(peer),
                                                      peer: peer))
                                              .toList(),
                                        ),
                                      ),
                              ),
                            ))),
                  );
                },
              )),
            ],
          ),
          Padding(
            padding: const EdgeInsets.only(top: 14.0),
            child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
              Obx(() => SizedBox(
                    height: 34.0,
                    child: ElevatedButton.icon(
                      icon: const Icon(Icons.arrow_forward_rounded, size: 16),
                      label: Text(translate("Connect")),
                      onPressed: _idEmpty.value ? null : () => onConnect(),
                    ),
                  )),
              const SizedBox(width: 8),
              Tooltip(
                message: translate('More'),
                child: Container(
                  height: 34.0,
                  width: 34.0,
                  decoration: BoxDecoration(
                    border: Border.all(color: Theme.of(context).dividerColor),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Center(
                    child: StatefulBuilder(
                      builder: (context, setState) {
                        var offset = Offset(0, 0);
                        return Obx(() => InkWell(
                              borderRadius: BorderRadius.circular(8),
                              child: _menuOpen.value
                                  ? Transform.rotate(
                                      angle: pi,
                                      child: Icon(IconFont.more, size: 14),
                                    )
                                  : Icon(IconFont.more, size: 14),
                              onTapDown: (e) {
                                offset = e.globalPosition;
                              },
                              onTap: () async {
                                _menuOpen.value = true;
                                final x = offset.dx;
                                final y = offset.dy;
                                await mod_menu
                                    .showMenu(
                                  context: context,
                                  position: RelativeRect.fromLTRB(x, y, x, y),
                                  items: [
                                    (
                                      'Transfer file',
                                      () => onConnect(isFileTransfer: true)
                                    ),
                                    (
                                      'View camera',
                                      () => onConnect(isViewCamera: true)
                                    ),
                                    (
                                      '${translate('Terminal')} (beta)',
                                      () => onConnect(isTerminal: true)
                                    ),
                                    // `connect` routes this through the
                                    // desktop path only; the peer card gates
                                    // it the same way.
                                    if (isDesktop)
                                      (
                                        'TCP tunneling',
                                        () => onConnect(isTcpTunneling: true)
                                      ),
                                  ]
                                      .map<MenuEntryBase<String>>(
                                          (e) => MenuEntryButton<String>(
                                            childBuilder: (TextStyle? style) =>
                                                Text(
                                              translate(e.$1),
                                              style: style,
                                            ),
                                            proc: () => e.$2(),
                                            padding: EdgeInsets.symmetric(
                                                horizontal:
                                                    kDesktopMenuPadding.left),
                                            dismissOnClicked: true,
                                          ))
                                      .followedBy([
                                        MenuEntryDivider<String>(),
                                        _requestApprovalMenu(context),
                                      ])
                                      .map((e) => e.build(
                                          context,
                                          const MenuConfig(
                                              commonColor: CustomPopupMenuTheme
                                                  .commonColor,
                                              height:
                                                  CustomPopupMenuTheme.height,
                                              dividerHeight:
                                                  CustomPopupMenuTheme
                                                      .dividerHeight)))
                                      .expand((i) => i)
                                      .toList(),
                                  elevation: 8,
                                )
                                    .then((_) {
                                  _menuOpen.value = false;
                                });
                              },
                            ));
                      },
                    ),
                  ),
                ),
              ),
            ]),
          ),
        ],
      ),
    );
    var w = Obx(() => AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          width: 390,
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 18),
          decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.background.withOpacity(0.45),
              borderRadius: const BorderRadius.all(Radius.circular(14)),
              border: Border.all(
                  color: _idInputFocused.value
                      ? MyTheme.accent.withOpacity(0.65)
                      : Theme.of(context).dividerColor)),
          child: cardChild,
        ));
    return Container(
        constraints: const BoxConstraints(maxWidth: 600), child: w);
  }
}
