import 'package:flutter/material.dart';
import 'package:open_tv/l10n/strings.dart';
import 'package:open_tv/models/view_type.dart';
import 'package:open_tv/settings_view.dart';
import 'package:open_tv/tv_guide.dart';

class BottomNav extends StatefulWidget {
  final Function(ViewType) updateViewMode;
  final ViewType startingView;
  final bool blockSettings;
  const BottomNav({
    super.key,
    required this.updateViewMode,
    this.startingView = ViewType.all,
    this.blockSettings = false,
  });

  @override
  State<BottomNav> createState() => _BottomNavState();
}

class _BottomNavState extends State<BottomNav> {
  int _selectedIndex = 0;

  @override
  void initState() {
    super.initState();
    setState(() {
      // Settings is a pushed screen now, so it has no tab of its own; a caller
      // that starts on it (rare) lands on the first tab instead of the guide.
      final view = widget.startingView;
      _selectedIndex = view == ViewType.settings ? 0 : view.index;
    });
  }

  @override
  void dispose() {
    super.dispose();
  }

  // Guide and Settings are pushed screens, not view filters, so their tabs do
  // not correspond to a ViewType entry.
  static const int _guideIndex = 4;
  static const int _settingsIndex = 5;

  void onBarTapped(int index) {
    if (index == _guideIndex) {
      // The guide is reachable on touch layouts too: it used to exist only in
      // the TV menu, so on a phone or tablet there was simply no way to open
      // the programme at all.
      Navigator.of(context).push(
        MaterialPageRoute(builder: (_) => const TvGuide()),
      );
      return;
    }
    if (widget.blockSettings && index == _settingsIndex) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(S.of(context).settingsDisabledRefreshing),
        ),
      );
      return;
    }
    setState(() {
      _selectedIndex = index;
    });
    if (_selectedIndex == _settingsIndex) {
      Navigator.pushAndRemoveUntil(
        context,
        PageRouteBuilder(
          pageBuilder: (_, __, ___) => const SettingsView(),
          transitionDuration: Duration.zero,
          reverseTransitionDuration: Duration.zero,
          transitionsBuilder: (context, animation, secondaryAnimation, child) =>
              child,
        ),
        (route) => false,
      );
      return;
    }
    widget.updateViewMode(ViewType.values[_selectedIndex]);
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceBright,
        border: Border(
          top: BorderSide(
            color: Theme.of(context).colorScheme.surfaceBright,
            width: 1,
          ),
        ),
      ),
      child: NavigationBar(
        destinations: [
          NavigationDestination(
            icon: const Icon(Icons.list),
            label: S.of(context).all,
          ),
          NavigationDestination(
            icon: const Icon(Icons.dashboard),
            label: S.of(context).categories,
          ),
          NavigationDestination(
            icon: const Icon(Icons.star),
            label: S.of(context).favorites,
          ),
          NavigationDestination(
            icon: const Icon(Icons.history),
            label: S.of(context).history,
          ),
          NavigationDestination(
            icon: const Icon(Icons.grid_view),
            label: S.of(context).guide,
          ),
          NavigationDestination(
            icon: const Icon(Icons.settings),
            label: S.of(context).settings,
          ),
        ],
        selectedIndex: _selectedIndex,
        onDestinationSelected: onBarTapped,
      ),
    );
  }
}
