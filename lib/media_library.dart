import 'dart:async';
import 'dart:math' show max, min;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:open_tv/backend/film_place.dart';
import 'package:open_tv/backend/logo_cache.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/media_recent.dart';
import 'package:open_tv/backend/portal_sync.dart';
import 'package:open_tv/backend/settings_service.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/l10n/strings.dart';
import 'package:open_tv/film_bar.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/id_data.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/player.dart';
import 'package:open_tv/select_dialog.dart';

/// The provider's film library: categories and genres on top, posters below.
class MediaLibrary extends StatefulWidget {
  /// Given in tests; otherwise read from the settings.
  final MediaPortal? portal;
  const MediaLibrary({super.key, this.portal});

  @override
  State<MediaLibrary> createState() => _MediaLibraryState();
}

class _MediaLibraryState extends State<MediaLibrary> {
  MediaPortal? _portal;
  bool _ready = false; // the saved key has been looked up
  List<PortalItem> _categories = const [];
  List<PortalItem> _genres = const [];
  List<PortalItem> _years = const [];
  List<PortalItem> _recent = const [];
  int _category = 0;
  // Either of them covers the whole library, whatever the section.
  PortalItem? _genre;
  PortalItem? _year;
  bool _showRecent = false;
  String _query = '';

  final List<PortalItem> _items = [];
  Map<String, dynamic>? _next;
  bool _loading = false;
  Object? _error;
  // Answers to a list that has been left meanwhile are dropped.
  int _request = 0;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _start();
  }

  @override
  void dispose() {
    _scroll.dispose();
    if (widget.portal == null) _portal?.close();
    super.dispose();
  }

  Future<void> _start() async {
    var portal = widget.portal;
    if (portal == null) {
      try {
        portal = await MediaPortal.saved();
        if (portal == null) {
          // The key may have been given out a minute ago.
          await PortalSync.refresh().timeout(
            const Duration(seconds: 5),
            onTimeout: () {},
          );
          portal = await MediaPortal.saved();
        }
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _portal = portal;
      _ready = true;
    });
    if (portal != null) await _loadMenu();
  }

  Future<void> _loadMenu() async {
    final portal = _portal!;
    final request = ++_request;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final menu = await portal.menu();
      if (!mounted || request != _request) return;
      _categories = [
        for (final i in menu.items)
          if (i.kind == PortalKind.category) i,
      ];
      _genres = menu.genres;
      _years = menu.years;
      _recent = await MediaRecent.load();
      if (!mounted || request != _request) return;
      _category = 0;
      _pickNothing();
      await _loadList();
    } catch (e) {
      if (mounted && request == _request) {
        setState(() {
          _loading = false;
          _error = e;
        });
      }
    }
  }

  bool get _filtered => _genre != null || _year != null;

  void _pickNothing() {
    _genre = null;
    _year = null;
    _query = '';
    _showRecent = false;
  }

  Future<void> _loadList() async {
    _items.clear();
    _next = null;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    if (_showRecent) {
      _request++; // whatever was still on its way
      setState(() {
        _items.addAll(_recent);
        _loading = false;
        _error = null;
      });
    } else if (_query.isNotEmpty) {
      await _load({'cmd': 'search', 'query': _query});
    } else if (_filtered) {
      await _load({...?_genre?.request, ...?_year?.request});
    } else if (_categories.isNotEmpty) {
      await _load({..._categories[_category].request});
    } else {
      setState(() => _loading = false);
    }
  }

  Future<void> _load(Map<String, dynamic> what) async {
    final request = ++_request;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final page = await _portal!.open(what);
      if (!mounted || request != _request) return;
      setState(() {
        _items.addAll(page.items);
        // An empty page that promises another one would be asked for for ever.
        _next = page.items.isEmpty ? null : page.next;
        _loading = false;
      });
    } catch (e) {
      if (!mounted || request != _request) return;
      setState(() {
        _loading = false;
        _error = e;
        if (_items.isNotEmpty) _next = what; // the same page again
      });
    }
  }

  void _onScroll() {
    if (_scroll.position.extentAfter < 900) _more();
  }

  void _more() {
    final next = _next;
    if (next == null || _loading) return;
    _load(next);
  }

  // The key was turned down: perhaps a new one is waiting on our server.
  Future<void> _renewKey() async {
    setState(() {
      _error = null;
      _loading = true;
      _ready = false;
    });
    if (widget.portal == null) {
      await PortalSync.refresh();
      if (!mounted) return;
      _portal?.close();
    }
    await _start();
  }

  void _retry() {
    if (_categories.isEmpty) {
      _loadMenu();
    } else if (_items.isEmpty) {
      _loadList();
    } else {
      _more();
    }
  }

  Future<void> _askSearch() async {
    final s = S.of(context);
    final controller = TextEditingController(text: _query);
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(s.mediaSearch),
        content: TextField(
          controller: controller,
          autofocus: true,
          textInputAction: TextInputAction.search,
          onSubmitted: (v) => Navigator.of(ctx).pop(v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(s.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(controller.text),
            child: Text(s.ok),
          ),
        ],
      ),
    );
    if (text == null || !mounted) return;
    setState(() {
      _pickNothing();
      _query = text.trim();
    });
    await _loadList();
  }

  Future<void> _askFilter(
    String title,
    List<PortalItem> options,
    PortalItem? current,
    void Function(PortalItem?) pick,
  ) async {
    final s = S.of(context);
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => SelectDialog(
        title: title,
        selected: current == null ? 0 : options.indexOf(current) + 1,
        action: (id) => Navigator.of(ctx).pop(id),
        data: [
          IdData(id: 0, data: s.all),
          for (final (i, o) in options.indexed)
            IdData(id: i + 1, data: _capitalized(o.title)),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      _query = '';
      _showRecent = false;
      pick(picked == 0 ? null : options[picked - 1]);
    });
    await _loadList();
  }

  void _pickCategory(int index) {
    setState(() {
      _pickNothing();
      _category = index;
    });
    _loadList();
  }

  void _pickRecent() {
    setState(() {
      _pickNothing();
      _showRecent = true;
    });
    _loadList();
  }

  void _open(PortalItem item) {
    if (item.kind == PortalKind.category) {
      _items.clear();
      _load(item.request);
      return;
    }
    _openDetails(item);
  }

  Future<void> _openDetails(PortalItem item) async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MediaDetails(portal: _portal!, item: item),
      ),
    );
    final recent = await MediaRecent.load();
    if (mounted) setState(() => _recent = recent);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      body: SafeArea(
        child: !_ready
            ? const Center(child: CircularProgressIndicator())
            : _portal == null
            ? _Message(
                icon: Icons.lock_outline,
                text: s.mediaNoKey,
                action: s.mediaRetry,
                onAction: _renewKey,
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _bar(s),
                  Expanded(child: _grid(s)),
                ],
              ),
      ),
    );
  }

  Widget _bar(S s) {
    final searching = _query.isNotEmpty;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
      child: Row(
        children: [
          Text(
            s.mediaLibrary,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold),
          ),
          const SizedBox(width: 16),
          _Chip(
            icon: Icons.search,
            label: searching ? _query : s.mediaSearch,
            selected: searching,
            onTap: _askSearch,
          ),
          if (_genres.isNotEmpty)
            _Chip(
              icon: Icons.filter_list,
              label: _genre?.title ?? s.mediaGenre,
              selected: _genre != null,
              onTap: () => _askFilter(
                s.mediaGenre,
                _genres,
                _genre,
                (g) => _genre = g,
              ),
            ),
          if (_years.isNotEmpty)
            _Chip(
              icon: Icons.calendar_month,
              label: _year?.title ?? s.mediaYear,
              selected: _year != null,
              onTap: () =>
                  _askFilter(s.mediaYear, _years, _year, (y) => _year = y),
            ),
          if (_recent.isNotEmpty)
            _Chip(
              icon: Icons.history,
              label: s.mediaRecent,
              selected: _showRecent,
              onTap: _pickRecent,
            ),
          for (var i = 0; i < _categories.length; i++)
            _Chip(
              label: _capitalized(_categories[i].title),
              selected:
                  !searching &&
                  !_filtered &&
                  !_showRecent &&
                  i == _category,
              autofocus: i == 0,
              onTap: () => _pickCategory(i),
            ),
        ],
      ),
    );
  }

  Widget _grid(S s) {
    if (_items.isEmpty) {
      if (_loading) return const Center(child: CircularProgressIndicator());
      final e = _error;
      if (e != null) {
        final refused = e is PortalException && e.refused;
        return _Message(
          icon: refused ? Icons.lock_outline : Icons.cloud_off,
          text: refused ? s.mediaRefused : s.mediaUnavailable,
          action: s.mediaRetry,
          onAction: refused ? _renewKey : _retry,
        );
      }
      return Center(child: Text(s.mediaNothing));
    }
    final more = _loading || _error != null;
    return GridView.builder(
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 170,
        mainAxisExtent: 284,
        crossAxisSpacing: 12,
        mainAxisSpacing: 12,
      ),
      itemCount: _items.length + (more ? 1 : 0),
      itemBuilder: (_, i) {
        if (i == _items.length) {
          return Center(
            child: _error == null
                ? const CircularProgressIndicator()
                : TextButton(onPressed: _retry, child: Text(s.mediaRetry)),
          );
        }
        return _PosterCard(item: _items[i], onTap: () => _open(_items[i]));
      },
    );
  }
}

String _capitalized(String s) =>
    s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

/// One film or one season: poster, description, "watch" or the episodes.
class MediaDetails extends StatefulWidget {
  final MediaPortal portal;
  final PortalItem item;
  const MediaDetails({super.key, required this.portal, required this.item});

  @override
  State<MediaDetails> createState() => _MediaDetailsState();
}

class _MediaDetailsState extends State<MediaDetails> {
  List<PortalItem>? _episodes;
  PortalFilm? _film;
  Object? _error;
  // Where each film or episode was left off, by id.
  final Map<int, int> _positions = {};
  final _nextKey = GlobalKey();

  bool get _isSeries => widget.item.kind == PortalKind.series;

  @override
  void initState() {
    super.initState();
    if (_isSeries) {
      _loadEpisodes();
    } else {
      _loadPositions([widget.item]);
      _loadFilm();
    }
  }

  Future<void> _loadFilm() async {
    if (widget.item.request.isEmpty) return;
    try {
      final film = await widget.portal.film(widget.item);
      if (mounted) setState(() => _film = film);
    } catch (_) {
      // Only extras: the film plays without them.
    }
  }

  Future<void> _loadEpisodes() async {
    setState(() => _error = null);
    try {
      final page = await widget.portal.open(widget.item.request);
      if (!mounted) return;
      await _loadPositions(page.items);
      if (!mounted) return;
      setState(() => _episodes = page.items);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final next = _nextKey.currentContext;
        if (next != null && next.mounted) {
          Scrollable.ensureVisible(next, alignment: 0.5);
        }
      });
    } catch (e) {
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _loadPositions(List<PortalItem> items) async {
    try {
      for (final i in items) {
        _positions[i.id] = await Sql.getPosition(_playerId(i)) ?? 0;
      }
    } catch (_) {}
    if (mounted) setState(() {});
  }

  // Films of the library are not in the database. A negative id keeps their
  // saved positions apart from those of the playlist.
  static int _playerId(PortalItem i) => -i.id;

  Channel _channel(PortalItem item) => Channel(
    id: _playerId(item),
    name: _isSeries ? '${widget.item.title} ${item.title}' : item.title,
    image: widget.item.poster,
    url: _film?.url ?? item.url,
    mediaType: MediaType.movie,
    sourceId: Channel.portalSource,
    favorite: false,
    catchupDays: 0,
  );

  Future<void> _playFromStart(PortalItem item) async {
    try {
      await Sql.setPosition(_playerId(item), 0);
    } catch (_) {}
    if (mounted) await _play(item);
  }

  Future<void> _play(PortalItem item) async {
    if (item.kind != PortalKind.film) {
      // A season inside a series: one level further down.
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => MediaDetails(portal: widget.portal, item: item),
        ),
      );
      return;
    }
    Settings settings;
    try {
      settings = await SettingsService.getSettings();
    } catch (_) {
      settings = Settings();
    }
    if (!mounted) return;
    unawaited(MediaRecent.add(widget.item));
    // The player goes from one episode to the next by itself.
    final all = [
      for (final i in _episodes ?? [item])
        if (i.kind == PortalKind.film) i,
    ];
    final playlist = [for (final i in all) _channel(i)];
    final index = max(0, all.indexOf(item));
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => Player(
          settings: settings,
          channel: playlist[index],
          playlist: playlist,
          playlistIndex: index,
        ),
      ),
    );
    // The player writes the position on its way out, without waiting for it.
    await Future<void>.delayed(const Duration(milliseconds: 400));
    if (mounted) await _loadPositions(_episodes ?? [widget.item]);
  }

  String? _left(PortalItem i) {
    final sec = _positions[i.id] ?? 0;
    if (sec < 30) return null;
    return filmTime(Duration(seconds: sec));
  }

  bool _seen(PortalItem i) => _positions[i.id] == seenToTheEnd;

  // Where the viewer goes on: the episode left halfway, else the one after the
  // last seen.
  int _nextEpisode(List<PortalItem> episodes) {
    final half = episodes.lastIndexWhere((e) => _left(e) != null);
    final seen = episodes.lastIndexWhere(_seen);
    return half > seen ? half : min(seen + 1, episodes.length - 1);
  }

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    final item = widget.item;
    final facts = [
      if (item.year > 0) '${item.year}',
      if (item.minutes > 0) s.minutesLabel(item.minutes),
      if (item.rating > 0) '★ ${item.rating.toStringAsFixed(1)}',
      if (item.imdb > 0) 'IMDb ${item.imdb.toStringAsFixed(1)}',
      if (item.age > 0) '${item.age}+',
      if (item.uhd) '4K' else if (item.fullHd) '1080p',
      if (!_isSeries && _seen(item)) s.mediaSeen,
    ].join('  ·  ');
    final audio = _film?.audio ?? const [];
    return Scaffold(
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Wrap(
            spacing: 28,
            runSpacing: 20,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: SizedBox(
                  width: 220,
                  height: 320,
                  child: _Poster(item.poster),
                ),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 620),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      item.title,
                      style: const TextStyle(
                        fontSize: 28,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    if (facts.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          facts,
                          style: const TextStyle(color: Colors.white70),
                        ),
                      ),
                    if (audio.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          s.mediaAudio(audio.join(', ')),
                          style: const TextStyle(color: Colors.white70),
                        ),
                      ),
                    const SizedBox(height: 18),
                    if (!_isSeries)
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        children: [
                          FilledButton.icon(
                            autofocus: true,
                            icon: const Icon(Icons.play_arrow),
                            label: Text(
                              _left(item) == null
                                  ? s.mediaWatch
                                  : s.mediaContinue(_left(item)!),
                            ),
                            onPressed: () => _play(item),
                          ),
                          if (_left(item) != null)
                            OutlinedButton.icon(
                              icon: const Icon(Icons.replay),
                              label: Text(s.mediaFromStart),
                              onPressed: () => _playFromStart(item),
                            ),
                        ],
                      ),
                    if (item.description.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 18),
                        child: Text(
                          item.description,
                          style: const TextStyle(fontSize: 15, height: 1.4),
                        ),
                      ),
                    if (_isSeries) ..._episodeList(s),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _episodeList(S s) {
    final episodes = _episodes;
    if (_error != null) {
      return [
        const SizedBox(height: 18),
        Text(s.mediaUnavailable),
        TextButton(
          autofocus: true,
          onPressed: _loadEpisodes,
          child: Text(s.mediaRetry),
        ),
      ];
    }
    if (episodes == null) {
      return const [
        SizedBox(height: 24),
        Center(child: CircularProgressIndicator()),
      ];
    }
    final next = episodes.isEmpty ? 0 : _nextEpisode(episodes);
    return [
      const SizedBox(height: 18),
      for (var i = 0; i < episodes.length; i++)
        ListTile(
          key: i == next ? _nextKey : null,
          autofocus: i == next,
          leading: _seen(episodes[i])
              ? const Icon(Icons.check_circle, color: Colors.white38)
              : const Icon(Icons.play_circle_outline),
          title: Text(episodes[i].title),
          subtitle: _left(episodes[i]) == null
              ? null
              : Text(s.mediaContinue(_left(episodes[i])!)),
          onTap: () => _play(episodes[i]),
        ),
    ];
  }
}

class _Poster extends StatelessWidget {
  final String? url;
  const _Poster(this.url);

  @override
  Widget build(BuildContext context) {
    const empty = ColoredBox(
      color: Color(0xFF1D2429),
      child: Center(child: Icon(Icons.movie, size: 48, color: Colors.white24)),
    );
    final u = url;
    if (u == null) return empty;
    return CachedNetworkImage(
      imageUrl: u,
      cacheManager: PosterCache.instance,
      // Decoded no larger than it is drawn: a grid of full-size posters is what
      // a 2 GB box runs out of memory on.
      memCacheWidth: 260,
      fit: BoxFit.cover,
      placeholder: (_, _) => empty,
      errorWidget: (_, _, _) => empty,
    );
  }
}

class _PosterCard extends StatefulWidget {
  final PortalItem item;
  final VoidCallback onTap;
  const _PosterCard({required this.item, required this.onTap});

  @override
  State<_PosterCard> createState() => _PosterCardState();
}

class _PosterCardState extends State<_PosterCard> {
  bool _focused = false;

  void _onFocus(bool focused) {
    setState(() => _focused = focused);
    if (focused) {
      Scrollable.ensureVisible(
        context,
        alignment: 0.5,
        duration: const Duration(milliseconds: 150),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: widget.onTap,
      onFocusChange: _onFocus,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Container(
              width: double.infinity,
              foregroundDecoration: BoxDecoration(
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: _focused ? Colors.white : Colors.transparent,
                  width: 3,
                ),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    _Poster(item.poster),
                    if (item.rating > 0)
                      Align(
                        alignment: Alignment.topLeft,
                        child: Container(
                          margin: const EdgeInsets.all(6),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.75),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            item.rating.toStringAsFixed(1),
                            style: const TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 38,
            child: Text(
              item.title,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13,
                height: 1.3,
                color: _focused ? Colors.white : Colors.white70,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Chip extends StatelessWidget {
  final String label;
  final IconData? icon;
  final bool selected;
  final bool autofocus;
  final VoidCallback onTap;
  const _Chip({
    required this.label,
    required this.onTap,
    this.icon,
    this.selected = false,
    this.autofocus = false,
  });

  @override
  Widget build(BuildContext context) {
    final style = ButtonStyle(
      side: WidgetStateProperty.resolveWith(
        (states) => BorderSide(
          color: states.contains(WidgetState.focused)
              ? Colors.white
              : Colors.white24,
          width: states.contains(WidgetState.focused) ? 2.5 : 1,
        ),
      ),
      backgroundColor: WidgetStatePropertyAll(
        selected ? Colors.blue.shade800 : Colors.transparent,
      ),
      foregroundColor: const WidgetStatePropertyAll(Colors.white),
    );
    return Padding(
      padding: const EdgeInsets.only(right: 8),
      child: icon == null
          ? OutlinedButton(
              style: style,
              autofocus: autofocus,
              onPressed: onTap,
              child: Text(label),
            )
          : OutlinedButton.icon(
              style: style,
              icon: Icon(icon, size: 18),
              label: Text(label),
              onPressed: onTap,
            ),
    );
  }
}

class _Message extends StatelessWidget {
  final IconData icon;
  final String text;
  final String action;
  final VoidCallback onAction;
  const _Message({
    required this.icon,
    required this.text,
    required this.action,
    required this.onAction,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 56, color: Colors.white38),
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Text(text, textAlign: TextAlign.center),
            ),
            const SizedBox(height: 20),
            FilledButton(
              autofocus: true,
              onPressed: onAction,
              child: Text(action),
            ),
          ],
        ),
      ),
    );
  }
}
