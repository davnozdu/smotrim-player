import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_tv/backend/identity_service.dart';
import 'package:open_tv/backend/launch_bridge.dart';
import 'package:open_tv/backend/portal_sync.dart';
import 'package:open_tv/backend/settings_service.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/boot_wait_screen.dart';
import 'package:open_tv/focus_icon_button.dart';
import 'package:open_tv/home.dart';
import 'package:open_tv/media_library.dart';
import 'package:open_tv/menu_tile.dart';
import 'package:open_tv/models/autostart_action.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/filters.dart';
import 'package:open_tv/models/home_manager.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/models/view_type.dart';
import 'package:open_tv/pin_keypad.dart';
import 'package:open_tv/settings_view.dart';
import 'package:open_tv/subscription_dialog.dart';
import 'package:open_tv/tv_categories.dart';
import 'package:open_tv/tv_guide.dart';
import 'package:open_tv/l10n/strings.dart';

class TvHome extends StatefulWidget {
  // In hotel mode the Settings tile is hidden and management is only reachable
  // by long-pressing a tile and entering the PIN.
  final bool hotelMode;
  const TvHome({super.key, this.hotelMode = false});

  @override
  State<TvHome> createState() => _TvHomeState();
}

class _TvHomeState extends State<TvHome> {
  bool _autoOpened = false;
  DateTime? _lastBackAt;
  String? _subscriberId;
  bool _hideId = false;
  Timer? _portalTimer;

  @override
  void initState() {
    super.initState();
    PortalSync.available.addListener(_onPortal);
    PortalSync.load();
    // After the start, so as not to hold up a channel that opens by itself; and
    // now and then, because a box may keep the app running for weeks.
    _portalTimer = Timer(const Duration(seconds: 8), () {
      PortalSync.refresh();
      _portalTimer = Timer.periodic(
        const Duration(hours: 6),
        (_) => PortalSync.refresh(),
      );
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _init());
  }

  @override
  void dispose() {
    PortalSync.available.removeListener(_onPortal);
    _portalTimer?.cancel();
    super.dispose();
  }

  void _onPortal() {
    if (mounted) setState(() {});
  }

  // Loads settings once, then runs identity init and the autostart/resume flow
  // (avoids reading settings twice on launch).
  Future<void> _init() async {
    Settings settings;
    try {
      settings = await SettingsService.getSettings();
    } catch (_) {
      return;
    }
    if (!mounted) return;
    await _initIdentity(settings);
    if (!mounted) return;
    await _autoOpen(settings);
  }

  // Ensures the device has a subscriber ID + PIN, shows the ID on screen, and on
  // first generation pops up the "save your ID and PIN" notice.
  Future<void> _initIdentity(Settings settings) async {
    final res = await IdentityService.ensure();
    if (!mounted) return;
    setState(() {
      _subscriberId = res.id;
      _hideId = settings.hideId;
    });
    if (res.isNew) {
      await showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(S.of(ctx).credentialsTitle),
          content: Text(S.of(ctx).credentialsBody(res.id, res.pin)),
          actions: [
            TextButton(
              autofocus: true,
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text(S.of(ctx).ok),
            ),
          ],
        ),
      );
    }
  }

  // Decides what to play on launch: resume an interrupted stream, or run the
  // autostart action after a real device boot. Otherwise stays on the menu.
  Future<void> _autoOpen(Settings settings) async {
    if (_autoOpened) return;
    _autoOpened = true;
    try {
      // 1) Resume an interrupted stream (box powered off while watching).
      if (settings.resumePlayback) {
        final idStr = await Sql.getSetting('activeChannelId');
        if (idStr != null) {
          final ch = await Sql.getChannelById(int.parse(idStr));
          if (ch != null && ch.url != null) {
            _play(settings, ch);
            return;
          }
        }
      }
      // 2) Autostart action — only when actually launched from device boot.
      final fromBoot = await LaunchBridge.launchedFromBoot();
      if (!fromBoot || !settings.autostartOnBoot) return;
      switch (settings.autostartAction) {
        case AutostartAction.menu:
          break;
        case AutostartAction.lastChannel:
          final ch = await Sql.getLastWatchedChannel();
          if (ch != null) _play(settings, ch);
          break;
        case AutostartAction.category:
          final gid = settings.autostartCategoryId;
          if (gid != null) {
            final list = await Sql.getCategoryLivestreams(gid);
            if (list.isNotEmpty) _play(settings, list.first, list, 0);
          }
          break;
        case AutostartAction.channel:
          final cid = settings.autostartChannelId;
          if (cid != null) {
            final ch = await Sql.getChannelById(cid);
            if (ch != null && ch.url != null) _play(settings, ch);
          }
          break;
      }
    } catch (_) {}
  }

  // Autostart playback goes through the boot-wait screen so it waits for the
  // network to come up after a reboot instead of showing a bare spinner.
  void _play(Settings settings, Channel ch,
      [List<Channel>? playlist, int index = 0]) {
    if (!mounted) return;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => BootWaitScreen(
          channel: ch,
          settings: settings,
          playlist: playlist,
        ),
      ),
    );
  }

  void _navigateHome(BuildContext context, Filters filters) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => Home(
          home: HomeManager(filters: filters),
          hasTouchScreen: false,
          hotelMode: widget.hotelMode,
        ),
      ),
    );
  }

  void _navChannels(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const TvCategories()));
  }

  void _navGuide(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const TvGuide()));
  }

  void _navMediaLibrary(BuildContext context) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (context) => const MediaLibrary()));
  }

  void _navSettings(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(builder: (context) => SettingsView(showNavBar: false)),
    );
  }

  // Visible gear shown only in hotel mode: a single "Exit hotel mode" item,
  // still PIN-protected so a guest can't leave the kiosk shell.
  Future<void> _openHotelGear() async {
    final s = S.of(context);
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.hotelManageTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              autofocus: true,
              leading: const Icon(Icons.logout),
              title: Text(s.hotelExit),
              onTap: () => Navigator.of(ctx).pop('exit'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
        ],
      ),
    );
    if (action != 'exit' || !mounted) return;
    final settings = await SettingsService.getSettings();
    final stored = settings.hotelPin ?? '';
    if (!mounted) return;
    final entered = await showPinKeypad(context, title: s.hotelEnterPin);
    if (entered == null || !mounted) return;
    if (stored.isEmpty || entered != stored) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.pinWrong)),
      );
      return;
    }
    await SettingsService.setHotelMode(false, null);
    if (!mounted) return;
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const TvHome(hotelMode: false)),
      (route) => false,
    );
  }

  // Hotel mode: long-pressing a tile asks for the PIN, then offers to disable
  // hotel mode or reset the current guest's data.
  Future<void> _openHotelUnlock() async {
    final s = S.of(context);
    final settings = await SettingsService.getSettings();
    final stored = settings.hotelPin ?? '';
    if (!mounted) return;
    final entered = await showPinKeypad(context, title: s.hotelEnterPin);
    if (entered == null || !mounted) return;
    if (stored.isEmpty || entered != stored) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.pinWrong)),
      );
      return;
    }
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.hotelManageTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              autofocus: true,
              leading: const Icon(Icons.cleaning_services_outlined),
              title: Text(s.hotelResetGuest),
              onTap: () => Navigator.of(ctx).pop('reset'),
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: Text(s.hotelDisable),
              onTap: () => Navigator.of(ctx).pop('disable'),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'disable') {
      await SettingsService.setHotelMode(false, null);
      if (!mounted) return;
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const TvHome(hotelMode: false)),
        (route) => false,
      );
    } else if (action == 'reset') {
      await Sql.resetGuestData();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.hotelGuestReset)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final films = PortalSync.available.value && !widget.hotelMode;
    // In hotel mode every tile reveals the PIN unlock on a long press (hold OK).
    final VoidCallback? unlock = widget.hotelMode ? _openHotelUnlock : null;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        final now = DateTime.now();
        final last = _lastBackAt;
        // The Back key fires twice on this box (key shortcut + platform back);
        // ignore the duplicate that arrives within ~150ms of the first.
        if (last != null && now.difference(last) < const Duration(milliseconds: 150)) {
          return;
        }
        if (last != null && now.difference(last) < const Duration(seconds: 2)) {
          SystemNavigator.pop(); // genuine second press → exit
          return;
        }
        _lastBackAt = now;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(S.of(context).pressAgainToExit),
            duration: const Duration(seconds: 2),
          ),
        );
      },
      child: Scaffold(
        body: SafeArea(
          child: Column(
            children: [
              if ((!_hideId && _subscriberId != null) || widget.hotelMode)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 16, 0),
                  child: Row(
                    children: [
                      const Spacer(),
                      // Subscriber ID — small, in the top-right corner; not for
                      // daily use but always findable. Hidden via the setting.
                      if (!_hideId && _subscriberId != null)
                        Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: Text(
                            '${s.yourId}: $_subscriberId',
                            style: const TextStyle(
                              color: Color(0xFF80CBC4), // calm teal on black
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                              letterSpacing: 0.5,
                            ),
                          ),
                        ),
                      if (widget.hotelMode)
                        FocusIconButton(
                          icon: Icons.settings,
                          tooltip: s.hotelExit,
                          onPressed: _openHotelGear,
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: Center(
                  child: SingleChildScrollView(
                    child: Wrap(
                      alignment: WrapAlignment.center,
                      children: [
                MenuTile(
                  autofocus: true,
                  icon: Icons.tv,
                  label: s.channels,
                  color: const LinearGradient(
                    colors: [Colors.blueGrey, Colors.blue],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  onTap: () => _navChannels(context),
                  onLongPress: unlock,
                ),
                MenuTile(
                  icon: Icons.grid_view,
                  label: s.guide,
                  color: const LinearGradient(
                    colors: [Colors.indigo, Colors.deepPurple],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  onTap: () => _navGuide(context),
                  onLongPress: unlock,
                ),
                MenuTile(
                  icon: Icons.star,
                  label: s.favorites,
                  color: LinearGradient(
                    colors: [Colors.orange.shade700, Colors.amber.shade400],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  onTap: () => _navigateHome(
                    context,
                    Filters(viewType: ViewType.favorites),
                  ),
                  onLongPress: unlock,
                ),
                // Only for those who have one.
                if (films)
                  MenuTile(
                    key: const ValueKey('films'),
                    icon: Icons.movie_filter,
                    label: s.mediaLibrary,
                    color: LinearGradient(
                      colors: [Colors.red.shade800, Colors.deepOrange.shade400],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    onTap: () => _navMediaLibrary(context),
                  ),
                // Force a line break after the fourth tile, whichever it is.
                if (films) const SizedBox(width: double.infinity),
                if (!widget.hotelMode)
                  MenuTile(
                    icon: Icons.how_to_reg,
                    label: s.becomeSubscriber,
                    color: LinearGradient(
                      colors: [Colors.green.shade700, Colors.lightGreen.shade400],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    onTap: () => showDialog(
                      context: context,
                      builder: (_) =>
                          const SubscriptionDialog(becomeSubscriber: true),
                    ),
                  ),
                if (!films && !widget.hotelMode)
                  const SizedBox(width: double.infinity),
                if (!widget.hotelMode)
                  MenuTile(
                    icon: Icons.card_membership,
                    label: s.renewSubscription,
                    color: LinearGradient(
                      colors: [Colors.purple.shade600, Colors.pink.shade400],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    onTap: () => showDialog(
                      context: context,
                      builder: (_) => const SubscriptionDialog(),
                    ),
                  ),
                if (!widget.hotelMode)
                  MenuTile(
                    icon: Icons.history,
                    label: s.history,
                    color: LinearGradient(
                      colors: [Colors.teal.shade700, Colors.green.shade400],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    onTap: () => _navigateHome(
                      context,
                      Filters(viewType: ViewType.history),
                    ),
                    onLongPress: unlock,
                  ),
                if (!widget.hotelMode)
                  MenuTile(
                    icon: Icons.settings,
                    label: s.settings,
                    color: LinearGradient(
                      colors: [
                        Colors.blueGrey.shade800,
                        Colors.blueGrey.shade600,
                      ],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    onTap: () => _navSettings(context),
                  ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

