import 'dart:async';

import 'package:better_player_plus/better_player_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:open_tv/backend/archive.dart';
import 'package:open_tv/backend/archive_status.dart';
import 'package:flutter/services.dart';
import 'package:marquee/marquee.dart';
import 'package:open_tv/backend/epg.dart';
import 'package:open_tv/backend/launch_bridge.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/id_data.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/select_dialog.dart';
import 'package:open_tv/l10n/strings.dart';

class _ControlAction {
  final IconData icon;
  final VoidCallback onTap;
  // Drawn greyed out: the action exists but the channel does not support it.
  final bool dim;
  const _ControlAction(this.icon, this.onTap, {this.dim = false});
}

class Player extends StatefulWidget {
  final Channel channel;
  final Settings settings;
  // When set (and the channel is live), start playback in the archive at this
  // moment instead of live — used when picking a past programme from the guide.
  final DateTime? archiveStart;
  // Optional channel list for D-pad up/down zapping. When omitted, the player
  // lazily loads all livestreams of the channel's source.
  final List<Channel>? playlist;
  final int playlistIndex;
  const Player({
    super.key,
    required this.channel,
    required this.settings,
    this.archiveStart,
    this.playlist,
    this.playlistIndex = 0,
  });
  @override
  State<StatefulWidget> createState() => _PlayerState();
}

class _PlayerState extends State<Player> with WidgetsBindingObserver {
  BetterPlayerController? _controller;
  BetterPlayerDataSource? _dataSource;
  bool exiting = false;
  // Inactivity "still watching?" + sleep/wake handling.
  Timer? _inactivityTimer;
  bool _wasPlayingBeforeBackground = false;
  bool _stillWatchingShowing = false;
  // Channel zapping (D-pad up/down).
  late List<Channel> _playlist =
      widget.playlist ?? [widget.channel];
  late int _index = widget.playlistIndex
      .clamp(0, (widget.playlist?.length ?? 1) - 1);
  bool _zapping = false;

  // Custom TV-friendly controls overlay
  bool _controlsVisible = false;
  int _focusedIndex = 2;
  bool _isPlaying = true;
  // ExoPlayer is waiting for data. The player runs without its own controls,
  // so nothing else tells the viewer that a frozen picture is loading, not
  // hung.
  bool _buffering = false;
  bool _archiveMode = false;
  EpgProgram? _currentProgram;
  // Start of the first segment of the current archive stream (archive time,
  // epoch seconds); null when not in the archive. The picture is at this plus
  // [_archiveTrack.played] — see lib/backend/archive.dart for why it can't be
  // taken from the player's position.
  int? _archiveStartEpoch;
  ArchiveTracker? _archiveTrack;
  // The stream [_archiveTrack] belongs to. Until the player has been handed
  // it, the position on screen is still the previous stream's.
  String? _archiveUrl;
  // How far into a fresh archive window the player starts (measured).
  Duration _archiveLead = const Duration(seconds: 30);
  // This channel's segment grid, learnt from the last archive playlist.
  int? _archiveGridMs;
  int? _archiveSegMs;
  // When the picture was paused (by the user, "still watching?" or sleep).
  DateTime? _pausedAt;
  // ±seconds pressed within a moment of each other, applied as one jump.
  int _pendingSeek = 0;
  Timer? _seekDebounce;
  bool _archiveSeeking = false;
  List<EpgProgram>? _programs;
  EpgProgram? _liveProgram; // currently-airing programme (live)
  late bool _isFav = _ch.favorite;

  // Current channel (the zapping cursor).
  Channel get _ch => _playlist[_index];

  // Programme shown in the top marquee: archive programme or live "now".
  String? get _programText =>
      _archiveMode ? _currentProgram?.title : _liveProgram?.title;
  Timer? _hideTimer;
  Timer? _ticker;
  Timer? _watchdog;
  // Last watchdog sample; null right after a (re)load.
  Duration? _lastPos;
  Duration? _lastAhead;
  DateTime _lastProgress = DateTime.now();
  // Whether the current stream has played at all since it was (re)loaded.
  bool _progressSinceSetup = false;
  bool _guideLoadScheduled = false;
  bool _archiveProgramsLoading = false;
  // Whether the provider really serves this channel's archive (null = not asked
  // yet). Filled from the cache on open and by one background probe per channel.
  bool? _archiveOk;
  // Mirrors [_archiveOk] for the open programme sheet, so the "архив доступен"
  // line appears the moment the probe answers, without closing the sheet.
  final ValueNotifier<bool?> _archiveNote = ValueNotifier<bool?>(null);

  void _setArchiveOk(bool? v) {
    _archiveOk = v;
    _archiveNote.value = v;
  }
  // The buffering the current controller's ExoPlayer was created with.
  BetterPlayerBufferingConfiguration? _controllerBuffering;
  bool _reconnecting = false;
  int _reconnectAttempts = 0;
  // True only when the *user* paused. The watchdog must never fight a
  // deliberate pause, but it must still recover a stream that is stopped for
  // any other reason (failed load, fatal decoder error, dead socket).
  bool _userPaused = false;
  bool _backgrounded = false;
  // Bumped on every channel / live-archive switch. A reconnect that was already
  // in flight when the user zapped away must not overwrite the new stream.
  int _session = 0;
  // How long playback may make no progress before the stream is rebuilt.
  // Long enough to let ExoPlayer recover a normal rebuffer on a slow box,
  // short enough that a frozen picture doesn't sit there.
  static const _stallLimit = Duration(seconds: 12);
  // Before the first frame. A cold start on a slow line — playlist, then a
  // whole first segment — easily takes longer than 12 s, and restarting it at
  // 12 s means it never gets to play at all. Hard failures don't wait for
  // this: ExoPlayer reports them as errors, which reconnect on their own.
  static const _startLimit = Duration(seconds: 25);
  // How long a stream load may block the caller (zapping, reconnects). The
  // load itself carries on past this; only the waiting stops.
  static const _setupTimeout = Duration(seconds: 20);
  int _autoBufferSec = 20;
  final List<DateTime> _rebufferTimes = [];
  final FocusNode _focusNode = FocusNode();

  bool get _isLive => _ch.mediaType == MediaType.livestream;
  bool get _isMovie => _ch.mediaType == MediaType.movie;

  Duration get _position =>
      _controller?.videoPlayerController?.value.position ?? Duration.zero;
  Duration get _duration =>
      _controller?.videoPlayerController?.value.duration ?? Duration.zero;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Keep the box/screen awake during playback (some TV boxes ignore the
    // player's own wakelock and fall asleep mid-stream).
    LaunchBridge.setKeepScreenOn(true);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    _init();
    // Grey out the programme button from the first frame when the cache already
    // knows this channel has no archive.
    ArchiveStatus.ensureLoaded().then((_) {
      if (!mounted) return;
      final known = ArchiveStatus.cached(_ch);
      if (known != null && known != _archiveOk) {
        setState(() => _setArchiveOk(known));
      }
    });
    _ticker = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (!mounted || !_controlsVisible) return;
      if (_archiveMode) {
        _syncArchiveProgram();
      } else {
        // The show ended while the controls are up: move on to the next one
        // instead of sitting at 100 % with "0 min left".
        final p = _liveProgram;
        if (p != null && !epgNow().isBefore(p.stop)) _loadLiveProgram();
      }
      setState(() {});
    });
    // Watchdog: restart a stream that stops advancing — a silent freeze, a
    // stream that never produced a first frame, or a player left dead after a
    // fatal error. Covers everything that raises no further error event.
    _watchdog = Timer.periodic(const Duration(seconds: 2), (_) {
      _trackArchive();
      _checkAlive();
    });
    _resetInactivityTimer();
    _markActiveChannel();
    _ensurePlaylist();
    // Whatever the catalog or guide already loaded. The one full load of the
    // session waits until the picture is running (see [_onFirstProgress]).
    _loadLiveProgram();
  }

  // Android is short on memory — typically an hour into a session on a 2 GB
  // box. Hand the parsed guide back rather than let the system push out the
  // video buffers (or kill something else). The disk copy stays, so reopening
  // the guide is still quick.
  @override
  void didHaveMemoryPressure() {
    clearEpgMemoryCache();
  }

  // Remembers the channel currently being watched so "Resume playback" can
  // continue it if the box is powered off mid-stream. Cleared on a normal exit.
  Future<void> _markActiveChannel() async {
    if (!widget.settings.resumePlayback || !_isLive || _archiveMode) return;
    final id = _ch.id;
    if (id != null) await Sql.setSetting('activeChannelId', id.toString());
  }

  // Lazily load the zapping playlist (all livestreams of this source) when the
  // player was opened without one.
  Future<void> _ensurePlaylist() async {
    if (widget.playlist != null || !_isLive) return;
    try {
      final list = await Sql.getLivestreams([_ch.sourceId]);
      final s = widget.settings;
      // Never zap into hidden or parental-locked categories (keep the channel
      // currently being watched regardless).
      list.removeWhere(
        (c) =>
            c.id != _ch.id &&
            (s.hiddenCategories.contains(c.group) ||
                (s.categoryPins[c.group]?.isNotEmpty ?? false)),
      );
      if (!mounted || list.length < 2) return;
      var idx = list.indexWhere((c) => c.id == _ch.id);
      if (idx < 0) idx = 0;
      setState(() {
        _playlist = list;
        _index = idx;
      });
    } catch (_) {}
  }

  // Loads the currently-airing programme title for the live channel. Shown in
  // the top marquee.
  //
  // [cachedOnly] keeps this off the heavy path once the video is running: a
  // guide reload competes with playback for memory, and on a 2 GB box that is
  // what turns a long viewing session into a stutter. The full load runs once,
  // when the player opens; every later refresh reads what is already in RAM.
  Future<void> _loadLiveProgram({bool cachedOnly = true}) async {
    if (!_isLive || _archiveMode) return;
    // Use the same EPG source as the Guide so the live programme always matches.
    final url = widget.settings.extendedArchive
        ? archiveEpgUrl
        : widget.settings.epgUrl.trim();
    if (url.isEmpty) return;
    try {
      final guide = await fetchAllPrograms(url, cachedOnly: cachedOnly);
      final progs = epgProgramsFor(guide, _ch.name);
      final now = epgNow();
      EpgProgram? current;
      for (final p in progs) {
        if (!p.start.isAfter(now) && p.stop.isAfter(now)) {
          current = p;
          break;
        }
      }
      if (mounted) setState(() => _liveProgram = current);
    } catch (_) {}
  }

  // D-pad up/down zaps to the previous/next live channel (with wrap-around).
  Future<void> _zap(int delta) async {
    if (!_isLive || _playlist.length < 2 || _zapping) return;
    _zapping = true;
    _session++; // invalidate any reconnect still in flight for the old channel
    _userPaused = false;
    _reconnectAttempts = 0;
    setState(() {
      _index = (_index + delta) % _playlist.length;
      if (_index < 0) _index += _playlist.length;
      _archiveMode = false;
      _currentProgram = null;
      _archiveStartEpoch = null;
      _archiveTrack = null;
      _pausedAt = null;
      _pendingSeek = 0;
      _seekDebounce?.cancel();
      _programs = null;
      _liveProgram = null;
      _isFav = _ch.favorite;
      // Archive availability is per channel: take what the cache knows about
      // the new one, and let the probe fill it in after the first frame.
      _setArchiveOk(ArchiveStatus.cached(_ch));
      _aspectIdx = 0;
    });
    _toast(_ch.name);
    _resetInactivityTimer();
    _loadLiveProgram();
    try {
      await _setup(_ch.url!, true);
      // Reset any aspect-ratio override carried over from the previous channel.
      final c = _controller;
      if (c != null && mounted) {
        c.setOverriddenFit(BoxFit.fill);
        c.setOverriddenAspectRatio(MediaQuery.of(context).size.aspectRatio);
      }
    } catch (_) {}
    _markActiveChannel();
    _zapping = false;
  }

  // When the box sleeps / app is backgrounded, drop the stream; on wake,
  // reconnect a live channel from the live edge (or just resume otherwise).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      final c = _controller;
      _wasPlayingBeforeBackground = !_isMovie && (c?.isPlaying() ?? false);
      // Stop the watchdog from "recovering" a stream we parked on purpose.
      _backgrounded = true;
      _trackArchive();
      _pausedAt ??= DateTime.now();
      c?.pause();
    } else if (state == AppLifecycleState.resumed) {
      // Read before clearing _backgrounded: the time spent asleep must not
      // count as archive played.
      final archiveAt = _archiveMode && _archiveStartEpoch != null
          ? _archiveNowSec()
          : null;
      _backgrounded = false;
      _lastProgress = DateTime.now();
      _resetInactivityTimer();
      if (_wasPlayingBeforeBackground && !exiting) {
        _wasPlayingBeforeBackground = false;
        if (_isLive && !_archiveMode) {
          _playLive(); // reconnect from the live edge
        } else if (archiveAt != null) {
          _startArchive(archiveAt); // the window moved on while asleep
        } else {
          _pausedAt = null;
          _controller?.play();
        }
      }
    }
  }

  // Restart the inactivity countdown. Any remote key press calls this; when it
  // fires we pause playback and explain why.
  void _resetInactivityTimer() {
    _inactivityTimer?.cancel();
    final mins = widget.settings.inactivityMinutes;
    if (mins <= 0) return; // "never"
    _inactivityTimer = Timer(
      Duration(minutes: mins),
      _onInactivityTimeout,
    );
  }

  void _onInactivityTimeout() {
    if (!mounted || exiting) return;
    _showStillWatchingDialog();
  }

  // "Still watching?" — shown after the inactivity period instead of a hard
  // disconnect. Confirm keeps playing; no answer within 60s just pauses.
  Future<void> _showStillWatchingDialog() async {
    if (!mounted || _stillWatchingShowing) return;
    _stillWatchingShowing = true;
    var remaining = 60;
    Timer? countdown;
    final keepWatching = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSt) {
          countdown ??= Timer.periodic(const Duration(seconds: 1), (t) {
            remaining--;
            if (remaining <= 0) {
              t.cancel();
              Navigator.of(ctx).pop(false);
            } else {
              setSt(() {});
            }
          });
          return AlertDialog(
            title: Text(S.of(context).stillWatchingTitle),
            content: Text(S.of(context).stillWatchingBody(remaining)),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text(S.of(context).yes),
              ),
            ],
          );
        },
      ),
    );
    countdown?.cancel();
    _stillWatchingShowing = false;
    if (!mounted) return;
    if (keepWatching == true) {
      _resetInactivityTimer();
    } else {
      // No answer -> pause, but keep the stream/session. Counts as a
      // deliberate pause so the watchdog doesn't restart it behind the user.
      _userPaused = true;
      _trackArchive();
      _pausedAt = DateTime.now();
      _controller?.pause();
    }
  }

  void _checkAlive() {
    if (exiting || _isMovie || _zapping || _archiveSeeking) return;
    // Never fight a deliberate pause or a backgrounded app.
    if (_userPaused || _backgrounded) return;
    // Nothing has been set up yet — nothing to watch over.
    if (_dataSource == null) return;
    final c = _controller;
    final value = c?.videoPlayerController?.value;
    final pos = value?.position ?? Duration.zero;
    final bufferedEnd = (value == null || value.buffered.isEmpty)
        ? Duration.zero
        : value.buffered.last.end;
    // Data loaded ahead of the picture. Both ends move together when the
    // window slides, so only real downloading changes this.
    final ahead = bufferedEnd - pos;
    final prevPos = _lastPos;
    final prevAhead = _lastAhead;
    _lastPos = pos;
    _lastAhead = ahead;
    // Live and archive positions are relative to the playlist window, which
    // jumps back a segment each time the server drops one. So only forward
    // movement counts — otherwise a frozen stream whose window keeps sliding
    // passes for a playing one and is never recovered.
    if (c != null && prevPos != null && pos > prevPos) {
      _lastProgress = DateTime.now();
      // Real playback — only this resets the backoff. (The `play` event can't:
      // it fires the moment play() is called, before anything has loaded, so
      // every failed reconnect used to reset it and the backoff never grew.)
      _reconnectAttempts = 0;
      if (!_progressSinceSetup) {
        _progressSinceSetup = true;
        _onFirstProgress();
      }
      return;
    }
    // Picture frozen but data still arriving: a rebuffer on a slow line.
    // ExoPlayer resumes by itself once enough is in; rebuilding the stream now
    // would throw away everything downloaded so far and start from zero —
    // on a weak connection that turns one pause into an endless loop.
    if (c != null && prevAhead != null && ahead > prevAhead) {
      _lastProgress = DateTime.now();
      return;
    }
    // No progress. Note this deliberately does NOT require isPlaying(): a
    // player that died on a fatal error, or one whose data source failed to
    // load at all, reports "not playing" and would otherwise stay dead
    // forever with no further error event to react to.
    //
    // The limit stretches after repeated failed recoveries (12s, 24s, 36s,
    // 48s) so a stream that is simply gone isn't rebuilt every 12 seconds all
    // night. Actual playback (the position moving again) resets it.
    final base = _progressSinceSetup ? _stallLimit : _startLimit;
    final limit = base * (1 + _reconnectAttempts.clamp(0, 3));
    if (DateTime.now().difference(_lastProgress) > limit) {
      _lastProgress = DateTime.now();
      _reconnectAttempts++;
      _reconnectNow();
    }
  }

  // Guarded immediate reconnect (used by the freeze watchdog).
  Future<void> _reconnectNow() async {
    if (_reconnecting) return;
    _reconnecting = true;
    try {
      await _reconnect();
    } finally {
      _reconnecting = false;
    }
  }

  Future<void> _reconnect() async {
    final ds = _dataSource;
    if (exiting || ds == null) return;
    try {
      // In archive, resume from the moment that froze (not the programme
      // start, and not wherever the stale window would put it).
      if (_archiveMode && _archiveStartEpoch != null) {
        await _startArchive(_archiveNowSec(), userAction: false);
        return;
      }
      // Rebuild via _setup so the (possibly grown) auto-buffer applies.
      await _setup(ds.url, ds.liveStream ?? false);
    } catch (_) {}
  }

  Future<void> _init() async {
    // Start directly in archive when a past programme was picked from the guide.
    if (_isLive && widget.archiveStart != null && _ch.hasCatchup) {
      final start = widget.archiveStart!.toUtc();
      // Placeholder until the guide is read (see [_syncArchiveProgram]).
      _currentProgram = EpgProgram(
        start,
        start.add(const Duration(hours: 1)),
        '',
      );
      // Plays live instead when the programme began too recently.
      await _startArchive(
        _archiveSecFor(start.subtract(_archivePreRoll)),
        userAction: false,
      );
      return;
    }
    await _setup(_ch.url!, _isLive);
    if (_ch.mediaType == MediaType.movie) {
      final secs = await Sql.getPosition(_ch.id!);
      if (secs != null && secs > 0) {
        await _controller?.seekTo(Duration(seconds: secs));
      }
    }
  }

  Future<void> _setup(String url, bool live) async {
    final session = _session;
    final hdr = await _channelHeaders();
    // The user may have zapped away while the headers were being read.
    if (!mounted || exiting || session != _session) return;
    final buffering = _bufferingConfig();
    final ds = BetterPlayerDataSource(
      BetterPlayerDataSourceType.network,
      url,
      liveStream: live,
      headers: hdr.isNotEmpty ? hdr : null,
      bufferingConfiguration: buffering,
    );
    _dataSource = ds;
    var controller = _controller;
    // ExoPlayer takes its buffer sizes once, when it is created — a data source
    // with a different buffering config changes nothing on an existing player.
    // So the Auto buffer that grew after repeated stalls (or the low-latency /
    // archive switch) never actually applied. Swap in a fresh player instead.
    if (controller != null && !_sameBuffering(_controllerBuffering, buffering)) {
      final old = controller;
      controller = null;
      old.removeEventsListener(_onEvent); // dispose() below also pauses it
      setState(() {
        _controller = null;
        _buffering = false;
      });
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => old.dispose(forceDispose: true),
      );
    }
    final isNew = controller == null;
    if (controller == null) {
      controller = BetterPlayerController(
        BetterPlayerConfiguration(
          autoPlay: true,
          fit: BoxFit.fill, // default: stretch to fill the screen
          handleLifecycle: true,
          autoDispose: false,
          allowedScreenSleep: false,
          controlsConfiguration: const BetterPlayerControlsConfiguration(
            showControls: false,
          ),
        ),
      );
      controller.addEventsListener(_onEvent);
    }
    // Each attempt restarts the stall clock, so "never produced a first frame"
    // counts as a stall and the watchdog retries it.
    _lastPos = null;
    _lastAhead = null;
    _progressSinceSetup = false;
    _lastProgress = DateTime.now();
    try {
      final loading = controller.setupDataSource(ds);
      // Movies wait it out: nothing zaps or watches over them, and _init seeks
      // to the saved position right after, which needs a loaded source.
      await (_isMovie ? loading : loading.timeout(_setupTimeout));
    } on TimeoutException {
      // Still loading on a slow line. Keep the player — it may yet start, and
      // the watchdog takes over if it doesn't. Waiting here instead left
      // zapping (and the watchdog, which stands aside during a zap) locked out
      // for as long as the load hung — for good, if a newer load superseded it.
    } catch (_) {
      // Load failed outright (DNS down right after a reboot, dead host, …).
      // Leave it to the watchdog: it retries on the same schedule as a freeze,
      // instead of hot-looping here.
      if (isNew) controller.dispose(forceDispose: true);
      return;
    }
    if (!mounted || exiting || session != _session) {
      if (isNew) controller.dispose(forceDispose: true);
      return;
    }
    setState(() {
      _controller = controller;
      _controllerBuffering = buffering;
    });
  }

  static bool _sameBuffering(
    BetterPlayerBufferingConfiguration? a,
    BetterPlayerBufferingConfiguration b,
  ) =>
      a != null &&
      a.minBufferMs == b.minBufferMs &&
      a.maxBufferMs == b.maxBufferMs &&
      a.bufferForPlaybackMs == b.bufferForPlaybackMs &&
      a.bufferForPlaybackAfterRebufferMs == b.bufferForPlaybackAfterRebufferMs;

  // Runs once per player, when the first picture is actually moving: the full
  // guide load (a download of up to ~20 MB with the extended archive) would
  // otherwise compete with the stream for bandwidth right when it is trying
  // to start — exactly what a weak connection can't afford.
  void _onFirstProgress() {
    if (!_guideLoadScheduled) {
      _guideLoadScheduled = true;
      Timer(const Duration(seconds: 5), () {
        if (mounted && !exiting) _loadLiveProgram(cachedOnly: false);
      });
    }
    // Ask the provider once whether this channel's archive plays — the video is
    // running by now, so the kilobyte-sized request costs nothing and the answer
    // is cached for the next time the channel is opened.
    if (_isLive && _archiveOk == null) unawaited(_checkArchiveAvailability());
  }

  Future<void> _checkArchiveAvailability() async {
    await ArchiveStatus.ensureLoaded();
    if (!mounted) return;
    // The cache may already know (other channels' sessions fill it).
    final known = ArchiveStatus.cached(_ch);
    if (known != null) {
      if (known != _archiveOk) setState(() => _setArchiveOk(known));
      return;
    }
    final ok = await ArchiveStatus.probe(_ch);
    if (ok == null) return; // could not tell — leave the icon as it is
    if (mounted && _isLive && ok != _archiveOk) {
      setState(() => _setArchiveOk(ok));
    }
  }

  BetterPlayerBufferingConfiguration _bufferingConfig() {
    if (widget.settings.lowLatency && _isLive && !_archiveMode) {
      return const BetterPlayerBufferingConfiguration(
        minBufferMs: 5000,
        maxBufferMs: 15000,
        bufferForPlaybackMs: 1000,
        bufferForPlaybackAfterRebufferMs: 2000,
      );
    }
    // bufferSeconds <= 0 means "Auto": start moderate, grow on repeated stalls.
    final configured = widget.settings.bufferSeconds;
    final sec = configured <= 0 ? _autoBufferSec : configured;
    final ms = sec * 1000;
    return BetterPlayerBufferingConfiguration(
      minBufferMs: ms,
      maxBufferMs: (ms * 2).clamp(30000, 600000),
      bufferForPlaybackMs: 2500,
      // After a stall, refill more before resuming as the buffer grows (5 s at
      // 20 s, up to 15 s). Resuming on a thin margin over a weak line just
      // stalls again a few seconds later — play/stop/play is worse than one
      // slightly longer pause.
      bufferForPlaybackAfterRebufferMs: (ms ~/ 4).clamp(5000, 15000),
    );
  }

  void _onEvent(BetterPlayerEvent event) {
    switch (event.betterPlayerEventType) {
      case BetterPlayerEventType.play:
        // Fires when play() is called, not when frames move — so it restarts
        // the stall clock but leaves the backoff alone (see [_checkAlive]).
        _lastProgress = DateTime.now();
        if (mounted) setState(() => _isPlaying = true);
        break;
      case BetterPlayerEventType.pause:
        if (mounted) setState(() => _isPlaying = false);
        break;
      case BetterPlayerEventType.bufferingStart:
        if (mounted) setState(() => _buffering = true);
        _onRebuffer();
        break;
      case BetterPlayerEventType.bufferingEnd:
        if (mounted) setState(() => _buffering = false);
        break;
      case BetterPlayerEventType.exception:
        if (mounted) setState(() => _buffering = false);
        _onDisconnect();
        break;
      case BetterPlayerEventType.finished:
        if (!_archiveMode) _onDisconnect();
        break;
      // Tracks are reported only after the stream is prepared; rebuild so the
      // audio-track button (shown for streams with a choice) appears then.
      case BetterPlayerEventType.initialized:
      case BetterPlayerEventType.changedTrack:
        if (mounted) setState(() {});
        break;
      default:
        break;
    }
  }

  // Auto-buffer: grow the buffer when the stream stalls repeatedly.
  void _onRebuffer() {
    if (widget.settings.bufferSeconds > 0) return; // only in Auto mode
    // A load, a zap or an archive jump buffers too. Only a stall in the middle
    // of playback says the connection can't keep up.
    if (!_progressSinceSetup) return;
    final now = DateTime.now();
    _rebufferTimes.add(now);
    _rebufferTimes.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 2),
    );
    if (_rebufferTimes.length >= 3 && _autoBufferSec < 90) {
      _autoBufferSec = (_autoBufferSec + 15).clamp(20, 90);
      _rebufferTimes.clear();
    }
  }

  // Reconnect live/archive streams on error or hard drop (not movies), with a
  // backoff so a permanently-dead stream doesn't churn every second.
  Future<void> _onDisconnect() async {
    if (!mounted || exiting || _isMovie || _dataSource == null || _reconnecting) {
      return;
    }
    _reconnecting = true;
    try {
      final delaySec = (1 << _reconnectAttempts.clamp(0, 4)).clamp(1, 16);
      _reconnectAttempts++;
      await Future.delayed(Duration(seconds: delaySec));
      if (!mounted || exiting) return;
      await _reconnect();
    } finally {
      _reconnecting = false;
    }
  }

  // ---------------------------------------------------------------------------
  // Archive (Flussonic catchup)
  // ---------------------------------------------------------------------------

  // Flussonic catchup: play from <utc> and continue through the archive
  // (timeshift). index-<from>-<dur> is ignored by this provider, but
  // ?utc=<start>&lutc=<now> works.
  //
  // The archive URL is the channel's own live URL with those two parameters
  // appended — nothing else is touched. Rebuilding it as "<dir>/index.m3u8"
  // (as this did before) had two failure modes:
  //   * any auth token in the query was dropped -> 403 on the archive;
  //   * a playlist written as ".../<name>.m3u8" instead of
  //     ".../<name>/index.m3u8" resolved to the parent directory, i.e. the
  //     archive of a different stream (or nothing at all).
  // Always built from the live URL, never from an already-built archive URL,
  // so utc/lutc can't accumulate.
  String? _timeshiftUrl(int utc) {
    final base = _ch.url;
    if (base == null || base.isEmpty) return null;
    final now = epgNow().millisecondsSinceEpoch ~/ 1000;
    if (utc >= now) return null;
    final sep = base.contains('?') ? '&' : '?';
    return '$base${sep}utc=$utc&lutc=$now';
  }

  // The provider's archive timestamps run ~50 s ahead of real time: the
  // on-air clock of Первый канал flips to 09:00 at archive 05:59:05–05:59:08
  // UTC, and the 12:00 news intro sits at 08:59:15 (measured 2026-09-30). EPG
  // times are real time, so without this every programme opened ~50 s late
  // and captions changed ~50 s early. How the stream itself behaves is in
  // lib/backend/archive.dart.
  static const _archiveClockLead = Duration(seconds: 50);
  // A programme picked from the list starts this much early: listings are
  // rounded, and cutting off the opening is worse than a few seconds of the
  // previous show.
  static const _archivePreRoll = Duration(seconds: 10);
  // The last ~3 minutes aren't recorded yet (live runs ~100 s behind).
  static const _archiveMinLagSec = 180;
  // Longer than this and the paused window has slid away from the picture.
  static const _archiveReanchorAfterPause = Duration(seconds: 15);

  // A real-world instant (an EPG time) in archive time, seconds.
  int _archiveSecFor(DateTime real) =>
      real.subtract(_archiveClockLead).millisecondsSinceEpoch ~/ 1000;

  // Feeds the archive tracker; every watchdog tick and before every use.
  void _trackArchive() {
    final track = _archiveTrack;
    if (!_archiveMode || _archiveStartEpoch == null || track == null) return;
    if (_dataSource?.url != _archiveUrl) return;
    final v = _controller?.videoPlayerController?.value;
    if (v == null || !v.initialized) return;
    final firstLook = track.measuredLead == null;
    track.sample(
      v.position,
      DateTime.now(),
      running: !_userPaused && !_backgrounded && !_buffering,
    );
    // Where this stream started inside its window: the next request aims
    // exactly that much earlier.
    if (firstLook && track.measuredLead != null) {
      // The player always starts on a segment boundary; the first sample can
      // be up to a tick late, so round to whole segments.
      final seg = _archiveSegMs ?? 10000;
      final ms = track.measuredLead!.inMilliseconds;
      final lead = Duration(milliseconds: (ms / seg).round() * seg);
      if (lead <= const Duration(minutes: 2)) _archiveLead = lead;
    }
  }

  // The archive moment on screen, in archive time (seconds).
  int _archiveNowSec() {
    _trackArchive();
    return _archiveStartEpoch! +
        (_archiveTrack?.played ?? _archiveLead).inSeconds;
  }

  // The real-world time of what is on screen — comparable with EPG times.
  DateTime _archiveRealNow() => DateTime.fromMillisecondsSinceEpoch(
    _archiveNowSec() * 1000,
    isUtc: true,
  ).add(_archiveClockLead);

  Future<Map<String, String>> _channelHeaders() async {
    final headers = await Sql.getChannelHeaders(_ch.id!);
    return <String, String>{
      if (headers?.referrer != null) "Referer": headers!.referrer!,
      if (headers?.httpOrigin != null) "Origin": headers!.httpOrigin!,
      if (headers?.userAgent != null) "User-Agent": headers!.userAgent!,
    };
  }

  // Reads the archive playlist before the player does: its first segment says
  // exactly where the stream starts (and the channel's segment grid), and an
  // empty one says the moment isn't recorded yet. Small (~1 KB) and
  // best-effort: on a failed or slow request the player simply goes ahead.
  Future<ArchiveProbe?> _probeArchive(String url, int utc) async {
    try {
      final resp = await http
          .get(Uri.parse(url), headers: await _channelHeaders())
          .timeout(const Duration(seconds: 6));
      if (resp.statusCode != 200) return null;
      return parseArchivePlaylist(resp.body, requestedUtc: utc);
    } catch (_) {
      return null;
    }
  }

  // Plays the archive so the picture shows [target] (archive time, seconds),
  // snapped to the channel's segment grid — down, or up for a jump forward.
  // Too close to now for the server to have anything: plays live instead.
  Future<void> _startArchive(
    int target, {
    bool userAction = true,
    bool roundUp = false,
  }) async {
    final now = epgNow().millisecondsSinceEpoch ~/ 1000;
    final days = _ch.catchupDays;
    if (days != null && days > 0) {
      final oldest = now - days * 86400 + 120;
      if (target < oldest) target = oldest;
    }
    // The player starts [_archiveLead] into the window, so the window has to
    // start that much before the target.
    final utc = archiveRequestUtc(
      landingSec: target - _archiveLead.inSeconds,
      gridOffsetMs: _archiveGridMs,
      segmentMs: _archiveSegMs,
      roundUp: roundUp,
    );
    if (userAction) {
      _session++;
      _reconnectAttempts = 0;
    }
    final session = _session;
    final url = utc > now - _archiveMinLagSec ? null : _timeshiftUrl(utc);
    final probe = url == null ? null : await _probeArchive(url, utc);
    if (!mounted || exiting || session != _session) return;
    if (url == null || (probe != null && probe.empty)) {
      if (userAction) _toast(S.of(context).live);
      await _playLive();
      return;
    }
    final first = probe?.firstSegmentMs;
    if (first != null) {
      _archiveSegMs = probe!.segmentMs;
      _archiveGridMs = first % probe.segmentMs;
    }
    _userPaused = false;
    _pausedAt = null;
    _archiveMode = true;
    // Unknown first segment: it is the next boundary after utc, on average
    // half a segment later.
    _archiveStartEpoch = first != null
        ? first ~/ 1000
        : utc + ((_archiveSegMs ?? 10000) ~/ 2000);
    _archiveTrack = ArchiveTracker(_archiveLead);
    _archiveUrl = url;
    await _setup(url, true); // a timeshift is a live-style playlist
  }

  // Keeps the archive caption on the show actually playing. The archive runs
  // on past the programme it was opened on, and ±30 s jumps cross into the
  // neighbouring shows — the caption used to stay on the first one for good
  // (and was blank when the archive was opened from the guide).
  void _syncArchiveProgram() {
    if (!_archiveMode || _archiveStartEpoch == null) return;
    final programs = _programs;
    if (programs == null) {
      _loadArchivePrograms();
      return;
    }
    // Looked up slightly ahead, so a programme opened [_archivePreRoll] early
    // is captioned from its first second rather than after the tail of the
    // previous show.
    final at = _archiveRealNow().add(
      _archivePreRoll + const Duration(seconds: 5),
    );
    for (final p in programs) {
      if (!p.start.isAfter(at) && p.stop.isAfter(at)) {
        _currentProgram = p;
        return;
      }
    }
  }

  Future<void> _loadArchivePrograms() async {
    if (_archiveProgramsLoading) return;
    _archiveProgramsLoading = true;
    try {
      final url = widget.settings.extendedArchive
          ? archiveEpgUrl
          : widget.settings.epgUrl.trim();
      if (url.isEmpty) return;
      // Memory only: whatever the archive was picked from is already loaded,
      // and a download in the middle of playback is what this must not start.
      final guide = await fetchAllPrograms(url, cachedOnly: true);
      final progs = epgProgramsFor(guide, _ch.name);
      if (!mounted || progs.isEmpty || !_archiveMode) return;
      _programs ??= progs;
      _syncArchiveProgram();
      setState(() {});
    } catch (_) {
    } finally {
      _archiveProgramsLoading = false;
    }
  }

  Future<void> _playLive() async {
    _session++;
    _userPaused = false;
    _reconnectAttempts = 0;
    _archiveMode = false;
    _currentProgram = null;
    _archiveStartEpoch = null;
    _archiveTrack = null;
    _pausedAt = null;
    await _setup(_ch.url!, true);
  }

  Future<void> _playArchive(EpgProgram p) async {
    // p.start is an absolute instant (parsed with the EPG's own +0300), so
    // neither the device timezone nor the display setting enters here.
    _currentProgram = p;
    await _startArchive(_archiveSecFor(p.start.subtract(_archivePreRoll)));
  }

  // Loads & filters the archive programme list. Reads the shared guide cache —
  // the same one the grid and the "now playing" marquee use — so this is a map
  // lookup once the guide is loaded, not another EPG download per channel. The
  // first load still runs in a background isolate; the sheet shows a spinner
  // meanwhile and the video keeps playing.
  Future<List<EpgProgram>> _loadPrograms() async {
    final extended = widget.settings.extendedArchive;
    final url = extended ? archiveEpgUrl : widget.settings.epgUrl.trim();
    if (url.isEmpty) return [];
    final all = _programs ?? await fetchPrograms(url, _ch.name);
    _programs = all;
    final now = epgNow();
    // Never list further back than the provider keeps — those entries would
    // just play nothing.
    var days = extended ? 7 : 2;
    final kept = _ch.catchupDays;
    if (kept != null && kept > 0 && kept < days) days = kept;
    final from = now.subtract(Duration(days: days));
    return all
        .where((p) => p.start.isAfter(from) && p.start.isBefore(now))
        .toList()
      ..sort((a, b) => b.start.compareTo(a.start));
  }

  // Opens immediately (non-blocking); the list fills in once loaded.
  Future<void> _openArchiveMenu() async {
    await showModalBottomSheet(
      context: context,
      backgroundColor: Colors.black.withValues(alpha: 0.95),
      isScrollControlled: true,
      builder: (ctx) => _ArchiveSheet(
        load: _loadPrograms,
        stamp: _stamp,
        // Known archive state: the sheet states it outright, so "есть архив" is
        // visible and not just the absence of a warning.
        archive: _archiveNote,
        archiveDays: _ch.catchupDays,
        onLive: () {
          Navigator.of(ctx).pop();
          _playLive();
        },
        onPick: (p) {
          Navigator.of(ctx).pop();
          // No provider archive on this channel: nothing to rewind to.
          if (_archiveOk == false || !_ch.hasCatchup) {
            _toast(S.of(context).noArchiveForChannel);
            return;
          }
          _playArchive(p);
        },
      ),
    );
  }

  // Formats a UTC programme time in the device's local timezone.
  String _stamp(DateTime utc) {
    final d = epgLocal(utc);
    String two(int v) => v.toString().padLeft(2, '0');
    return "${two(d.day)}.${two(d.month)} ${two(d.hour)}:${two(d.minute)}";
  }

  // HH:mm in the device's local timezone.
  String _hhmm(DateTime utc) {
    final d = epgLocal(utc);
    String two(int v) => v.toString().padLeft(2, '0');
    return "${two(d.hour)}:${two(d.minute)}";
  }

  // ---------------------------------------------------------------------------

  Future<void> _toggleFavorite() async {
    final value = !_isFav;
    await Sql.favoriteChannel(_ch.id!, value);
    _ch.favorite = value;
    if (mounted) setState(() => _isFav = value);
  }

  List<_ControlAction> get _controls => [
    _ControlAction(Icons.replay_30, () => _seekRelative(-30)),
    _ControlAction(Icons.replay_5, () => _seekRelative(-5)),
    _ControlAction(_isPlaying ? Icons.pause : Icons.play_arrow, _togglePlay),
    _ControlAction(Icons.forward_5, () => _seekRelative(5)),
    _ControlAction(Icons.forward_30, () => _seekRelative(30)),
    _ControlAction(
      _isFav ? Icons.favorite : Icons.favorite_border,
      _toggleFavorite,
    ),
    // Audio-track picker: only when the stream actually offers a choice. Most
    // live channels carry a single rendition and ExoPlayer reports no ASMS
    // tracks at all, so the button used to open nothing — a dead icon that read
    // as "the player ignores me". Hidden now, and the tap is answered anyway if
    // a stream changes under it (see _openAudioModal).
    if ((_controller?.betterPlayerAsmsAudioTracks?.length ?? 0) > 1)
      _ControlAction(Icons.audiotrack, _openAudioModal),
    _ControlAction(Icons.aspect_ratio, _cycleAspect),
    // Programme / history. Shown on every live channel, not just the ones with
    // catch-up: on a phone or tablet the overlay hides itself after 5 s and the
    // bottom menu is gone while watching, so this is the only way into the
    // guide. Channels without an archive still list what is (and was) on and
    // picking a past show just keeps the live stream running. Once the provider
    // has been asked and said "nothing", the icon is greyed out.
    if (_isLive)
      _ControlAction(
        Icons.history,
        _openArchiveMenu,
        dim: _archiveOk == false,
      ),
  ];

  int _aspectIdx = 0;

  // Cycle aspect ratio: Auto -> 16:9 -> 4:3 -> Fill. Fixes anamorphic SD
  // channels that otherwise render squished ("square").
  void _cycleAspect() {
    final c = _controller;
    if (c == null) return;
    _aspectIdx = (_aspectIdx + 1) % 4;
    switch (_aspectIdx) {
      case 1: // Auto (video's natural aspect)
        c.setOverriddenFit(BoxFit.contain);
        c.setOverriddenAspectRatio(
          c.videoPlayerController?.value.aspectRatio ?? 16 / 9,
        );
        break;
      case 2: // 16:9
        c.setOverriddenFit(BoxFit.contain);
        c.setOverriddenAspectRatio(16 / 9);
        break;
      case 3: // 4:3
        c.setOverriddenFit(BoxFit.contain);
        c.setOverriddenAspectRatio(4 / 3);
        break;
      default: // 0 = Fill (stretch to screen) — the default
        c.setOverriddenFit(BoxFit.fill);
        c.setOverriddenAspectRatio(MediaQuery.of(context).size.aspectRatio);
    }
    _toast(_aspectLabel());
    setState(() {});
  }

  String _aspectLabel() {
    switch (_aspectIdx) {
      case 1:
        return "Auto";
      case 2:
        return "16:9";
      case 3:
        return "4:3";
      default:
        return "Fill";
    }
  }

  void _toast(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(msg), duration: const Duration(milliseconds: 900)),
    );
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null) return;
    if (c.isPlaying() ?? false) {
      _userPaused = true; // deliberate pause — the watchdog must leave it alone
      _trackArchive();
      _pausedAt = DateTime.now();
      c.pause();
    } else {
      // The archive window kept sliding during the pause; after more than a
      // few seconds the segments the player would continue with are gone and
      // the resume fails or lands elsewhere. Re-request from the paused moment.
      final pausedAt = _pausedAt;
      if (_archiveMode &&
          _archiveStartEpoch != null &&
          pausedAt != null &&
          DateTime.now().difference(pausedAt) > _archiveReanchorAfterPause) {
        _startArchive(_archiveNowSec()); // read while still counted as paused
        return;
      }
      _userPaused = false;
      _pausedAt = null;
      _lastProgress = DateTime.now();
      c.play();
    }
  }

  void _seekRelative(int seconds) {
    final c = _controller;
    if (c == null) return;
    // Archive is a Flussonic timeshift "live" stream — in-player seek is
    // unreliable, so re-anchor the playlist to a new wall-clock point via utc
    // (the only seek this provider honours).
    if (_archiveMode && _archiveStartEpoch != null) {
      // Each jump reloads the stream, so presses in quick succession are
      // added up and applied once: 3 × −30 is one −90 s jump, not three
      // reloads racing each other.
      _pendingSeek += seconds;
      final total = _pendingSeek;
      _toast('${total >= 0 ? '+' : ''}$total ${S.of(context).seconds}');
      _seekDebounce?.cancel();
      _seekDebounce = Timer(const Duration(milliseconds: 700), () {
        final s = _pendingSeek;
        _pendingSeek = 0;
        if (mounted && !exiting && s != 0) _seekArchive(s);
      });
      return;
    }
    var target = _position + Duration(seconds: seconds);
    if (target < Duration.zero) target = Duration.zero;
    final dur = _duration;
    if (dur > Duration.zero && target > dur) target = dur;
    c.seekTo(target);
  }

  // Re-anchors the archive at (moment on screen ± seconds). Past the live edge
  // it switches to live; before the oldest kept day it stops there.
  Future<void> _seekArchive(int seconds) async {
    if (_archiveStartEpoch == null) return;
    _archiveSeeking = true;
    try {
      await _startArchive(_archiveNowSec() + seconds, roundUp: seconds > 0);
    } catch (_) {
    } finally {
      _archiveSeeking = false;
    }
  }

  Future<void> _openAudioModal() async {
    final tracks = _controller?.betterPlayerAsmsAudioTracks ?? [];
    // One rendition (or tracks not reported yet): answer the tap instead of
    // returning silently, which looked like a broken button.
    if (tracks.length < 2) {
      _toast(S.of(context).noOtherAudio);
      return;
    }
    await showDialog(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => SelectDialog(
        title: S.of(context).selectAudio,
        action: (id) {
          _controller?.setAudioTrack(tracks[id]);
          Navigator.of(ctx).pop();
        },
        data: tracks
            .asMap()
            .entries
            .map(
              (e) => IdData(
                id: e.key,
                data: e.value.label ?? e.value.language ?? "Audio ${e.key + 1}",
              ),
            )
            .toList(),
      ),
    );
  }

  void _showControls() {
    _syncArchiveProgram();
    setState(() => _controlsVisible = true);
    _resetHideTimer();
    _loadLiveProgram(); // refresh the "now" programme each time controls open
  }

  void _hideControls() {
    _hideTimer?.cancel();
    setState(() => _controlsVisible = false);
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) setState(() => _controlsVisible = false);
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    _resetInactivityTimer(); // any remote activity resets the inactivity timer
    final k = event.logicalKey;
    final controls = _controls;
    // Channel zapping (live only): up = previous, down = next. Also honours the
    // hardware Channel +/- keys when present.
    if (_isLive &&
        (k == LogicalKeyboardKey.arrowUp ||
            k == LogicalKeyboardKey.arrowDown ||
            k == LogicalKeyboardKey.channelUp ||
            k == LogicalKeyboardKey.channelDown)) {
      final up =
          k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.channelUp;
      _zap(up ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (!_controlsVisible) {
      if (k == LogicalKeyboardKey.select ||
          k == LogicalKeyboardKey.enter ||
          k == LogicalKeyboardKey.arrowUp ||
          k == LogicalKeyboardKey.arrowDown ||
          k == LogicalKeyboardKey.arrowLeft ||
          k == LogicalKeyboardKey.arrowRight ||
          k == LogicalKeyboardKey.mediaPlayPause) {
        _showControls();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (k == LogicalKeyboardKey.arrowLeft) {
      setState(
        () => _focusedIndex = (_focusedIndex - 1).clamp(0, controls.length - 1),
      );
      _resetHideTimer();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowRight) {
      setState(
        () => _focusedIndex = (_focusedIndex + 1).clamp(0, controls.length - 1),
      );
      _resetHideTimer();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.select ||
        k == LogicalKeyboardKey.enter ||
        k == LogicalKeyboardKey.mediaPlayPause) {
      controls[_focusedIndex.clamp(0, controls.length - 1)].onTap();
      _resetHideTimer();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) {
      _resetHideTimer();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_controlsVisible) {
          _hideControls();
        } else {
          onExit();
        }
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _focusNode,
          autofocus: true,
          onKeyEvent: _onKey,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _controlsVisible ? _hideControls() : _showControls(),
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(color: Colors.black),
                if (_controller != null) BetterPlayer(controller: _controller!),
                if (_controller == null || _buffering)
                  const Center(
                    child: CircularProgressIndicator(color: Colors.white),
                  ),
                _buildOverlay(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // Top-centre marquee with the current programme (scrolls if it overflows).
  Widget _buildProgramLine(String text) {
    const style = TextStyle(
      color: Colors.white70,
      fontSize: 14,
      fontWeight: FontWeight.w500,
    );
    return SizedBox(
      height: 20,
      child: LayoutBuilder(
        builder: (ctx, constraints) {
          final tp = TextPainter(
            text: TextSpan(text: text, style: style),
            maxLines: 1,
            textDirection: TextDirection.ltr,
          )..layout();
          final overflows = tp.width > constraints.maxWidth;
          tp.dispose();
          if (overflows) {
            return Marquee(
              text: text,
              style: style,
              velocity: 30,
              blankSpace: 50,
              startPadding: 0,
              pauseAfterRound: const Duration(milliseconds: 1200),
              accelerationDuration: const Duration(milliseconds: 300),
              decelerationDuration: const Duration(milliseconds: 300),
            );
          }
          return Text(
            text,
            textAlign: TextAlign.center,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          );
        },
      ),
    );
  }

  Widget _buildOverlay(BuildContext context) {
    return IgnorePointer(
      ignoring: !_controlsVisible,
      child: AnimatedOpacity(
        opacity: _controlsVisible ? 1 : 0,
        duration: const Duration(milliseconds: 200),
        child: Stack(
          children: [
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.7),
                      Colors.transparent,
                    ],
                  ),
                ),
                child: Row(
                  children: [
                    IconButton(
                      onPressed: onExit,
                      icon: const Icon(
                        Icons.arrow_back,
                        color: Colors.white,
                        size: 30,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Text(
                            _archiveMode
                                ? "${_ch.name}  •  Archive"
                                : _ch.name,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 20,
                              fontWeight: FontWeight.w600,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          if (_programText != null &&
                              _programText!.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            _buildProgramLine(_programText!),
                          ],
                        ],
                      ),
                    ),
                    // Balance the leading back button so the title stays centred.
                    const SizedBox(width: 48),
                  ],
                ),
              ),
            ),
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(16, 32, 16, 20),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter,
                    end: Alignment.topCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.8),
                      Colors.transparent,
                    ],
                  ),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildProgress(),
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: _buildControlButtons(),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProgress() {
    if (_archiveMode) {
      final p = _currentProgram;
      final label = p == null
          ? "ARCHIVE"
          : "ARCHIVE · ${_stamp(p.start)}"
                "${p.title.isEmpty ? '' : '  ${p.title}'}";
      final watching = _archiveStartEpoch == null ? null : _archiveRealNow();
      if (p != null && watching != null && p.stop.isAfter(p.start)) {
        // Same bar as live, over the programme being watched, plus the time of
        // day on screen — so a jump visibly lands where it should.
        final totalSec = p.stop.difference(p.start).inSeconds;
        final elapsedSec = watching
            .difference(p.start)
            .inSeconds
            .clamp(0, totalSec);
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text(
                  _hhmm(p.start),
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: (elapsedSec / totalSec).clamp(0.0, 1.0).toDouble(),
                      minHeight: 6,
                      backgroundColor: Colors.white24,
                      valueColor: const AlwaysStoppedAnimation(Colors.amber),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  _hhmm(p.stop),
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.history, color: Colors.amber, size: 14),
                const SizedBox(width: 6),
                Flexible(
                  child: Text(
                    "$label  ·  ${_hhmm(watching)}",
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ],
        );
      }
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const Icon(Icons.history, color: Colors.amber, size: 14),
          const SizedBox(width: 6),
          Flexible(
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.bold,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      );
    }
    if (!_isMovie) {
      final p = _liveProgram;
      // Programme progress bar (start → end of the current show), so it's clear
      // how much time is left until it ends.
      if (p != null && p.stop.isAfter(p.start)) {
        final now = epgNow();
        final totalSec = p.stop.difference(p.start).inSeconds;
        final elapsedSec = now.difference(p.start).inSeconds.clamp(0, totalSec);
        final value = (elapsedSec / totalSec).clamp(0.0, 1.0).toDouble();
        final leftMin = p.stop.difference(now).inMinutes.clamp(0, 100000).toInt();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text(
                  _hhmm(p.start),
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: value,
                      minHeight: 6,
                      backgroundColor: Colors.white24,
                      valueColor: const AlwaysStoppedAnimation(Colors.blue),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  _hhmm(p.stop),
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const Icon(Icons.fiber_manual_record, color: Colors.red, size: 12),
                const SizedBox(width: 6),
                Text(
                  "LIVE · ${S.of(context).programLeft(leftMin)}",
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                ),
              ],
            ),
          ],
        );
      }
      return Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: const [
          Icon(Icons.fiber_manual_record, color: Colors.red, size: 14),
          SizedBox(width: 6),
          Text(
            "LIVE",
            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
          ),
        ],
      );
    }
    final total = _duration.inMilliseconds == 0 ? 1 : _duration.inMilliseconds;
    final value = (_position.inMilliseconds / total).clamp(0.0, 1.0);
    return Row(
      children: [
        Text(
          _format(_position),
          style: const TextStyle(color: Colors.white, fontSize: 13),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: value,
              minHeight: 6,
              backgroundColor: Colors.white24,
              valueColor: const AlwaysStoppedAnimation(Colors.blue),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Text(
          _format(_duration),
          style: const TextStyle(color: Colors.white, fontSize: 13),
        ),
      ],
    );
  }

  List<Widget> _buildControlButtons() {
    final controls = _controls;
    return List.generate(controls.length, (i) {
      final focused = _controlsVisible && _focusedIndex == i;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Container(
          decoration: BoxDecoration(
            color: focused ? Colors.white24 : Colors.transparent,
            shape: BoxShape.circle,
            border: Border.all(
              color: focused ? Colors.white : Colors.transparent,
              width: 2,
            ),
          ),
          child: IconButton(
            onPressed: () {
              setState(() => _focusedIndex = i);
              controls[i].onTap();
              _resetHideTimer();
            },
            icon: Icon(
              controls[i].icon,
              color: controls[i].dim ? Colors.white38 : Colors.white,
              size: 30,
            ),
          ),
        ),
      );
    });
  }

  String _format(Duration d) {
    final h = d.inHours;
    final m = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return h > 0 ? "$h:$m:$s" : "$m:$s";
  }

  void onExit() async {
    if (exiting) return;
    exiting = true;
    // Leaving on purpose: forget the "currently watching" channel so the box
    // lands in the menu next time (Resume playback only continues a stream that
    // was interrupted by power-off, not one the user deliberately closed).
    Sql.setSetting('activeChannelId', null);
    final c = _controller;
    if (_ch.mediaType == MediaType.movie &&
        c?.videoPlayerController != null) {
      Sql.setPosition(
        _ch.id!,
        c!.videoPlayerController!.value.position.inSeconds,
      );
    }
    Navigator.of(context).pop();
    SystemChrome.setPreferredOrientations([
      DeviceOrientation.portraitUp,
      DeviceOrientation.portraitDown,
      DeviceOrientation.landscapeLeft,
      DeviceOrientation.landscapeRight,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    LaunchBridge.setKeepScreenOn(false);
    _archiveNote.dispose();
    _hideTimer?.cancel();
    _ticker?.cancel();
    _watchdog?.cancel();
    _inactivityTimer?.cancel();
    _seekDebounce?.cancel();
    _focusNode.dispose();
    _controller?.dispose(forceDispose: true);
    super.dispose();
  }
}

/// Archive programme list. Opens immediately and loads asynchronously so the
/// user can keep watching while the EPG is fetched/parsed in the background.
class _ArchiveSheet extends StatefulWidget {
  final Future<List<EpgProgram>> Function() load;
  final String Function(DateTime) stamp;
  // null = the provider has not been asked yet: the sheet says nothing. A
  // ValueListenable, so the line appears as soon as the probe answers.
  final ValueListenable<bool?> archive;
  final int? archiveDays;
  final VoidCallback onLive;
  final void Function(EpgProgram) onPick;
  const _ArchiveSheet({
    required this.load,
    required this.stamp,
    required this.archive,
    required this.archiveDays,
    required this.onLive,
    required this.onPick,
  });

  @override
  State<_ArchiveSheet> createState() => _ArchiveSheetState();
}

class _ArchiveSheetState extends State<_ArchiveSheet> {
  List<EpgProgram>? _items;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    List<EpgProgram> items = [];
    try {
      items = await widget.load();
    } catch (_) {}
    if (mounted) {
      setState(() {
        _items = items;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.8,
        child: Column(
          children: [
            ListTile(
              autofocus: true,
              leading: const Icon(Icons.live_tv, color: Colors.red),
              title: Text(
                S.of(context).live,
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.bold,
                ),
              ),
              onTap: widget.onLive,
            ),
            const Divider(height: 1, color: Colors.white24),
            ValueListenableBuilder<bool?>(
              valueListenable: widget.archive,
              builder: (_, value, __) => value == null
                  ? const SizedBox.shrink()
                  : _statusLine(value),
            ),
            Expanded(child: _buildBody()),
          ],
        ),
      ),
    );
  }

  Widget _statusLine(bool ok) {
    final days = widget.archiveDays;
    final label = ok
        ? (days != null && days > 0
              ? S.of(context).archiveAvailableDays(days)
              : S.of(context).archiveAvailable)
        : S.of(context).noArchiveForChannel;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Row(
        children: [
          Icon(
            ok ? Icons.check_circle_outline : Icons.info_outline,
            size: 16,
            color: ok ? Colors.greenAccent : Colors.white54,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: ok ? Colors.greenAccent : Colors.white54,
                fontSize: 12,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(color: Colors.white),
              const SizedBox(height: 16),
              Text(
                S.of(context).loadingArchive,
                style: const TextStyle(color: Colors.white70),
              ),
            ],
          ),
        ),
      );
    }
    final items = _items ?? [];
    if (items.isEmpty) {
      return Center(
        child: Text(
          S.of(context).noArchive,
          style: const TextStyle(color: Colors.white70),
        ),
      );
    }
    return ListView.builder(
      itemCount: items.length,
      itemBuilder: (_, i) {
        final p = items[i];
        return ListTile(
          dense: true,
          leading: Text(
            widget.stamp(p.start),
            style: const TextStyle(color: Colors.white70, fontSize: 13),
          ),
          title: Text(
            p.title.isEmpty ? "—" : p.title,
            style: const TextStyle(color: Colors.white),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: () => widget.onPick(p),
        );
      },
    );
  }
}
