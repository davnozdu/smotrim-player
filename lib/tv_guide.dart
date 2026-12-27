import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:open_tv/backend/archive_status.dart';
import 'package:open_tv/backend/epg.dart';
import 'package:open_tv/backend/settings_service.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/category_colors.dart';
import 'package:open_tv/error.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/player.dart';
import 'package:open_tv/l10n/strings.dart';

class _GuideRow {
  final Channel channel;
  final List<EpgProgram> programs;
  _GuideRow(this.channel, this.programs);
}

abstract class _Item {}

class _HeaderItem extends _Item {
  final String name;
  _HeaderItem(this.name);
}

class _RowItem extends _Item {
  final _GuideRow row;
  _RowItem(this.row);
}

/// Plex-style TV guide grid: channels grouped by category as rows, time across
/// the top, programmes as blocks. D-pad navigates cells; OK plays (live/archive).
class TvGuide extends StatefulWidget {
  /// Replaces the database, for tests.
  @visibleForTesting
  final Future<(Settings, List<Channel>)> Function()? loadChannels;
  const TvGuide({super.key, this.loadChannels});

  @override
  State<TvGuide> createState() => _TvGuideState();
}

class _TvGuideState extends State<TvGuide> {
  static const double pxPerMin = 6;
  static const double rowHeight = 64;
  static const double labelWidth = 160;
  static const double headerHeight = 28;

  final ScrollController _h = ScrollController();
  final ScrollController _vBody = ScrollController();
  final ScrollController _vLeft = ScrollController();
  final FocusNode _focusNode = FocusNode();
  final FocusNode _searchFocus = FocusNode();
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _debounce;
  // Moves the red "now" line along while the guide stays open.
  Timer? _clock;

  List<_GuideRow> _allRows = [];
  List<_Item> _items = [];
  List<int> _navRows = []; // indices in _items that are channel rows
  int _sel = 0; // index into _navRows
  int _col = 0;
  // The moment the cursor stays at while it moves between channels; null = now.
  DateTime? _at;
  List<Channel> _channels = [];
  bool _loading = true;
  // Programme data still on its way while the channel list is already usable.
  bool _guideLoading = true;
  Settings _settings = Settings();

  late DateTime _windowStart;
  late DateTime _windowEnd;

  double get _totalWidth =>
      _windowEnd.difference(_windowStart).inMinutes * pxPerMin;

  _GuideRow? get _curRow {
    if (_navRows.isEmpty || _sel < 0 || _sel >= _navRows.length) return null;
    final item = _items[_navRows[_sel]];
    return item is _RowItem ? item.row : null;
  }

  /// The programme under the cursor.
  @visibleForTesting
  String? get focusedTitle {
    final programs = _curRow?.programs ?? const [];
    return _col < programs.length ? programs[_col].title : null;
  }

  @override
  void initState() {
    super.initState();
    _computeWindow();
    _vBody.addListener(() {
      if (_vLeft.hasClients && _vLeft.offset != _vBody.offset) {
        _vLeft.jumpTo(_vBody.offset);
      }
    });
    _searchFocus.onKeyEvent = (node, event) {
      if (event is! KeyDownEvent) return KeyEventResult.ignored;
      final k = event.logicalKey;
      // OK (re)opens the keyboard — this box won't show it on focus alone.
      if (k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.gameButtonA) {
        SystemChannels.textInput.invokeMethod('TextInput.show');
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.arrowDown) {
        _searchFocus.unfocus();
        _focusNode.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
    _load();
    epgRevision.addListener(_onNewGuide);
    _clock = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted && !_loading) setState(() {});
    });
  }

  // The visible time span, half-hour aligned around "now". Starts 6 hours in
  // the past so recent programmes are reachable from here: pressing OK on one
  // that already ended opens it in the archive. One hour (the old value) made
  // the guide almost useless for catchup.
  //
  // Aligned in the *display* timezone — the one the header labels use. Flooring
  // in the device zone instead puts the half-hour marks at :15/:45 whenever the
  // two differ by a non-whole hour.
  void _computeWindow() {
    final now = epgNow();
    final shown = epgLocal(now);
    final intoSlot = Duration(
      minutes: shown.minute % 30,
      seconds: shown.second,
      milliseconds: shown.millisecond,
      microseconds: shown.microsecond,
    );
    _windowStart = now.subtract(intoSlot).subtract(const Duration(hours: 6));
    _windowEnd = _windowStart.add(const Duration(hours: 36));
  }

  @override
  void dispose() {
    epgRevision.removeListener(_onNewGuide);
    _debounce?.cancel();
    _clock?.cancel();
    _h.dispose();
    _vBody.dispose();
    _vLeft.dispose();
    _focusNode.dispose();
    _searchFocus.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  static Future<(Settings, List<Channel>)> _fromDatabase() async {
    final settings = await SettingsService.getSettings();
    final sources = await Sql.getEnabledSourcesMinimal();
    final channels = await Sql.getLivestreams(
      sources.map((x) => x.id).toList(),
    );
    return (settings, channels);
  }

  String get _epgUrl =>
      _settings.extendedArchive ? archiveEpgUrl : _settings.epgUrl.trim();

  Future<void> _load() async {
    await Error.tryAsyncNoLoading(() async {
      await ArchiveStatus.ensureLoaded();
      final (settings, channels) =
          await (widget.loadChannels ?? _fromDatabase)();
      _settings = settings;
      _channels = channels;
      // 1) Channels go up straight away, with whatever is parsed already. The
      //    guide itself is a 40 MB feed that takes tens of seconds to fetch and
      //    parse on a TV box; the screen must not be a mute spinner until then —
      //    it would read as a hang.
      _applyGuide(await fetchAllPrograms(_epgUrl, cachedOnly: true));
      // 2) Then the shared fetch: it returns the disk copy when one exists and
      //    refreshes a stale one in the background, so this is usually instant.
      _applyGuide(await fetchAllPrograms(_epgUrl));
    }, context);
    if (mounted && (_loading || _guideLoading)) {
      setState(() {
        _loading = false;
        _guideLoading = false;
      });
    }
  }

  // A newer guide came in while an older one was on screen.
  Future<void> _onNewGuide() async {
    if (_loading || _guideLoading) return; // [_load] is about to show it
    final guide = await fetchAllPrograms(_epgUrl, cachedOnly: true);
    if (guide.isNotEmpty) _applyGuide(guide);
  }

  // Builds the rows from a guide and swaps them in. Called with the cached guide
  // and again when a newer one arrives; the channel under the cursor, its place
  // in time and the search survive that.
  void _applyGuide(Map<String, List<EpgProgram>> programsByName) {
    if (!mounted) return;
    // The EPG fetch is also what measures the device's clock error, so
    // re-align the window now that it is known — on a box with a bad clock
    // the window built in initState would be off by that much.
    _computeWindow();
    final rows = <_GuideRow>[];
    for (final c in _channels) {
      // Skip channels in hidden or PIN-locked (parental) categories — the
      // Guide has no per-row unlock, so locked content stays out of it.
      if (_settings.hiddenCategories.contains(c.group)) continue;
      if (_settings.categoryPins[c.group]?.isNotEmpty ?? false) continue;
      // Keep only what the grid can actually show. With the extended archive
      // the guide holds a week of past programmes per channel; without this
      // every row would build ~150 off-screen blocks at negative offsets.
      final progs = epgProgramsBetween(
        epgProgramsFor(programsByName, c.name),
        _windowStart,
        _windowEnd,
      );
      rows.add(_GuideRow(c, progs));
    }
    rows.sort((a, b) {
      final g = (a.channel.group ?? '').compareTo(b.channel.group ?? '');
      return g != 0 ? g : a.channel.name.compareTo(b.channel.name);
    });
    final channelId = _curRow?.channel.id;
    setState(() {
      _allRows = rows;
      _buildItems(_searchCtrl.text);
      final again = _navRows.indexWhere(
        (i) => (_items[i] as _RowItem).row.channel.id == channelId,
      );
      if (channelId != null && again >= 0) _sel = again;
      _col = _colByTime(_curRow, _at ?? epgNow());
      _loading = false;
    });
    _focusInitial();
  }

  void _buildItems(String query) {
    final q = query.trim().toLowerCase();
    final filtered = q.isEmpty
        ? _allRows
        : _allRows
              .where((r) => r.channel.name.toLowerCase().contains(q))
              .toList();
    final items = <_Item>[];
    String? lastGroup;
    for (final r in filtered) {
      final g = (r.channel.group ?? '').trim();
      if (g != lastGroup) {
        items.add(_HeaderItem(g.isEmpty ? "" : g));
        lastGroup = g;
      }
      items.add(_RowItem(r));
    }
    _items = items;
    _navRows = [
      for (var i = 0; i < _items.length; i++)
        if (_items[i] is _RowItem) i,
    ];
    _sel = 0;
    _col = _colByTime(_curRow, _at ?? epgNow());
  }

  void _focusInitial() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToFocused());
  }

  // Index of the programme airing at [t] in [row] (falls back to the last one
  // that already started, then to 0). Empty rows return 0.
  int _colByTime(_GuideRow? row, DateTime t) {
    final progs = row?.programs ?? const [];
    if (progs.isEmpty) return 0;
    var idx = progs.indexWhere(
      (p) => !p.start.isAfter(t) && p.stop.isAfter(t),
    );
    if (idx < 0) idx = progs.lastIndexWhere((p) => !p.start.isAfter(t));
    return idx < 0 ? 0 : idx;
  }

  // Moves to another programme of the same channel. From then on the cursor stays
  // at its middle: going by its start, every step up or down could slip into the
  // programme before, and a few channels further "now" had become an hour ago.
  void _moveInTime(int delta) {
    final progs = _curRow?.programs ?? const [];
    final to = _col + delta;
    if (to < 0 || to >= progs.length) return;
    final p = progs[to];
    final now = epgNow();
    setState(() {
      _col = to;
      _at = !p.start.isAfter(now) && p.stop.isAfter(now)
          ? null
          : DateTime.fromMillisecondsSinceEpoch(
              (p.startMs + p.stopMs) ~/ 2,
              isUtc: true,
            );
    });
    _scrollToFocused();
  }

  void _moveToRow(int delta) {
    setState(() {
      _sel += delta;
      _col = _colByTime(_curRow, _at ?? epgNow());
    });
    _scrollToFocused();
  }

  void _scrollToFocused() {
    if (_navRows.isEmpty) return;
    const animate = Duration(milliseconds: 200);
    final itemIndex = _navRows[_sel];
    if (_vBody.hasClients) {
      final maxV = _vBody.position.maxScrollExtent;
      final vTarget = (itemIndex * rowHeight - 2 * rowHeight)
          .clamp(0.0, maxV)
          .toDouble();
      _vBody.animateTo(vTarget, duration: animate, curve: Curves.easeOut);
    }
    final progs = _curRow?.programs ?? const [];
    if (_h.hasClients && _col >= 0 && _col < progs.length) {
      final maxH = _h.position.maxScrollExtent;
      final x = progs[_col].start.difference(_windowStart).inMinutes * pxPerMin;
      final hTarget = (x - labelWidth).clamp(0.0, maxH).toDouble();
      _h.animateTo(hTarget, duration: animate, curve: Curves.easeOut);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_navRows.isEmpty) return KeyEventResult.ignored;
    final k = event.logicalKey;
    if (k == LogicalKeyboardKey.arrowDown) {
      if (_sel < _navRows.length - 1) _moveToRow(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp) {
      if (_sel > 0) {
        _moveToRow(-1);
      } else {
        _searchFocus.requestFocus(); // top row -> search box
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      _moveInTime(1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowLeft) {
      _moveInTime(-1);
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.mediaPlayPause) {
      _openFocused();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _openFocused() {
    final row = _curRow;
    if (row == null) return;
    // Channels with no EPG (or no programme at the cursor) just play live.
    if (_col < 0 || _col >= row.programs.length) {
      _play(row.channel, null);
      return;
    }
    _openProgram(row, _col);
  }

  // Plays the programme at [index]: live when it is on air, from the archive
  // when it is in the past and the provider keeps one, with a message when it
  // does not. Shared by the D-pad OK and by tapping a block, so the guide also
  // works on phones and tablets.
  void _openProgram(_GuideRow row, int index) {
    if (index < 0 || index >= row.programs.length) return;
    final p = row.programs[index];
    final now = epgNow();
    if (p.start.isAfter(now)) return; // future programme — nothing to play yet
    final isLive = p.stop.isAfter(now);
    // A past programme on a channel the provider keeps no archive for would
    // open an empty stream — play it live instead of showing a black screen.
    final archive = !isLive && row.channel.hasCatchup;
    if (!isLive && !archive) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(S.of(context).noArchiveForChannel),
          duration: const Duration(seconds: 2),
        ),
      );
    }
    _play(row.channel, archive ? p.start : null);
  }

  void _play(Channel channel, DateTime? archiveStart) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => Player(
          channel: channel,
          settings: _settings,
          archiveStart: archiveStart,
        ),
      ),
    );
  }

  void _onSearch(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 350), () {
      _at = null;
      setState(() => _buildItems(value));
      if (_vBody.hasClients) _vBody.jumpTo(0);
      // Align the horizontal scroll with the now-playing column of the top row.
      _focusInitial();
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Column(
          children: [
            _searchBar(),
            if (_guideLoading && !_loading) _loadingBanner(),
            Expanded(
              child: Focus(
                focusNode: _focusNode,
                autofocus: true,
                onKeyEvent: _onKey,
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(color: Colors.white),
                      )
                    : _items.isEmpty
                    ? Center(
                        child: Text(
                          S.of(context).noGuideData,
                          style: const TextStyle(color: Colors.white70),
                        ),
                      )
                    : _buildGrid(),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _loadingBanner() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
      child: Row(
        children: [
          const SizedBox(
            width: 14,
            height: 14,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Colors.white70,
            ),
          ),
          const SizedBox(width: 10),
          Text(
            S.of(context).loadingGuide,
            style: const TextStyle(color: Colors.white70, fontSize: 12),
          ),
        ],
      ),
    );
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
      child: TextField(
        controller: _searchCtrl,
        focusNode: _searchFocus,
        style: const TextStyle(color: Colors.white),
        textInputAction: TextInputAction.search,
        onChanged: _onSearch,
        onSubmitted: (_) => _focusNode.requestFocus(),
        decoration: InputDecoration(
          isDense: true,
          hintText: S.of(context).searchChannels,
          hintStyle: const TextStyle(color: Colors.white38),
          prefixIcon: const Icon(Icons.search, color: Colors.white54),
          filled: true,
          fillColor: Colors.white10,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(8),
            borderSide: BorderSide.none,
          ),
        ),
      ),
    );
  }

  Widget _buildGrid() {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: labelWidth,
          child: Column(
            children: [
              SizedBox(height: headerHeight, child: Container(color: Colors.black)),
              Expanded(
                child: ListView.builder(
                  controller: _vLeft,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: _items.length,
                  itemExtent: rowHeight,
                  itemBuilder: (_, i) => _leftCell(i),
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            controller: _h,
            child: SizedBox(
              width: _totalWidth,
              child: Column(
                children: [
                  SizedBox(height: headerHeight, child: _timeHeader()),
                  Expanded(
                    child: Stack(
                      children: [
                        ListView.builder(
                          controller: _vBody,
                          itemCount: _items.length,
                          itemExtent: rowHeight,
                          itemBuilder: (_, i) => _bodyCell(i),
                        ),
                        _nowLine(),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _leftCell(int i) {
    final item = _items[i];
    if (item is _HeaderItem) {
      final label = item.name.isEmpty ? S.of(context).other : item.name;
      return Container(
        decoration: BoxDecoration(
          // Colour-code each category by name.
          gradient: categoryGradient(label),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        alignment: Alignment.centerLeft,
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 13,
            fontWeight: FontWeight.bold,
          ),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    final focused = _navRows.isNotEmpty && i == _navRows[_sel];
    final row = (item as _RowItem).row;
    return GestureDetector(
      // Tap the channel name = watch it live (touch layouts).
      behavior: HitTestBehavior.opaque,
      onTap: () => _play(row.channel, null),
      child: Container(
        decoration: BoxDecoration(
          // Bright, clearly visible highlight for the focused channel.
          color: focused ? Colors.blue.shade600 : Colors.transparent,
          border: Border(
            bottom: const BorderSide(color: Colors.white10),
            right: const BorderSide(color: Colors.white24),
            left: focused
                ? const BorderSide(color: Colors.yellowAccent, width: 4)
                : BorderSide.none,
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        alignment: Alignment.centerLeft,
        child: Row(
          children: [
            // How opening a recording went last time: a small clock when it
            // played, a crossed calendar when it did not.
            if (ArchiveStatus.cached(row.channel) == true)
              const Padding(
                padding: EdgeInsets.only(right: 6),
                child: Icon(Icons.history, size: 14, color: Colors.white30),
              )
            else if (ArchiveStatus.isKnownNoArchive(row.channel))
              const Padding(
                padding: EdgeInsets.only(right: 6),
                child: Icon(
                  Icons.event_busy,
                  size: 14,
                  color: Colors.white38,
                ),
              ),
            Expanded(
              child: Text(
                row.channel.name,
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: focused ? FontWeight.bold : FontWeight.normal,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _bodyCell(int i) {
    final item = _items[i];
    if (item is _HeaderItem) {
      final label = item.name.isEmpty ? S.of(context).other : item.name;
      return SizedBox(
        width: _totalWidth,
        height: rowHeight,
        child: Container(
          color: categoryColor(label).withValues(alpha: 0.25),
        ),
      );
    }
    final row = (item as _RowItem).row;
    final isFocusedRow = _navRows.isNotEmpty && i == _navRows[_sel];
    final children = <Widget>[];
    double x(DateTime t) => t.difference(_windowStart).inMinutes * pxPerMin;
    for (var j = 0; j < row.programs.length; j++) {
      final p = row.programs[j];
      // A show that began before the window starts at its left edge, so its
      // title is readable instead of scrolled off to negative x.
      final left = x(p.start) < 0 ? 0.0 : x(p.start);
      var width = x(p.stop) - left;
      // Very short slots get a minimum width to stay focusable — but never so
      // wide that they cover the next programme.
      final next = j + 1 < row.programs.length
          ? x(row.programs[j + 1].start)
          : double.infinity;
      if (width < 24) width = (next - left).clamp(width, 24).toDouble();
      if (width < 2) width = 2; // still visible when it has the focus
      final focused = isFocusedRow && j == _col;
      children.add(
        Positioned(
          left: left,
          top: 3,
          bottom: 3,
          width: width,
          child: GestureDetector(
            // Tap = play, so the grid is usable without a D-pad.
            onTap: () => _openProgram(row, j),
            child: Container(
              decoration: BoxDecoration(
                color: focused ? Colors.blue : Colors.white10,
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: focused ? Colors.white : Colors.white24,
                  width: focused ? 2 : 1,
                ),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              alignment: Alignment.centerLeft,
              child: Text(
                p.title.isEmpty ? "—" : p.title,
                style: const TextStyle(color: Colors.white, fontSize: 12),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      );
    }
    return SizedBox(
      width: _totalWidth,
      height: rowHeight,
      child: Stack(children: children),
    );
  }

  Widget _timeHeader() {
    final marks = <Widget>[];
    var t = _windowStart;
    while (t.isBefore(_windowEnd)) {
      final left = t.difference(_windowStart).inMinutes * pxPerMin;
      // Device-local time, so the header matches the clock on the wall and the
      // red "now" marker lines up with the label next to it.
      final label = epgLocal(t.toUtc());
      marks.add(
        Positioned(
          left: left,
          top: 4,
          child: Text(
            "${label.hour.toString().padLeft(2, '0')}:${label.minute.toString().padLeft(2, '0')}",
            style: const TextStyle(color: Colors.white60, fontSize: 12),
          ),
        ),
      );
      t = t.add(const Duration(minutes: 30));
    }
    return Stack(children: marks);
  }

  Widget _nowLine() {
    final now = epgNow();
    if (now.isBefore(_windowStart) || now.isAfter(_windowEnd)) {
      return const SizedBox.shrink();
    }
    final left = now.difference(_windowStart).inMinutes * pxPerMin;
    return Positioned(
      left: left,
      top: 0,
      bottom: 0,
      child: Container(width: 2, color: Colors.redAccent),
    );
  }
}
