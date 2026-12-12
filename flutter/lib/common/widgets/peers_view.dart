import 'dart:async';
import 'dart:collection';

import 'package:dynamic_layouts/dynamic_layouts.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/self_hosted_utils.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:visibility_detector/visibility_detector.dart';
import 'package:window_manager/window_manager.dart';

import '../../common.dart';
import '../../models/peer_model.dart';
import '../../models/platform_model.dart';
import 'peer_card.dart';

typedef PeerFilter = bool Function(Peer peer);
typedef PeerCardBuilder = Widget Function(Peer peer);

class PeerSortType {
  static const String remoteId = 'Remote ID';
  static const String remoteHost = 'Remote Host';
  static const String username = 'Username';
  static const String status = 'Status';

  static List<String> values = [
    PeerSortType.remoteId,
    PeerSortType.remoteHost,
    PeerSortType.username,
    PeerSortType.status
  ];

  static int compareStatus(bool aOnline, bool bOnline) =>
      aOnline == bOnline ? 0 : (aOnline ? -1 : 1);
}

class LoadEvent {
  static const String recent = 'load_recent_peers';
  static const String favorite = 'load_fav_peers';
  static const String lan = 'load_lan_peers';
}

class PeersModelName {
  static const String recent = 'recent peer';
  static const String favorite = 'fav peer';
  static const String lan = 'discovered peer';
}

/// for peer search text, global obs value
final peerSearchText = "".obs;

/// for peer connection mode filter (All / ID / LAN IP), global obs value
final peerConnectionModeFilter = PeerConnectionModeFilter.all.obs;

/// for peer sort, global obs value
RxString? _peerSort;
RxString get peerSort {
  _peerSort ??= bind.getLocalFlutterOption(k: kOptionPeerSorting).obs;
  return _peerSort!;
}

// list for listener
RxList<RxString> get obslist => [peerSearchText, peerSort].obs;

final peerSearchTextController =
    TextEditingController(text: peerSearchText.value);

class _PeersView extends StatefulWidget {
  final Peers peers;
  final PeerFilter? peerFilter;
  final PeerCardBuilder peerCardBuilder;
  final PeerTabIndex peerTabIndex;

  const _PeersView(
      {required this.peers,
      required this.peerCardBuilder,
      required this.peerTabIndex,
      this.peerFilter,
      Key? key})
      : super(key: key);

  @override
  _PeersViewState createState() => _PeersViewState();
}

/// State for the peer widget.
class _PeersViewState extends State<_PeersView>
    with WindowListener, WidgetsBindingObserver {
  final HashMap<String, String> _emptyMessages = HashMap.from({
    LoadEvent.recent: 'empty_recent_tip',
    LoadEvent.favorite: 'empty_favorite_tip',
    LoadEvent.lan: 'empty_lan_tip',
  });
  final space = (isDesktop || isWebDesktop) ? 12.0 : 8.0;
  final _curPeers = <String>{};
  var _lastChangeTime = DateTime.now();
  var _lastQueryPeers = <String>{};
  var _lastQueryTime = DateTime.now();
  var _lastWindowRestoreTime = DateTime.now();
  var _exit = false;
  bool _isActive = true;

  final _scrollController = ScrollController();

  _PeersViewState() {
    _startCheckOnlines();
  }

  @override
  void initState() {
    windowManager.addListener(this);
    WidgetsBinding.instance.addObserver(this);
    super.initState();
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    WidgetsBinding.instance.removeObserver(this);
    _scrollController.dispose();
    _exit = true;
    super.dispose();
  }

  @override
  void onWindowFocus() {
    _isActive = true;
  }

  @override
  void onWindowBlur() {
    // We need this comparison because window restore (on Windows) also triggers `onWindowBlur()`.
    // Maybe it's a bug of the window manager, but the source code seems to be correct.
    //
    // Although `onWindowRestore()` is called after `onWindowBlur()` in my test,
    // we need the following comparison to ensure that `_isActive` is true in the end.
    if (isWindows &&
        DateTime.now().difference(_lastWindowRestoreTime) <
            const Duration(milliseconds: 300)) {
      return;
    }
    _isActive = false;
  }

  @override
  void onWindowRestore() {
    // Window restore (on MacOS and Linux) also triggers `onWindowFocus()`.
    // But on Windows, it triggers `onWindowBlur()`, mybe it's a bug of the window manager.
    if (!isWindows) return;
    _isActive = true;
    _lastWindowRestoreTime = DateTime.now();
  }

  @override
  void onWindowMinimize() {
    // Window minimize also triggers `onWindowBlur()`.
  }

  // This function is required for mobile.
  // `onWindowFocus` works fine for desktop.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    if (isDesktop || isWebDesktop) return;
    if (state == AppLifecycleState.resumed) {
      _isActive = true;
    } else if (state == AppLifecycleState.inactive) {
      _isActive = false;
    }
  }

  IconData _emptyTabIcon() {
    switch (widget.peers.loadEvent) {
      case LoadEvent.recent:
        return Icons.history_rounded;
      case LoadEvent.favorite:
        return Icons.star_outline_rounded;
      case LoadEvent.lan:
        return Icons.radar_rounded;
      default:
        return Icons.devices_other_rounded;
    }
  }

  Widget _buildEmptyState(
    BuildContext context, {
    required IconData icon,
    required String caption,
    VoidCallback? onResetFilter,
    String? resetLabel,
  }) {
    final tokens = MacGlassTokens.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 24,
              color: tokens.inkMuted,
            ),
            const SizedBox(height: 10),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 320),
              child: Text(
                caption,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                  color: tokens.inkSecondary,
                  height: 1.45,
                ),
              ),
            ),
            if (onResetFilter != null && resetLabel != null) ...[
              const SizedBox(height: 10),
              Material(
                color: Colors.transparent,
                child: InkWell(
                  borderRadius: BorderRadius.circular(999),
                  hoverColor: tokens.hoverFill,
                  onTap: onResetFilter,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 5,
                    ),
                    child: Text(
                      resetLabel,
                      style: const TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                        color: MyTheme.accent,
                        height: 1.15,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // We should avoid too many rebuilds. MacOS(m1, 14.6.1) on Flutter 3.19.6.
    // Continious rebuilds of `ChangeNotifierProvider` will cause memory leak.
    // Simple demo can reproduce this issue.
    return ChangeNotifierProvider<Peers>.value(
      value: widget.peers,
      child: Consumer<Peers>(builder: (context, peers, child) {
        if (peers.peers.isEmpty) {
          gFFI.peerTabModel.setCurrentTabCachedPeers([]);
          return _buildEmptyState(
            context,
            icon: _emptyTabIcon(),
            caption: translate(
              _emptyMessages[widget.peers.loadEvent] ?? 'Empty',
            ),
          );
        } else {
          return _buildPeersView(peers);
        }
      }),
    );
  }

  onVisibilityChanged(VisibilityInfo info) {
    final peerId = _peerId((info.key as ValueKey).value);
    if (info.visibleFraction > 0.00001) {
      _curPeers.add(peerId);
    } else {
      _curPeers.remove(peerId);
    }
    _lastChangeTime = DateTime.now();
  }

  String _cardId(String id) => widget.peers.name + id;
  String _peerId(String cardId) => cardId.replaceAll(widget.peers.name, '');

  Widget _buildPeersView(Peers peers) {
    final updateEvent = peers.event;
    final body = Obx(() {
      final searchText = peerSearchText.value;
      final sortedBy = peerSort.value;
      final modeFilter = widget.peerTabIndex == PeerTabIndex.lan
          ? PeerConnectionModeFilter.all
          : peerConnectionModeFilter.value;
      return FutureBuilder<List<Peer>>(
        builder: (context, snapshot) {
          if (snapshot.hasData) {
            var filteredPeers = snapshot.data!;
            if (filteredPeers.length > 1000) {
              filteredPeers = filteredPeers.sublist(0, 1000);
            }
            gFFI.peerTabModel.setCurrentTabCachedPeers(filteredPeers);
            if (filteredPeers.isEmpty) {
              final hasModeFilter = modeFilter != PeerConnectionModeFilter.all;
              final hasSearch = searchText.trim().isNotEmpty;
              return _buildEmptyState(
                context,
                icon: modeFilter == PeerConnectionModeFilter.lanIp
                    ? Icons.lan_outlined
                    : Icons.filter_list_off_rounded,
                caption: modeFilter == PeerConnectionModeFilter.lanIp
                    ? selfHostedText(
                        'No LAN IP peers in this list',
                        '当前列表中没有局域网 IP 设备',
                      )
                    : modeFilter == PeerConnectionModeFilter.id
                        ? selfHostedText(
                            'No Remote ID peers in this list',
                            '当前列表中没有远程 ID 设备',
                          )
                        : selfHostedText(
                            'No matching peers',
                            '没有匹配的设备',
                          ),
                onResetFilter: (hasModeFilter || hasSearch)
                    ? () {
                        peerConnectionModeFilter.value =
                            PeerConnectionModeFilter.all;
                        if (hasSearch) {
                          peerSearchTextController.clear();
                          peerSearchText.value = '';
                        }
                      }
                    : null,
                resetLabel: hasModeFilter
                    ? selfHostedText('Show all', '显示全部')
                    : (hasSearch
                        ? selfHostedText('Reset search', '清除搜索')
                        : null),
              );
            }
            Widget buildOnePeer(Peer peer, bool isPortrait) {
              final visibilityChild = VisibilityDetector(
                key: ValueKey(_cardId(peer.id)),
                onVisibilityChanged: onVisibilityChanged,
                child: widget.peerCardBuilder(peer),
              );
              // `Provider.of<PeerTabModel>(context)` will causes infinete loop.
              // Because `gFFI.peerTabModel.setCurrentTabCachedPeers(peers)` will trigger `notifyListeners()`.
              //
              // No need to listen the currentTab change event.
              // Because the currentTab change event will trigger the peers change event,
              // and the peers change event will trigger _buildPeersView().
              return !isPortrait
                  ? Obx(() => peerCardUiType.value == PeerUiType.list
                      ? SizedBox(height: 58, child: visibilityChild)
                      : peerCardUiType.value == PeerUiType.grid
                          ? SizedBox(
                              width: 220, height: 152, child: visibilityChild)
                          : SizedBox(
                              width: 232, height: 56, child: visibilityChild))
                  : Container(child: visibilityChild);
            }

            // We should avoid too many rebuilds. Win10(Some machines) on Flutter 3.19.6.
            // Continious rebuilds of `ListView.builder` will cause memory leak.
            // Simple demo can reproduce this issue.
            final Widget child = Obx(() {
              if (stateGlobal.isPortrait.isTrue) {
                return ListView.builder(
                  padding: const EdgeInsets.only(bottom: 12),
                  itemCount: filteredPeers.length,
                  itemBuilder: (BuildContext context, int index) {
                    return buildOnePeer(filteredPeers[index], true).marginOnly(
                        top: index == 0 ? 0 : space / 2, bottom: space / 2);
                  },
                );
              }
              final uiType = peerCardUiType.value;
              final scrollable = uiType == PeerUiType.list
                  ? ListView.builder(
                      controller: _scrollController,
                      padding: const EdgeInsets.only(top: 4, bottom: 18),
                      itemCount: filteredPeers.length,
                      itemBuilder: (BuildContext context, int index) {
                        return buildOnePeer(filteredPeers[index], false)
                            .marginOnly(
                          top: index == 0 ? 0 : 4,
                          bottom: 4,
                        );
                      },
                    )
                  : DynamicGridView.builder(
                      padding: const EdgeInsets.only(
                        top: 4,
                        bottom: 18,
                        right: 2,
                      ),
                      gridDelegate: SliverGridDelegateWithWrapping(
                        mainAxisSpacing: space,
                        crossAxisSpacing: space,
                      ),
                      itemCount: filteredPeers.length,
                      itemBuilder: (BuildContext context, int index) {
                        return buildOnePeer(filteredPeers[index], false);
                      },
                    );
              if (isDesktop || isWebDesktop) {
                return _TopScrollEdgeFade(
                  key: ValueKey(uiType),
                  child: scrollable,
                );
              }
              return scrollable;
            });

            if (updateEvent == UpdateEvent.load) {
              _curPeers.clear();
              _curPeers.addAll(filteredPeers.map((e) => e.id));
              _queryOnlines(true);
            }
            return child;
          } else {
            return const Center(
              child: SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            );
          }
        },
        future: matchPeers(searchText, sortedBy, modeFilter, peers.peers),
      );
    });

    return body;
  }

  final _queryInterval = const Duration(seconds: 6);

  List<String> _queryableOnlinePeerIds() {
    if (!isIdServerConfiguredSync()) return const [];
    return _curPeers
        .where((id) => !isDirectIpAddress(id))
        .toList(growable: false);
  }

  void _startCheckOnlines() {
    () async {
      while (!_exit) {
        final now = DateTime.now();
        if (!setEquals(_curPeers, _lastQueryPeers)) {
          if (now.difference(_lastChangeTime) > const Duration(seconds: 1)) {
            _queryOnlines(false);
          }
        } else {
          final skipIfIsWeb =
              isWeb && !(stateGlobal.isWebVisible && stateGlobal.isInMainPage);
          final skipIfMobile =
              (isAndroid || isIOS) && !stateGlobal.isInMainPage;
          final skipIfNotActive = skipIfIsWeb || skipIfMobile || !_isActive;
          if (!skipIfNotActive) {
            if (now.difference(_lastQueryTime) >= _queryInterval) {
              final ids = _queryableOnlinePeerIds();
              if (ids.isNotEmpty) {
                bind.queryOnlines(ids: ids);
                _lastQueryTime = DateTime.now();
              }
            }
          }
        }
        await Future.delayed(const Duration(milliseconds: 300));
      }
    }();
  }

  _queryOnlines(bool isLoadEvent) {
    final ids = _queryableOnlinePeerIds();
    if (ids.isNotEmpty) {
      bind.queryOnlines(ids: ids);
    }
    _lastQueryPeers = {..._curPeers};
    if (isLoadEvent) {
      _lastChangeTime = DateTime.now();
    } else {
      _lastQueryTime = DateTime.now().subtract(_queryInterval);
    }
  }

  Future<List<Peer>>? matchPeers(
    String searchText,
    String sortedBy,
    PeerConnectionModeFilter modeFilter,
    List<Peer> peers,
  ) async {
    if (widget.peerFilter != null) {
      peers = peers.where((peer) => widget.peerFilter!(peer)).toList();
    } else {
      peers = peers.toList();
    }

    if (modeFilter != PeerConnectionModeFilter.all) {
      peers = filterPeersByConnectionMode(peers, modeFilter);
    }

    // fallback to id sorting
    if (!PeerSortType.values.contains(sortedBy)) {
      sortedBy = PeerSortType.remoteId;
      bind.setLocalFlutterOption(
        k: kOptionPeerSorting,
        v: sortedBy,
      );
    }

    if (widget.peers.loadEvent != LoadEvent.recent) {
      switch (sortedBy) {
        case PeerSortType.remoteId:
          peers.sort((p1, p2) => p1.getId().compareTo(p2.getId()));
          break;
        case PeerSortType.remoteHost:
          peers.sort((p1, p2) =>
              p1.hostname.toLowerCase().compareTo(p2.hostname.toLowerCase()));
          break;
        case PeerSortType.username:
          peers.sort((p1, p2) =>
              p1.username.toLowerCase().compareTo(p2.username.toLowerCase()));
          break;
        case PeerSortType.status:
          peers.sort((p1, p2) => PeerSortType.compareStatus(p1.online, p2.online));
          break;
      }
    }

    searchText = searchText.trim();
    if (searchText.isEmpty) {
      return peers;
    }
    searchText = searchText.toLowerCase();
    final matches = await Future.wait(
        peers.map((peer) => matchPeer(searchText, peer, widget.peerTabIndex)));
    final filteredList = List<Peer>.empty(growable: true);
    for (var i = 0; i < peers.length; i++) {
      if (matches[i]) {
        filteredList.add(peers[i]);
      }
    }

    return filteredList;
  }
}

class _TopScrollEdgeFade extends StatefulWidget {
  const _TopScrollEdgeFade({Key? key, required this.child}) : super(key: key);

  final Widget child;

  @override
  State<_TopScrollEdgeFade> createState() => _TopScrollEdgeFadeState();
}

class _TopScrollEdgeFadeState extends State<_TopScrollEdgeFade> {
  final ValueNotifier<double> _fadeProgress = ValueNotifier<double>(0.0);

  @override
  void dispose() {
    _fadeProgress.dispose();
    super.dispose();
  }

  bool _handleScroll(ScrollNotification notification) {
    if (notification.metrics.axis == Axis.vertical) {
      final next = (notification.metrics.pixels / 18.0).clamp(0.0, 1.0);
      if ((next - _fadeProgress.value).abs() > 0.04 ||
          (next == 0.0 && _fadeProgress.value != 0.0) ||
          (next == 1.0 && _fadeProgress.value != 1.0)) {
        _fadeProgress.value = next;
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: _handleScroll,
      child: ValueListenableBuilder<double>(
        valueListenable: _fadeProgress,
        child: widget.child,
        builder: (context, progress, child) {
          return ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (Rect bounds) {
              if (progress <= 0.01 || bounds.height <= 0) {
                return const LinearGradient(
                  colors: [Colors.black, Colors.black],
                ).createShader(bounds);
              }
              final fadeStop = (18.0 / bounds.height).clamp(0.02, 0.14);
              final topColor = Color.fromRGBO(0, 0, 0, 1.0 - progress);
              return LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [topColor, Colors.black, Colors.black],
                stops: [0.0, fadeStop, 1.0],
              ).createShader(bounds);
            },
            child: child,
          );
        },
      ),
    );
  }
}

abstract class BasePeersView extends StatelessWidget {
  final PeerTabIndex peerTabIndex;
  final PeerFilter? peerFilter;
  final PeerCardBuilder peerCardBuilder;

  const BasePeersView({
    Key? key,
    required this.peerTabIndex,
    this.peerFilter,
    required this.peerCardBuilder,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    Peers peers;
    switch (peerTabIndex) {
      case PeerTabIndex.recent:
        peers = gFFI.recentPeersModel;
        break;
      case PeerTabIndex.fav:
        peers = gFFI.favoritePeersModel;
        break;
      case PeerTabIndex.lan:
        peers = gFFI.lanPeersModel;
        break;
    }
    return _PeersView(
        peers: peers,
        peerFilter: peerFilter,
        peerCardBuilder: peerCardBuilder,
        peerTabIndex: peerTabIndex);
  }
}

class RecentPeersView extends BasePeersView {
  RecentPeersView(
      {Key? key, EdgeInsets? menuPadding, ScrollController? scrollController})
      : super(
          key: key,
          peerTabIndex: PeerTabIndex.recent,
          peerCardBuilder: (Peer peer) => RecentPeerCard(
            peer: peer,
            menuPadding: menuPadding,
          ),
        );

  @override
  Widget build(BuildContext context) {
    final widget = super.build(context);
    bind.mainLoadRecentPeers();
    return widget;
  }
}

class FavoritePeersView extends BasePeersView {
  FavoritePeersView(
      {Key? key, EdgeInsets? menuPadding, ScrollController? scrollController})
      : super(
          key: key,
          peerTabIndex: PeerTabIndex.fav,
          peerCardBuilder: (Peer peer) => FavoritePeerCard(
            peer: peer,
            menuPadding: menuPadding,
          ),
        );

  @override
  Widget build(BuildContext context) {
    final widget = super.build(context);
    bind.mainLoadFavPeers();
    return widget;
  }
}

class DiscoveredPeersView extends BasePeersView {
  DiscoveredPeersView(
      {Key? key, EdgeInsets? menuPadding, ScrollController? scrollController})
      : super(
          key: key,
          peerTabIndex: PeerTabIndex.lan,
          peerCardBuilder: (Peer peer) => DiscoveredPeerCard(
            peer: peer,
            menuPadding: menuPadding,
          ),
        );

  @override
  Widget build(BuildContext context) {
    final widget = super.build(context);
    bind.mainLoadLanPeers();
    bind.mainDiscover();
    return widget;
  }
}
