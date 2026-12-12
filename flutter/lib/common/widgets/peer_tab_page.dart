import 'dart:ui' as ui;

import 'package:bot_toast/bot_toast.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common/self_hosted_utils.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/macos_glass.dart';
import 'package:flutter_hbb/common/widgets/peers_view.dart';
import 'package:flutter_hbb/common/widgets/peer_card.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/popup_menu.dart';
import 'package:flutter_hbb/desktop/widgets/material_mod_popup_menu.dart'
    as mod_menu;
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/models/peer_tab_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:pull_down_button/pull_down_button.dart';

import '../../common.dart';
import '../../models/platform_model.dart';

class PeerTabPage extends StatefulWidget {
  const PeerTabPage({Key? key}) : super(key: key);
  @override
  State<PeerTabPage> createState() => _PeerTabPageState();
}

class _TabEntry {
  final Widget widget;
  _TabEntry(this.widget);
}

EdgeInsets? _menuPadding() {
  return (isDesktop || isWebDesktop) ? kDesktopMenuPadding : null;
}

class _PeerTabPageState extends State<PeerTabPage>
    with SingleTickerProviderStateMixin {
  final List<_TabEntry> entries = [
    _TabEntry(RecentPeersView(
      menuPadding: _menuPadding(),
    )),
    _TabEntry(FavoritePeersView(
      menuPadding: _menuPadding(),
    )),
    _TabEntry(DiscoveredPeersView(
      menuPadding: _menuPadding(),
    )),
  ];
  RelativeRect? mobileTabContextMenuPos;
  final GlobalKey _desktopSearchBarKey = GlobalKey();

  final isOptVisiableFixed = isOptionFixed(kOptionPeerTabVisible);

  _PeerTabPageState() {
    _loadLocalOptions();
  }

  void _loadLocalOptions() {
    final uiType = bind.getLocalFlutterOption(k: kOptionPeerCardUiType);
    if (uiType != '') {
      peerCardUiType.value = int.parse(uiType) == 0
          ? PeerUiType.grid
          : int.parse(uiType) == 1
              ? PeerUiType.tile
              : PeerUiType.list;
    }
  }

  Future<void> handleTabSelection(int tabIndex) async {
    if (tabIndex < entries.length) {
      if (tabIndex != gFFI.peerTabModel.currentTab) {
        gFFI.peerTabModel.setCurrentTabCachedPeers([]);
      }
      gFFI.peerTabModel.setCurrentTab(tabIndex);
    }
  }

  String _desktopTabLabel(PeerTabModel model, int index) {
    if (isChineseLocale()) {
      switch (index) {
        case 0:
          return '最近连接';
        case 1:
          return '收藏夹';
        case 2:
          return '局域网发现';
      }
    }
    if (index == 0) {
      final tooltip = model.tabTooltip(index);
      return tooltip == 'Recent sessions' ? 'Recent' : tooltip;
    }
    return model.tabTooltip(index);
  }

  @override
  Widget build(BuildContext context) {
    final model = Provider.of<PeerTabModel>(context);
    return Column(
      textBaseline: TextBaseline.ideographic,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Obx(() {
          if (stateGlobal.isPortrait.isTrue) {
            return _buildPortraitToolbar(context, model);
          }
          return _buildDesktopToolbar(context, model);
        }),
        Obx(() {
          if (stateGlobal.isPortrait.isTrue &&
              !model.multiSelectionMode &&
              model.currentTab != PeerTabIndex.lan.index) {
            return Padding(
              padding: const EdgeInsets.only(top: 8, left: 2, right: 2),
              child: PeerModeFilterBar(
                selected: peerConnectionModeFilter.value,
                onChanged: (mode) => peerConnectionModeFilter.value = mode,
              ),
            );
          }
          return const SizedBox.shrink();
        }),
        _createPeersView(),
      ],
    );
  }

  Widget _buildPortraitToolbar(BuildContext context, PeerTabModel model) {
    return SizedBox(
      height: 34,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: model.multiSelectionMode
            ? createMultiSelectionBar(model)
            : Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: visibleContextMenuListener(
                      _createSwitchBar(context),
                    ),
                  ),
                  ..._portraitRightActions(context),
                ],
              ),
      ),
    );
  }

  Widget _buildDesktopToolbar(BuildContext context, PeerTabModel model) {
    if (model.multiSelectionMode) {
      return createMultiSelectionBar(model);
    }

    final showModeFilter = model.currentTab != PeerTabIndex.lan.index;
    final tabs = visibleContextMenuListener(
      _createDesktopSegmentedTabs(context, model),
    );

    List<Widget> buildToolButtons() => [
          if (model.currentTabCachedPeers.isNotEmpty) ...[
            _createMultiSelection(),
            const SizedBox(width: 6),
          ],
          _createPeerViewTypeSwitch(context),
          if (model.currentTab != PeerTabIndex.recent.index) ...[
            const SizedBox(width: 6),
            const PeerSortDropdown(),
          ],
        ];

    return LayoutBuilder(
      builder: (context, constraints) {
        final singleRow = constraints.maxWidth >= 780;
        if (singleRow) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: tabs,
                  ),
                ),
              ),
              if (showModeFilter) ...[
                const SizedBox(width: 8),
                Obx(() => PeerModeFilterBar(
                      selected: peerConnectionModeFilter.value,
                      onChanged: (mode) =>
                          peerConnectionModeFilter.value = mode,
                    )),
              ],
              const SizedBox(width: 8),
              PeerSearchBar(key: _desktopSearchBarKey),
              const SizedBox(width: 6),
              ...buildToolButtons(),
            ],
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: tabs,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                ...buildToolButtons(),
              ],
            ),
            const SizedBox(height: 10),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                if (showModeFilter)
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Obx(() => PeerModeFilterBar(
                              selected: peerConnectionModeFilter.value,
                              onChanged: (mode) =>
                                  peerConnectionModeFilter.value = mode,
                            )),
                      ),
                    ),
                  )
                else
                  const Spacer(),
                const SizedBox(width: 8),
                PeerSearchBar(
                  key: _desktopSearchBarKey,
                  expandedWidth: constraints.maxWidth < 380 ? 136 : 172,
                ),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _createDesktopSegmentedTabs(BuildContext context, PeerTabModel model) {
    final visibleIndices = model.visibleEnabledOrderedIndexs;
    if (visibleIndices.isEmpty) {
      return const SizedBox(height: 34, width: 120);
    }
    final selectedTab = visibleIndices.contains(model.currentTab)
        ? model.currentTab
        : visibleIndices.first;
    final tabFixed = isOptionFixed(kOptionPeerTabIndex);
    return MacSegmentedControl<int>(
      items: visibleIndices
          .map(
            (t) => MacSegmentedItem<int>(
              value: t,
              label: _desktopTabLabel(model, t),
              tooltip: model.tabTooltip(t),
            ),
          )
          .toList(growable: false),
      selectedValue: selectedTab,
      height: 34,
      padding: const EdgeInsets.all(3),
      itemPadding: const EdgeInsets.symmetric(horizontal: 13),
      fontSize: 12.5,
      onChanged: tabFixed
          ? (_) {}
          : (t) async {
              await handleTabSelection(t);
              await bind.setLocalFlutterOption(
                k: kOptionPeerTabIndex,
                v: t.toString(),
              );
            },
    );
  }

  Widget _createSwitchBar(BuildContext context) {
    final model = Provider.of<PeerTabModel>(context);
    var counter = -1;
    return ReorderableListView(
        buildDefaultDragHandles: false,
        onReorder: model.reorder,
        scrollDirection: Axis.horizontal,
        physics: const NeverScrollableScrollPhysics(),
        children: model.visibleEnabledOrderedIndexs.map((t) {
          final selected = model.currentTab == t;
          final color = selected
              ? MyTheme.accent
              : (MyTheme.tabbar(context).unSelectedTextColor ??
                      MyTheme.darkGray)
                  .withOpacity(0.65);
          final hover = false.obs;
          final deco = BoxDecoration(
              color: MacGlassTokens.of(context).hoverFill,
              borderRadius: BorderRadius.circular(6));
          final decoBorder = const BoxDecoration(
              border: Border(
            bottom: BorderSide(width: 2.5, color: MyTheme.accent),
          ));
          counter += 1;
          return ReorderableDragStartListener(
              key: ValueKey(t),
              index: counter,
              child: Obx(() => Tooltip(
                    preferBelow: false,
                    message: model.tabTooltip(t),
                    onTriggered: isMobile ? mobileShowTabVisibilityMenu : null,
                    child: InkWell(
                      child: Container(
                        decoration: (hover.value
                            ? (selected ? decoBorder : deco)
                            : (selected ? decoBorder : null)),
                        child: Icon(model.tabIcon(t), color: color)
                            .paddingSymmetric(horizontal: 4),
                      ).paddingSymmetric(horizontal: 4),
                      onTap: isOptionFixed(kOptionPeerTabIndex)
                          ? null
                          : () async {
                              await handleTabSelection(t);
                              await bind.setLocalFlutterOption(
                                  k: kOptionPeerTabIndex, v: t.toString());
                            },
                      onHover: (value) => hover.value = value,
                    ),
                  )));
        }).toList());
  }

  Widget _createPeersView() {
    final model = Provider.of<PeerTabModel>(context);
    Widget child;
    if (model.visibleEnabledOrderedIndexs.isEmpty) {
      child = visibleContextMenuListener(Row(
        children: [Expanded(child: InkWell())],
      ));
    } else {
      if (model.visibleEnabledOrderedIndexs.contains(model.currentTab)) {
        child = entries[model.currentTab].widget;
      } else {
        debugPrint("should not happen! currentTab not in visibleIndexs");
        Future.delayed(Duration.zero, () {
          model.setCurrentTab(model.visibleEnabledOrderedIndexs[0]);
        });
        child = entries[0].widget;
      }
    }
    return Expanded(
      child: Padding(
        padding: EdgeInsets.only(
          top: (isDesktop || isWebDesktop) ? 14.0 : 8.0,
          bottom: (isDesktop || isWebDesktop) ? 4.0 : 6.0,
        ),
        child: child,
      ),
    );
  }

  Widget _createPeerViewTypeSwitch(BuildContext context) {
    return const PeerViewDropdown();
  }

  Widget _createMultiSelection() {
    final model = Provider.of<PeerTabModel>(context);
    return MacIconButton(
      icon: Icons.checklist_rounded,
      size: 30,
      iconSize: 16.5,
      capsule: true,
      tooltip: translate('Select'),
      onPressed: () {
        model.setMultiSelectionMode(true);
        if (isMobile && Navigator.canPop(context)) {
          Navigator.pop(context);
        }
      },
    );
  }

  void mobileShowTabVisibilityMenu() {
    final model = gFFI.peerTabModel;
    final items = List<PopupMenuItem>.empty(growable: true);
    for (int i = 0; i < PeerTabModel.maxTabCount; i++) {
      if (!model.isEnabled[i]) continue;
      items.add(PopupMenuItem(
        height: kMinInteractiveDimension * 0.8,
        onTap: isOptVisiableFixed
            ? null
            : () => model.setTabVisible(i, !model.isVisibleEnabled[i]),
        enabled: !isOptVisiableFixed,
        child: Row(
          children: [
            Checkbox(
                value: model.isVisibleEnabled[i],
                onChanged: isOptVisiableFixed
                    ? null
                    : (_) {
                        model.setTabVisible(i, !model.isVisibleEnabled[i]);
                        if (Navigator.canPop(context)) {
                          Navigator.pop(context);
                        }
                      }),
            Expanded(child: Text(model.tabTooltip(i))),
          ],
        ),
      ));
    }
    if (mobileTabContextMenuPos != null) {
      showMenu(
          context: context, position: mobileTabContextMenuPos!, items: items);
    }
  }

  Widget visibleContextMenuListener(Widget child) {
    if (!(isDesktop || isWebDesktop)) {
      return GestureDetector(
        onLongPressDown: (e) {
          final x = e.globalPosition.dx;
          final y = e.globalPosition.dy;
          mobileTabContextMenuPos = RelativeRect.fromLTRB(x, y, x, y);
        },
        onLongPressUp: () {
          mobileShowTabVisibilityMenu();
        },
        child: child,
      );
    } else {
      return Listener(
          onPointerDown: (e) {
            if (e.kind != ui.PointerDeviceKind.mouse) {
              return;
            }
            if (e.buttons == 2) {
              showRightMenu(
                (CancelFunc cancelFunc) {
                  return visibleContextMenu(cancelFunc);
                },
                target: e.position,
              );
            }
          },
          child: child);
    }
  }

  Widget visibleContextMenu(CancelFunc cancelFunc) {
    final model = Provider.of<PeerTabModel>(context);
    final menu = List<MenuEntrySwitchSync>.empty(growable: true);
    for (int i = 0; i < model.orders.length; i++) {
      int tabIndex = model.orders[i];
      if (tabIndex < 0 || tabIndex >= PeerTabModel.maxTabCount) continue;
      if (!model.isEnabled[tabIndex]) continue;
      menu.add(MenuEntrySwitchSync(
          switchType: SwitchType.scheckbox,
          text: model.tabTooltip(tabIndex),
          currentValue: model.isVisibleEnabled[tabIndex],
          setter: (show) async {
            model.setTabVisible(tabIndex, show);
            // Do not hide the current menu (checkbox)
            // cancelFunc();
          },
          enabled: (!isOptVisiableFixed).obs));
    }
    return mod_menu.PopupMenu(
        items: menu
            .map((entry) => entry.build(
                context,
                const MenuConfig(
                  commonColor: MyTheme.accent,
                  height: 20.0,
                  dividerHeight: 12.0,
                )))
            .expand((i) => i)
            .toList());
  }

  Widget createMultiSelectionBar(PeerTabModel model) {
    final tokens = MacGlassTokens.of(context);
    return Container(
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: ShapeDecoration(
        color: tokens.recessedFill,
        shape: StadiumBorder(
          side: BorderSide(color: tokens.hairline, width: 1),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Offstage(
            offstage: model.selectedPeers.isEmpty,
            child: Row(
              children: [
                deleteSelection(),
                addSelectionToFav(),
              ],
            ),
          ),
          Row(
            children: [
              selectionCount(model.selectedPeers.length),
              selectAll(model),
              closeSelection(),
            ],
          ),
        ],
      ),
    );
  }

  Widget deleteSelection() {
    final model = Provider.of<PeerTabModel>(context);
    return MacIconButton(
      icon: Icons.delete_outline_rounded,
      size: 28,
      iconSize: 17,
      capsule: true,
      color: kColorStatusError,
      tooltip: translate('Delete'),
      onPressed: () {
        onSubmit() async {
          final peers = model.selectedPeers;
          switch (model.currentTab) {
            case 0:
              for (var p in peers) {
                await bind.mainRemovePeer(id: p.id);
              }
              bind.mainLoadRecentPeers();
              break;
            case 1:
              final favs = (await bind.mainGetFav()).toList();
              peers.map((p) {
                favs.remove(p.id);
              }).toList();
              await bind.mainStoreFav(favs: favs);
              bind.mainLoadFavPeers();
              break;
            case 2:
              for (var p in peers) {
                await bind.mainRemoveDiscovered(id: p.id);
              }
              bind.mainLoadLanPeers();
              break;
            default:
              break;
          }
          gFFI.peerTabModel.setMultiSelectionMode(false);
          showToast(translate('Successful'));
        }

        deleteConfirmDialog(onSubmit, translate('Delete'));
      },
    );
  }

  Widget addSelectionToFav() {
    final model = Provider.of<PeerTabModel>(context);
    return Offstage(
      offstage:
          model.currentTab != PeerTabIndex.recent.index, // show based on recent
      child: MacIconButton(
        icon: PeerTabModel.icons[PeerTabIndex.fav.index],
        size: 28,
        iconSize: 16,
        capsule: true,
        tooltip: translate('Add to Favorites'),
        onPressed: () async {
          final peers = model.selectedPeers;
          final favs = (await bind.mainGetFav()).toList();
          for (var p in peers) {
            if (!favs.contains(p.id)) {
              favs.add(p.id);
            }
          }
          await bind.mainStoreFav(favs: favs);
          model.setMultiSelectionMode(false);
          showToast(translate('Successful'));
        },
      ).marginOnly(left: !(isDesktop || isWebDesktop) ? 8 : 6),
    );
  }

  Widget selectionCount(int count) {
    final tokens = MacGlassTokens.of(context);
    return Align(
      alignment: Alignment.center,
      child: Text(
        '$count ${translate('Selected')}',
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w500,
          color: tokens.inkSecondary,
        ),
      ),
    );
  }

  Widget selectAll(PeerTabModel model) {
    return Offstage(
      offstage:
          model.selectedPeers.length >= model.currentTabCachedPeers.length,
      child: MacIconButton(
        icon: Icons.select_all_rounded,
        size: 28,
        iconSize: 17,
        capsule: true,
        tooltip: translate('Select All'),
        onPressed: () {
          model.selectAll();
        },
      ).marginOnly(left: 6),
    );
  }

  Widget closeSelection() {
    final model = Provider.of<PeerTabModel>(context);
    return MacIconButton(
      icon: Icons.close_rounded,
      size: 28,
      iconSize: 16,
      capsule: true,
      tooltip: translate('Close'),
      onPressed: () {
        model.setMultiSelectionMode(false);
      },
    ).marginOnly(left: 4);
  }

  List<Widget> _portraitRightActions(BuildContext context) {
    final model = Provider.of<PeerTabModel>(context);
    final screenWidth = MediaQuery.of(context).size.width;
    final leftIconSize = Theme.of(context).iconTheme.size ?? 24;
    final leftActionsSize =
        (leftIconSize + (4 + 4) * 2) * model.visibleEnabledOrderedIndexs.length;
    final availableWidth = screenWidth - 10 * 2 - leftActionsSize - 2 * 2;
    const searchWidth = 120;
    const otherActionWidth = 18 + 10;

    dropDown(List<Widget> menus) {
      const padding = 6.0;
      final textColor = Theme.of(context).textTheme.titleLarge?.color;
      return PullDownButton(
        buttonBuilder:
            (BuildContext context, Future<void> Function() showMenu) {
          return _hoverAction(
            context: context,
            toolTip: translate('More'),
            child: SvgPicture.asset(
              "assets/chevron_up_chevron_down.svg",
              width: 18,
              height: 18,
              colorFilter: svgColor(textColor),
            ),
            onTap: showMenu,
          );
        },
        routeTheme: PullDownMenuRouteTheme(
            width: menus.length * (otherActionWidth + padding * 2) * 1.0),
        itemBuilder: (context) => [
          PullDownMenuEntryImpl(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: menus
                  .map((e) =>
                      Material(child: e.paddingSymmetric(horizontal: padding)))
                  .toList(),
            ),
          )
        ],
      );
    }

    // Always show search
    List<Widget> actions = [
      const PeerSearchBar(),
    ];
    final List<Widget> dynamicActions = [
      if (model.currentTabCachedPeers.isNotEmpty) _createMultiSelection(),
      if (model.currentTab != PeerTabIndex.recent.index)
        const PeerSortDropdown(),
    ];
    final rightWidth = availableWidth - searchWidth;
    final availablePositions = rightWidth ~/ otherActionWidth;

    if (availablePositions < dynamicActions.length &&
        dynamicActions.length > 1) {
      if (availablePositions < 2) {
        actions.addAll([
          dropDown(dynamicActions),
        ]);
      } else {
        actions.addAll([
          ...dynamicActions.sublist(0, availablePositions - 1),
          dropDown(dynamicActions.sublist(availablePositions - 1)),
        ]);
      }
    } else {
      actions.addAll(dynamicActions);
    }
    return actions;
  }
}

class PeerSearchBar extends StatefulWidget {
  const PeerSearchBar({Key? key, this.expandedWidth}) : super(key: key);

  final double? expandedWidth;

  @override
  State<StatefulWidget> createState() => _PeerSearchBarState();
}

class _PeerSearchBarState extends State<PeerSearchBar> {
  var drawer = false;
  final RxBool _focused = false.obs;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    drawer = peerSearchText.value.isNotEmpty;
    _focusNode = FocusNode();
    _focusNode.addListener(_onFocusChanged);
  }

  void _onFocusChanged() {
    _focused.value = _focusNode.hasFocus;
    if (_focusNode.hasFocus) {
      peerSearchTextController.selection = TextSelection(
          baseOffset: 0,
          extentOffset: peerSearchTextController.value.text.length);
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChanged);
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return drawer
        ? _buildSearchBar()
        : MacIconButton(
            icon: Icons.search_rounded,
            size: 30,
            iconSize: 16.5,
            capsule: true,
            tooltip: translate('Search'),
            onPressed: () {
              setState(() {
                drawer = true;
              });
            },
          );
  }

  Widget _buildSearchBar() {
    final tokens = MacGlassTokens.of(context);
    final disableMotion =
        MediaQuery.maybeOf(context)?.disableAnimations == true;
    return Obx(() {
      final focused = _focused.value;
      return AnimatedContainer(
        duration: disableMotion
            ? Duration.zero
            : const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        height: 32,
        width: widget.expandedWidth ??
            (stateGlobal.isPortrait.isTrue ? 132 : 172),
        padding: const EdgeInsets.only(left: 11, right: 4),
        decoration: BoxDecoration(
          color: tokens.recessedFill,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: focused ? MyTheme.accent : tokens.hairline,
            width: focused ? 1.25 : 1.0,
          ),
          boxShadow: focused
              ? [
                  BoxShadow(
                    color: MyTheme.accent.withOpacity(0.10),
                    blurRadius: 0,
                    spreadRadius: 2,
                  ),
                ]
              : null,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Icon(
              Icons.search_rounded,
              size: 15,
              color: focused ? MyTheme.accent : tokens.inkMuted,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: TextField(
                autofocus: true,
                controller: peerSearchTextController,
                onChanged: (searchText) {
                  peerSearchText.value = searchText;
                },
                focusNode: _focusNode,
                textAlign: TextAlign.start,
                maxLines: 1,
                cursorColor: MyTheme.accent,
                cursorHeight: 15,
                cursorWidth: 1.2,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w500,
                  color: tokens.inkPrimary,
                  height: 1.2,
                ),
                decoration: InputDecoration(
                  contentPadding: const EdgeInsets.symmetric(vertical: 6),
                  hintText: focused ? null : translate("Search ID"),
                  hintStyle: TextStyle(
                    fontSize: 12.5,
                    color: tokens.inkMuted,
                  ),
                  border: InputBorder.none,
                  enabledBorder: InputBorder.none,
                  focusedBorder: InputBorder.none,
                  filled: false,
                  isDense: true,
                ),
              ).workaroundFreezeLinuxMint(),
            ),
            const SizedBox(width: 2),
            MacIconButton(
              icon: Icons.close_rounded,
              size: 24,
              iconSize: 13.5,
              capsule: true,
              tooltip: translate('Close'),
              onPressed: () {
                setState(() {
                  peerSearchTextController.clear();
                  peerSearchText.value = "";
                  drawer = false;
                });
              },
            ),
          ],
        ),
      );
    });
  }
}

class PeerModeFilterBar extends StatelessWidget {
  final PeerConnectionModeFilter selected;
  final ValueChanged<PeerConnectionModeFilter> onChanged;
  final String? appLang;

  const PeerModeFilterBar({
    super.key,
    required this.selected,
    required this.onChanged,
    this.appLang,
  });

  String _label(PeerConnectionModeFilter mode) {
    switch (mode) {
      case PeerConnectionModeFilter.all:
        return selfHostedText('All', '全部', appLang: appLang);
      case PeerConnectionModeFilter.id:
        return 'ID';
      case PeerConnectionModeFilter.lanIp:
        return selfHostedText('LAN IP', '局域网 IP', appLang: appLang);
    }
  }

  @override
  Widget build(BuildContext context) {
    final modes = PeerConnectionModeFilter.values;
    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        for (var i = 0; i < modes.length; i++) ...[
          if (i > 0) const SizedBox(width: 2),
          _PeerModeFilterToggle(
            label: _label(modes[i]),
            selected: modes[i] == selected,
            onTap: () {
              if (modes[i] != selected) {
                onChanged(modes[i]);
              }
            },
          ),
        ],
      ],
    );
  }
}

class _PeerModeFilterToggle extends StatefulWidget {
  const _PeerModeFilterToggle({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_PeerModeFilterToggle> createState() => _PeerModeFilterToggleState();
}

class _PeerModeFilterToggleState extends State<_PeerModeFilterToggle> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final disableMotion =
        MediaQuery.maybeOf(context)?.disableAnimations == true;
    final selected = widget.selected;
    final activeBg =
        reduceTransparency ? tokens.recessedFill : tokens.glassTrackFill;
    final bgColor = selected
        ? activeBg
        : (_hovered ? tokens.hoverFill : Colors.transparent);
    final textColor = selected
        ? tokens.inkPrimary
        : (_hovered ? tokens.inkPrimary : tokens.inkSecondary);

    return Semantics(
      button: true,
      enabled: true,
      selected: selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: disableMotion
                ? Duration.zero
                : const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            height: 26,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              widget.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                color: textColor,
                height: 1.15,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class PeerViewDropdown extends StatefulWidget {
  const PeerViewDropdown({super.key});

  @override
  State<PeerViewDropdown> createState() => _PeerViewDropdownState();
}

class _PeerViewDropdownState extends State<PeerViewDropdown> {
  IconData _iconForType(PeerUiType type) {
    switch (type) {
      case PeerUiType.grid:
        return Icons.grid_view_rounded;
      case PeerUiType.tile:
        return Icons.view_agenda_rounded;
      case PeerUiType.list:
        return Icons.view_list_rounded;
    }
  }

  String _tooltipForType(PeerUiType type) {
    switch (type) {
      case PeerUiType.grid:
        return translate('Big tiles');
      case PeerUiType.tile:
        return translate('Small tiles');
      case PeerUiType.list:
        return translate('List');
    }
  }

  Future<void> _selectType(PeerUiType type) async {
    if (peerCardUiType.value == type) return;
    peerCardUiType.value = type;
    if (mounted) {
      setState(() {});
    }
    await bind.setLocalFlutterOption(
      k: kOptionPeerCardUiType,
      v: type.index.toString(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final reduceTransparency = shouldReduceGlassTransparency(context);
    final activeBg =
        reduceTransparency ? tokens.recessedFill : tokens.glassTrackFill;
    final fixed = isOptionFixed(kOptionPeerCardUiType);
    return Obx(() {
      final current = peerCardUiType.value;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final type in const [
            PeerUiType.grid,
            PeerUiType.tile,
            PeerUiType.list,
          ]) ...[
            if (type != PeerUiType.grid) const SizedBox(width: 2),
            MacIconButton(
              icon: _iconForType(type),
              size: 28,
              iconSize: 15.5,
              capsule: true,
              tooltip: _tooltipForType(type),
              selected: current == type,
              backgroundColor: current == type ? activeBg : Colors.transparent,
              color: current == type ? tokens.inkPrimary : tokens.inkSecondary,
              onPressed: fixed ? null : () => _selectType(type),
            ),
          ],
        ],
      );
    });
  }
}

class PeerSortDropdown extends StatefulWidget {
  const PeerSortDropdown({super.key});

  @override
  State<PeerSortDropdown> createState() => _PeerSortDropdownState();
}

class _PeerSortDropdownState extends State<PeerSortDropdown> {
  _PeerSortDropdownState() {
    if (!PeerSortType.values.contains(peerSort.value)) {
      _loadLocalOptions();
    }
  }

  void _loadLocalOptions() {
    peerSort.value = PeerSortType.remoteId;
    bind.setLocalFlutterOption(
      k: kOptionPeerSorting,
      v: peerSort.value,
    );
  }

  @override
  Widget build(BuildContext context) {
    final tokens = MacGlassTokens.of(context);
    final style = TextStyle(
      color: tokens.inkPrimary,
      fontSize: MenuConfig.fontSize,
      fontWeight: FontWeight.normal,
    );
    List<PopupMenuEntry> items = List.empty(growable: true);
    items.add(PopupMenuItem(
        height: 36,
        enabled: false,
        child: Text(
          translate("Sort by"),
          style: style.copyWith(
            fontWeight: FontWeight.w600,
            color: tokens.inkSecondary,
          ),
        )));
    for (var e in PeerSortType.values) {
      items.add(PopupMenuItem(
          height: 36,
          child: Obx(() => Center(
                child: SizedBox(
                  height: 36,
                  child: getRadio(
                      Text(translate(e), style: style), e, peerSort.value,
                      dense: true, (String? v) async {
                    if (v != null) {
                      peerSort.value = v;
                      await bind.setLocalFlutterOption(
                        k: kOptionPeerSorting,
                        v: peerSort.value,
                      );
                    }
                  }),
                ),
              ))));
    }

    var menuPos = const RelativeRect.fromLTRB(0, 0, 0, 0);
    return Listener(
      onPointerDown: (details) {
        final x = details.position.dx;
        final y = details.position.dy;
        menuPos = RelativeRect.fromLTRB(x, y, x, y);
      },
      child: MacIconButton(
        icon: Icons.sort_rounded,
        size: 30,
        iconSize: 16.5,
        capsule: true,
        tooltip: translate('Sort by'),
        onPressed: () => showMenu(
          context: context,
          position: menuPos,
          items: items,
          elevation: 8,
        ),
      ),
    );
  }
}

Widget _hoverAction(
    {required BuildContext context,
    required Widget child,
    required Function() onTap,
    required String toolTip,
    GestureTapDownCallback? onTapDown,
    EdgeInsetsGeometry padding = const EdgeInsets.all(4.0)}) {
  final tokens = MacGlassTokens.of(context);
  final hover = false.obs;
  final deco = BoxDecoration(
    color: tokens.hoverFill,
    borderRadius: BorderRadius.circular(7),
  );
  return Tooltip(
    message: toolTip,
    child: Obx(
      () => Container(
          margin: const EdgeInsets.symmetric(horizontal: 1),
          decoration: hover.value ? deco : null,
          child: InkWell(
              borderRadius: BorderRadius.circular(7),
              onHover: (value) => hover.value = value,
              onTap: onTap,
              onTapDown: onTapDown,
              child: Container(padding: padding, child: child))),
    ),
  );
}

class PullDownMenuEntryImpl extends StatelessWidget
    implements PullDownMenuEntry {
  final Widget child;
  const PullDownMenuEntryImpl({super.key, required this.child});

  @override
  Widget build(BuildContext context) {
    return child;
  }
}
