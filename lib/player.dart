import 'dart:async';
import 'dart:io';
import 'dart:math' show max, min;

import 'package:better_player_plus/better_player_plus.dart';
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:open_tv/backend/archive.dart';
import 'package:open_tv/backend/archive_status.dart';
import 'package:flutter/services.dart';
import 'package:marquee/marquee.dart';
import 'package:open_tv/backend/epg.dart';
import 'package:open_tv/backend/film_master.dart';
import 'package:open_tv/backend/film_place.dart';
import 'package:open_tv/backend/intro.dart';
import 'package:open_tv/backend/launch_bridge.dart';
import 'package:open_tv/backend/same_channel.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/backend/stream_keeper.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/channel_http_headers.dart';
import 'package:open_tv/models/id_data.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/select_dialog.dart';
import 'package:open_tv/film_bar.dart';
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
  // Set when the playlist is a season of a series.
  final Season? season;
  const Player({
    super.key,
    required this.channel,
    required this.settings,
    this.archiveStart,
    this.playlist,
    this.playlistIndex = 0,
    this.season,
  });
  @override
  State<StatefulWidget> createState() => _PlayerState();
}

/// What the player tells about a season while its episodes are watched.
class Season {
  /// Where the opening titles are, if known from an episode before.
  final Intro? intro;
  final void Function(Channel episode)? onEpisode;
  final void Function(Intro?)? onIntro;
  const Season({this.intro, this.onEpisode, this.onIntro});
}

class _PlayerState extends State<Player> with WidgetsBindingObserver {
  BetterPlayerController? _controller;
  BetterPlayerDataSource? _dataSource;
  // The provider's address of what is playing, and ours for it while the
  // keeper stands in between ("steady mode", see [StreamKeeper]).
  String? _source;
  String? _kept;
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
  // Set while channel keys are being pressed in quick succession: only the
  // channel the viewer stops on is loaded.
  Timer? _zapTimer;
  DateTime? _lastZap;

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
  // The archive moment a broken stream has to come back to. Held from the break
  // until the picture moves again: where a stream starts is only known to half
  // a segment, and worked out anew for every try it crept forward each time.
  int? _archiveResumeAt;
  // This channel's recordings are nothing for the keeper.
  bool _archiveUnfit = false;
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
  Duration? _lastEnd;
  // When the picture last moved, and when data last came in. Together they
  // tell a dead connection from a slow one (see [_checkAlive]).
  DateTime _lastProgress = clock.now();
  DateTime _lastData = clock.now();
  // Whether the current stream has played at all since it was (re)loaded.
  bool _progressSinceSetup = false;
  bool _guideLoadScheduled = false;
  bool _archiveProgramsLoading = false;
  // Whether a recording of this channel opened last time (null = never tried).
  bool? _archiveOk;
  // Mirrors [_archiveOk] for the open programme sheet.
  final ValueNotifier<bool?> _archiveNote = ValueNotifier<bool?>(null);

  void _setArchiveOk(bool? v) {
    _archiveOk = v;
    _archiveNote.value = v;
  }
  // The buffering the current controller's ExoPlayer was created with.
  BetterPlayerBufferingConfiguration? _controllerBuffering;
  // The one planned reconnect. Whatever breaks the stream — an error event, a
  // load that failed, a freeze — ends up here, so no failure goes unanswered
  // and two of them never race.
  Timer? _retryTimer;
  int _reconnectAttempts = 0;
  // Newest load wins: a slower, older one must not touch the player.
  int _loadId = 0;
  DateTime _loadStarted = clock.now();
  int _archiveRequest = 0;
  // A source has been handed to the player and nothing has come out yet.
  bool _loading = false;
  // The stream broke and is being brought back; says so on screen.
  bool _lost = false;
  // It broke while paused or in the background: resuming has to reload it.
  bool _streamDead = false;
  // The format this channel is known to play in.
  BetterPlayerVideoFormat? _playedFormat;
  // While the stream is lost, a bare connection to its server every couple of
  // seconds. The moment one succeeds after failing, the network is back.
  Timer? _hostTimer;
  bool _hostProbing = false;
  bool? _hostUp;
  // Where a film is, kept here because a failed player forgets it.
  Duration _moviePos = Duration.zero;
  bool _movieReady = false;
  bool _movieEnded = false;
  bool _seenBefore = false;
  // The remote is on a film's progress bar rather than on a button.
  bool _onBar = false;
  // Where a film is being wound to. The jump comes once the keys rest: each one
  // throws the loaded picture away and starts loading anew.
  Duration? _windTarget;
  Timer? _windTimer;
  DateTime? _lastWind;
  int _windHeld = 0;
  static const _windSettle = Duration(milliseconds: 700);
  static const _windRepeat = Duration(milliseconds: 100);
  // The very end belongs to the film running out, not to a held key.
  static const _windTail = Duration(seconds: 5);
  // What the viewer chose, kept over reconnects and from episode to episode.
  // The plugin starts every load with the first audio track.
  BetterPlayerAsmsAudioTrack? _audio;
  String? _subtitle; // '' = off
  DateTime? _tracksDue;
  List<BetterPlayerAsmsAudioTrack>? _oldAudio;
  // Lines of the quality asked for; null = ExoPlayer decides.
  int? _quality;
  // The one actually held, and the playlist that is done with.
  int? _heldQuality;
  FilmMaster? _master;
  // Seconds until the next episode starts by itself.
  int? _nextIn;
  Timer? _nextTimer;
  static const _nextAfter = 8;
  DateTime _placeSaved = clock.now();
  // The opening titles of an episode: where winding began, and whether
  // skipping them is offered right now.
  late final IntroWatch? _intro = widget.season == null
      ? null
      : IntroWatch(
          widget.season!.intro,
          (i) => widget.season!.onIntro?.call(i),
        );
  Duration? _windFrom;
  bool _offerSkip = false;
  // True only when the *user* paused. The watchdog must never fight a
  // deliberate pause, but it must still recover a stream that is stopped for
  // any other reason (failed load, fatal decoder error, dead socket).
  bool _userPaused = false;
  bool _backgrounded = false;
  // Bumped on every channel / live-archive switch. A reconnect that was already
  // in flight when the user zapped away must not overwrite the new stream.
  int _session = 0;
  // A frozen picture is given up on once it has stood still for [_freezeLimit]
  // AND nothing has been downloaded for [_starveLimit]. By the time the picture
  // freezes the buffer has run dry, so on a dead connection the second
  // condition is long met and the reconnect comes within a couple of seconds.
  // On a slow but living line data keeps trickling in and the stream is left
  // alone, however long it takes.
  static const _freezeLimit = Duration(seconds: 2);
  static const _starveLimit = Duration(seconds: 5);
  // Data is there but the picture stands (a hung decoder): a slow box may need
  // a few seconds to get going, so wait a little longer.
  static const _decoderLimit = Duration(seconds: 5);
  // Before the first frame, without a single byte of video. Grows with every
  // failed try (8, 12, 16, 24 s): a line so slow that the playlist alone takes
  // ten seconds still gets there instead of being restarted for ever.
  static const _startLimits = [
    Duration(seconds: 8),
    Duration(seconds: 12),
    Duration(seconds: 16),
    Duration(seconds: 24),
  ];
  // Pauses between tries after an error. ExoPlayer has already retried on its
  // own for about three seconds by the time it reports one.
  static const _retryDelays = [
    Duration(milliseconds: 500),
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 3),
  ];
  // A channel that has been dead for minutes doesn't need a try every 3 s.
  static const _idleRetryDelay = Duration(seconds: 10);
  static const _idleAfterAttempts = 30;
  static const _hostProbeEvery = Duration(seconds: 2);
  // With the keeper at work a stream is only loaded anew after this long.
  static const _keeperPatience = Duration(seconds: 60);
  // So many failed tries in a row, and the channel is played without it.
  static const _keeperTries = 2;
  static const _zapSettle = Duration(milliseconds: 350);
  // A held-down channel key repeats 20 times a second; nobody can read that.
  static const _zapRepeat = Duration(milliseconds: 150);
  // Other streams of a channel that hangs, offered on screen. They are only
  // looked up by name, never contacted: the provider allows two streams at a
  // time, and a check would count as one.
  static const _offerAfter = Duration(seconds: 3);
  // Not dead, only too slow: automatically to a lighter stream.
  static const _tooSlowAfter = Duration(seconds: 5);
  static const _autoSwitchPause = Duration(seconds: 2);
  // OK pressed for something else just as the tiles appear picks nothing.
  static const _offerSettle = Duration(milliseconds: 400);
  // A stream that hung is not switched to automatically for this long.
  static const _hungFor = Duration(minutes: 5);
  DateTime? _stuckSince;
  bool _offering = false;
  bool _offerDismissed = false;
  bool _offerTouched = false;
  int _offerId = 0;
  int _offerIndex = 0;
  DateTime _offerShown = clock.now();
  DateTime? _lastAutoSwitch;
  List<SameStream> _offer = const [];
  final Map<String, DateTime> _hung = {};
  List<Channel>? _allStreams;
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
    _watchdog = Timer.periodic(const Duration(milliseconds: 500), (_) {
      _trackArchive();
      _checkAlive();
      _watchStuck();
      if (_isMovie) _watchFilm();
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
    _allStreams = null; // read from the database again if a channel hangs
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
      // Never zap into hidden or parental-locked categories (keep the channel
      // currently being watched regardless).
      list.removeWhere((c) => c.id != _ch.id && !_mayWatch(c));
      if (!mounted || list.length < 2) return;
      var idx = list.indexWhere((c) => c.id == _ch.id);
      if (idx < 0) idx = 0;
      setState(() {
        _playlist = list;
        _index = idx;
      });
    } catch (_) {}
  }

  // Not in a category that is hidden or locked with a PIN.
  bool _mayWatch(Channel c) {
    final s = widget.settings;
    return !s.hiddenCategories.contains(c.group) &&
        !(s.categoryPins[c.group]?.isNotEmpty ?? false);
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
      // Gentle: a full-speed download of the week guide (tens of MB) takes the
      // bandwidth away from the very stream being watched.
      final guide = await fetchAllPrograms(
        url,
        cachedOnly: cachedOnly,
        gentle: true,
      );
      final current = epgProgramAt(epgProgramsFor(guide, _ch.name), epgNow());
      if (mounted) setState(() => _liveProgram = current);
    } catch (_) {}
  }

  // D-pad up/down zaps to the previous/next live channel (with wrap-around).
  // Always answers, even while a channel is still loading or hangs: that is
  // exactly when the viewer wants to get away from it.
  void _zap(int delta) {
    if (!_isLive || _playlist.length < 2) return;
    _changeChannel(() {
      _index = (_index + delta) % _playlist.length;
      if (_index < 0) _index += _playlist.length;
    });
    _resetInactivityTimer();
    // One press switches at once. When the key is pressed again and again, the
    // channels in between are skipped instead of being loaded one by one.
    final now = clock.now();
    final last = _lastZap;
    _lastZap = now;
    if (last != null && now.difference(last) < _zapSettle) {
      _zapTimer = Timer(_zapSettle, _openZapped);
    } else {
      _openZapped();
    }
  }

  // Leaves the current channel for the one [pick] puts under the cursor. The
  // caller then loads it with [_openZapped].
  void _changeChannel(VoidCallback pick) {
    _zapTimer?.cancel();
    _zapTimer = null;
    _stuckSince = null;
    _offerDismissed = false;
    _closeOffer();
    _session++; // invalidate any reconnect still in flight for the old channel
    _cancelRetry();
    _clearLost();
    _dataSource = null; // nothing of the old channel is worth recovering
    _playedFormat = null;
    _streamDead = false;
    _userPaused = false;
    _reconnectAttempts = 0;
    setState(() {
      pick();
      _archiveMode = false;
      _currentProgram = null;
      _archiveStartEpoch = null;
      _archiveTrack = null;
      _archiveResumeAt = null;
      _archiveUnfit = false;
      _pausedAt = null;
      _pendingSeek = 0;
      _seekDebounce?.cancel();
      _programs = null;
      _liveProgram = null;
      _isFav = _ch.favorite;
      _setArchiveOk(ArchiveStatus.cached(_ch));
      _aspectIdx = 0;
    });
    _toast(_ch.name);
    _loadLiveProgram();
  }

  // Nothing to see but the spinner.
  bool get _waiting => _controller == null || _buffering || _loading || _lost;

  // The spinner has been up for three seconds: offer the channel's other
  // streams. As soon as the picture moves, the offer is gone.
  void _watchStuck() {
    final stuck =
        _isLive &&
        !_archiveMode &&
        !_userPaused &&
        !_backgrounded &&
        !exiting &&
        _dataSource != null &&
        _waiting;
    if (!stuck) {
      _stuckSince = null;
      _offerDismissed = false;
      _closeOffer();
      return;
    }
    final since = _stuckSince ??= clock.now();
    if (_offerDismissed) return;
    if (_offering) {
      _autoSwitch();
    } else if (clock.now().difference(since) >= _offerAfter) {
      _makeOffer();
    }
  }

  void _closeOffer() {
    if (!_offering) return;
    _offering = false;
    _offerId++; // a search still under way is for nothing
    if (_offer.isNotEmpty && mounted) setState(() => _offer = const []);
  }

  Future<void> _makeOffer() async {
    final id = ++_offerId;
    _offering = true;
    final all = _allStreams ??= await _loadAllStreams();
    final found = await sameChannelStreams(_ch, all, allowed: _mayWatch);
    if (!mounted || id != _offerId || found.isEmpty) return;
    final fresh = <SameStream>[], hung = <SameStream>[];
    for (final s in found) {
      (_hungLately(s.channel) ? hung : fresh).add(s);
    }
    if (_controlsVisible) _hideControls(); // the remote now works the tiles
    setState(() {
      _offer = [...fresh, ...hung];
      _offerIndex = 0;
      _offerTouched = false;
      _offerShown = clock.now();
    });
    _autoSwitch();
  }

  Future<List<Channel>> _loadAllStreams() async {
    try {
      final enabled = await Sql.getEnabledSourcesMinimal();
      return await Sql.getLivestreams(
        {_ch.sourceId, for (final s in enabled) s.id}.toList(),
      );
    } catch (_) {
      return _playlist;
    }
  }

  bool _hungLately(Channel c) {
    final at = _hung[c.url];
    return at != null && clock.now().difference(at) < _hungFor;
  }

  // If the viewer wants it so: straight to the lightest stream of this very
  // channel. One that is merely slow is only left for a lighter one; and when
  // the server itself cannot be reached, no stream of it would do any better.
  void _autoSwitch() {
    if (!widget.settings.autoSwitchStream || _offerTouched) return;
    final now = clock.now();
    final last = _lastAutoSwitch;
    if (last != null && now.difference(last) < _autoSwitchPause) return;
    if (_lost ? _hostUp != true : now.difference(_stuckSince!) < _tooSlowAfter) {
      return;
    }
    final mine = StreamName.of(_ch.name).quality;
    for (final s in _offer) {
      if (!s.exact ||
          _hungLately(s.channel) ||
          (!_lost && s.quality >= mine)) {
        continue;
      }
      _lastAutoSwitch = now;
      _openStream(s.channel);
      return;
    }
  }

  // Takes the hanging stream's place in the list, so that up/down go on to the
  // same neighbours as before.
  void _openStream(Channel c) {
    _hung[_ch.url ?? ''] = clock.now();
    _changeChannel(() => _playlist = [..._playlist]..[_index] = c);
    _openZapped();
  }

  void _pickOffered() {
    if (_offer.isEmpty ||
        clock.now().difference(_offerShown) < _offerSettle) {
      return;
    }
    _openStream(_offer[_offerIndex].channel);
  }

  Future<void> _openZapped() async {
    _zapTimer = null;
    final url = _ch.url;
    if (!mounted || exiting || url == null) return;
    await _setup(url, true);
    // Reset any aspect-ratio override carried over from the previous channel.
    final c = _controller;
    if (c != null && mounted) {
      c.setOverriddenFit(BoxFit.fill);
      c.setOverriddenAspectRatio(MediaQuery.of(context).size.aspectRatio);
    }
    _markActiveChannel();
  }

  // When the box sleeps / app is backgrounded, drop the stream; on wake,
  // reconnect a live channel from the live edge (or just resume otherwise).
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      // Android reports "hidden" and then "paused" (and "hidden" once more on
      // the way back). Only the first one sees what the viewer was doing.
      if (_backgrounded) return;
      // What the viewer wanted, not what the player managed: a stream that was
      // just reconnecting has to come back after sleep as well.
      _wasPlayingBeforeBackground = !_isMovie && !_userPaused;
      if (_lost || _retryTimer != null) _streamDead = true;
      _trackArchive();
      // Stop the watchdog from "recovering" a stream we parked on purpose.
      _backgrounded = true;
      if (_isMovie) {
        _cancelNext();
        if (!_movieEnded) _savePlace(); // the system may close us any moment
      }
      _cancelRetry();
      _stopHostProbe();
      _pausedAt ??= clock.now();
      _controller?.pause();
      if (_kept != null) {
        // Nobody watches: the provider's stream is not held for nothing.
        _letGo();
        _streamDead = true;
      }
    } else if (state == AppLifecycleState.resumed) {
      // Read before clearing _backgrounded: the time spent asleep must not
      // count as archive played.
      final archiveAt = _archiveMode && _archiveStartEpoch != null
          ? _archiveNowSec()
          : null;
      _backgrounded = false;
      _restartStallClock();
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
      } else if (_isMovie && _streamDead && !_userPaused && !exiting) {
        _reconnectNow();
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
      if (_isMovie) _savePlace();
      _pausedAt = clock.now();
      _controller?.pause();
    }
  }

  void _restartStallClock() {
    _lastPos = null;
    _lastAhead = null;
    _lastEnd = null;
    _lastProgress = clock.now();
    _lastData = clock.now();
  }

  void _checkAlive() {
    if (exiting || _archiveSeeking || _zapTimer != null) return;
    // Never fight a deliberate pause or a backgrounded app.
    if (_userPaused || _backgrounded) return;
    // Nothing has been set up yet — nothing to watch over.
    if (_dataSource == null) return;
    if (_kept != null && StreamKeeper.instance.isUnfit(_source!)) {
      // Nothing for the keeper: directly, then.
      if (!_archiveMode) {
        _setup(_source!, true);
      } else if (!_archiveUnfit) {
        _archiveUnfit = true; // another window, see [_startArchive]
        _startArchive(_archiveNowSec(), userAction: false);
      }
      return;
    }
    final video = _controller?.videoPlayerController;
    final value = video?.value;
    if (video == null || value == null) return;
    if (_isMovie) {
      if (_movieEnded || (value.initialized && !value.isPlaying)) return;
      if (_movieReady && !value.hasError && value.position > Duration.zero) {
        _moviePos = value.position;
      }
    }
    // The plugin polls the player only once it is playing. Ask during the start
    // as well: it is what tells "slowly loading" from "nothing is coming".
    if (!value.initialized && !value.hasError) {
      unawaited(video.position.then<void>((_) {}, onError: (_) {}));
    }
    final now = clock.now();
    final pos = value.position;
    final end = value.buffered.isEmpty
        ? Duration.zero
        : value.buffered.last.end;
    // Data loaded ahead of the picture. Both ends move together when the
    // window slides, so only real downloading changes this.
    final ahead = end - pos;
    final prevPos = _lastPos;
    final prevAhead = _lastAhead;
    final prevEnd = _lastEnd;
    _lastPos = pos;
    _lastAhead = ahead;
    _lastEnd = end;
    if ((prevAhead != null && ahead > prevAhead) ||
        (prevEnd != null && end > prevEnd)) {
      _lastData = now;
    }
    // Live and archive positions are relative to the playlist window, which
    // jumps back a segment each time the server drops one. So only forward
    // movement counts — otherwise a frozen stream whose window keeps sliding
    // passes for a playing one and is never recovered.
    if (prevPos != null && pos > prevPos) {
      _lastProgress = now;
      // Real playback — only this resets the backoff. (The `play` event can't:
      // it fires the moment play() is called, before anything has loaded, so
      // every failed reconnect used to reset it and the backoff never grew.)
      _reconnectAttempts = 0;
      _archiveResumeAt = null;
      _cancelRetry();
      _clearLost();
      if (!_progressSinceSetup) {
        _progressSinceSetup = true;
        _playedFormat = _dataSource?.videoFormat;
        _onFirstProgress();
      }
      return;
    }
    if (_retryTimer != null) return; // already being dealt with
    if (_keeperOnIt) {
      _lastData = now;
      if (now.difference(_lastProgress) >= _freezeLimit) _markLost();
      return;
    }
    // Picture frozen but data still arriving: a rebuffer on a slow line.
    // ExoPlayer resumes by itself once enough is in; rebuilding the stream now
    // would throw away everything downloaded so far and start from zero —
    // on a weak connection that turns one pause into an endless loop.
    //
    // Note this deliberately does NOT require isPlaying(): a player that died
    // on a fatal error, or one whose data source failed to load at all, reports
    // "not playing" and would otherwise stay dead forever.
    final frozen = now.difference(_lastProgress);
    final starved = now.difference(_lastData);
    final bool dead;
    if (!_progressSinceSetup) {
      final limit = _startLimits[
          _reconnectAttempts.clamp(0, _startLimits.length - 1)];
      dead = frozen >= limit && starved >= limit;
    } else {
      final limit = ahead > const Duration(seconds: 3)
          ? _decoderLimit
          : _freezeLimit;
      dead = frozen >= limit && starved >= _starveLimit;
    }
    if (dead) _reconnectNow();
  }

  // The provider is out of reach, and the keeper is trying to get through. The
  // player goes on by itself where it stopped as soon as that succeeds; to load
  // the stream anew would only cost time.
  bool get _keeperOnIt =>
      _kept != null &&
      _progressSinceSetup &&
      _retryTimer == null &&
      StreamKeeper.instance.troubled &&
      clock.now().difference(_lastProgress) < _keeperPatience;

  // Whether the keeper is to stand between the player and [url].
  bool _keeps(String url) =>
      widget.settings.steadyMode &&
      _isLive &&
      _reconnectAttempts <= _keeperTries &&
      _formatOf(url) == BetterPlayerVideoFormat.hls &&
      !StreamKeeper.instance.isUnfit(url);

  // Our address for [url], if the keeper is to stand in between.
  Future<String?> _keep(
    String url,
    Map<String, String> headers,
    bool live,
    bool again,
  ) async {
    if (!live || !_keeps(url) || (_archiveMode && _archiveUnfit)) return null;
    try {
      return await StreamKeeper.instance
          .open(url, headers, again: again, whole: _archiveMode)
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      return null;
    }
  }

  void _letGo() {
    final kept = _kept;
    _kept = null;
    if (kept != null) StreamKeeper.instance.close(kept);
  }

  void _cancelRetry() {
    _retryTimer?.cancel();
    _retryTimer = null;
  }

  void _clearLost() {
    _stopHostProbe();
    if (!_lost) return;
    _lost = false;
    if (mounted) setState(() {});
  }

  // Plans the next try after an error or a failed load.
  void _scheduleReconnect() {
    if (!mounted || exiting || _dataSource == null) return;
    if (_userPaused || _backgrounded) {
      // Not behind the viewer's back: it is reloaded when they come back.
      _streamDead = true;
      _clearLost();
      return;
    }
    if (_retryTimer != null) return;
    _markLost();
    final wait = _reconnectAttempts >= _idleAfterAttempts
        ? _idleRetryDelay
        : _retryDelays[_reconnectAttempts.clamp(0, _retryDelays.length - 1)];
    _reconnectAttempts++;
    _retryTimer = Timer(wait, () {
      _retryTimer = null;
      _reconnect();
    });
  }

  // Reconnects without waiting: the picture froze, or the network is back.
  void _reconnectNow() {
    _cancelRetry();
    _markLost();
    _reconnectAttempts++;
    _reconnect();
  }

  Future<void> _reconnect() async {
    final ds = _dataSource;
    if (!mounted || exiting || ds == null) return;
    if (_userPaused || _backgrounded) {
      _streamDead = true;
      _clearLost();
      return;
    }
    // A new start with a start's patience: in the archive a short request comes
    // first, and the watchdog must not cut in while it is under way.
    _restartStallClock();
    _progressSinceSetup = false;
    try {
      // In archive, resume from the moment that froze (not the programme
      // start, and not wherever the stale window would put it).
      if (_archiveMode && _archiveStartEpoch != null) {
        final at = _archiveResumeAt ??= _archiveNowSec();
        await _startArchive(at, userAction: false);
        return;
      }
      // Rebuild via _setup so the (possibly grown) auto-buffer applies.
      await _setup(_source ?? ds.url, ds.liveStream ?? false, again: true);
    } catch (_) {
      _scheduleReconnect();
    }
  }

  void _markLost() {
    if (!_lost && mounted) setState(() => _lost = true);
    if (_hostTimer != null) return;
    _hostUp = null;
    _hostTimer = Timer.periodic(_hostProbeEvery, (_) => _probeHost());
    _probeHost();
  }

  void _stopHostProbe() {
    _hostTimer?.cancel();
    _hostTimer = null;
    _hostUp = null;
  }

  // Can the stream's server be reached at all? Costs one TCP handshake. Only
  // the change from "no" to "yes" matters — that is the network coming back,
  // and waiting out a retry pause or a hung request then is time wasted. A
  // server that answers but has no stream is left to the ordinary retries.
  Future<void> _probeHost() async {
    final uri = _dataSource == null ? null : Uri.tryParse(_source ?? '');
    if (_hostProbing || uri == null || uri.host.isEmpty || uri.port == 0) {
      return;
    }
    _hostProbing = true;
    var up = false;
    try {
      final connecting = Socket.connect(
        uri.host,
        uri.port,
        timeout: _hostProbeEvery,
      );
      // A dead DNS server can hold the lookup far beyond the connect timeout.
      final socket = await connecting.timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          connecting.then((s) => s.destroy(), onError: (_) {});
          throw TimeoutException(null);
        },
      );
      socket.destroy();
      up = true;
    } catch (_) {
    } finally {
      _hostProbing = false;
    }
    if (!mounted || exiting || _hostTimer == null) return;
    final back = up && _hostUp == false;
    if (_hostUp != up) setState(() => _hostUp = up);
    if (!back || !_lost || _keeperOnIt) return;
    _reconnectAttempts = 0; // a fresh start: quick tries again
    // A load that began a moment ago already goes over the living network.
    final fresh =
        _retryTimer == null &&
        clock.now().difference(_loadStarted) < const Duration(seconds: 1);
    if (!fresh) _reconnectNow();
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
        opening: true,
      );
      return;
    }
    if (_isMovie) {
      _openedEpisode();
      try {
        _moviePos = await _savedPlace();
      } catch (_) {}
      if (!mounted || exiting) return;
    }
    await _setup(_ch.url!, _isLive);
  }

  // The plugin guesses the format from the text after the first dot of the file
  // name: an address without one crashes it, "my.channel.m3u8" is taken for a
  // plain file. Null = nothing in the address tells.
  static BetterPlayerVideoFormat? _formatOf(String url) {
    final name = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (name.endsWith('.m3u8')) return BetterPlayerVideoFormat.hls;
    if (name.endsWith('.mpd')) return BetterPlayerVideoFormat.dash;
    if (name.endsWith('.ism') || name.endsWith('/manifest')) {
      return BetterPlayerVideoFormat.ss;
    }
    if (RegExp(r'\.(ts|mp4|mkv|avi|mov|webm|flv|m4v|mp3|aac)$').hasMatch(name)) {
      return BetterPlayerVideoFormat.other;
    }
    return null;
  }

  // Hands [url] to the player. Returns as soon as that is done; for a film,
  // once it is loaded and at the right place. Failures are retried from here.
  // [again]: the same stream once more, not a new wish of the viewer's.
  Future<void> _setup(String url, bool live, {bool again = false}) async {
    final load = ++_loadId;
    _dataSource = null; // an error of the old stream no longer matters
    _cancelRetry();
    final hdr = await _channelHeaders();
    // The user may have zapped away while the headers were being read.
    if (!mounted || exiting || load != _loadId) return;
    final kept = await _keep(url, hdr, live, again);
    if (!mounted || exiting || load != _loadId) return;
    final held = kept == null ? await _hold(url, hdr) : null;
    if (!mounted || exiting || load != _loadId) return;
    if (kept == null) _letGo();
    _kept = kept;
    _source = url;
    final buffering = _bufferingConfig();
    final ds = BetterPlayerDataSource(
      BetterPlayerDataSourceType.network,
      kept ?? held ?? url,
      liveStream: live,
      headers: hdr.isNotEmpty ? hdr : null,
      bufferingConfiguration: buffering,
      // Unknown: a plain stream first, HLS on the next try, and so on.
      videoFormat:
          _formatOf(url) ??
          _playedFormat ??
          (_reconnectAttempts.isOdd
              ? BetterPlayerVideoFormat.hls
              : BetterPlayerVideoFormat.other),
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
          // To be read from the sofa.
          subtitlesConfiguration: const BetterPlayerSubtitlesConfiguration(
            fontSize: 26,
            bottomPadding: 36,
          ),
        ),
      );
      controller.addEventsListener(_onEvent);
    }
    // Each attempt restarts the stall clock, so "never produced a first frame"
    // counts as a stall and the watchdog retries it.
    _restartStallClock();
    _loadStarted = clock.now();
    _progressSinceSetup = false;
    _streamDead = false;
    _movieReady = false;
    _movieEnded = false;
    _tracksDue = clock.now();
    _oldAudio = controller.betterPlayerAsmsAudioTracks;
    final loading = controller.setupDataSource(ds);
    // Owned from the first moment: whatever happens next — a zap, Back, a
    // reconnect — works on this player instead of leaving it to load unseen.
    setState(() {
      _controller = controller;
      _controllerBuffering = buffering;
      _loading = true;
    });
    final done = _finishLoad(controller, loading, load);
    // A film waits: _init and a reconnect have to put it back in its place.
    // A channel doesn't, the watchdog looks after it.
    if (_isMovie) {
      await done;
    } else {
      unawaited(done);
    }
  }

  Future<void> _finishLoad(
    BetterPlayerController controller,
    Future<void> loading,
    int load,
  ) async {
    try {
      await loading;
      if (!mounted || exiting || load != _loadId || !_isMovie) return;
      if (_moviePos > Duration.zero) await controller.seekTo(_moviePos);
      if (load == _loadId) _movieReady = true;
    } catch (_) {
      // Load failed outright (DNS down right after a reboot, dead host, …).
      if (mounted && !exiting && load == _loadId) _scheduleReconnect();
    }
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
  }

  BetterPlayerBufferingConfiguration _bufferingConfig() {
    if (widget.settings.lowLatency &&
        _isLive &&
        !_archiveMode &&
        _kept == null) {
      return const BetterPlayerBufferingConfiguration(
        minBufferMs: 5000,
        maxBufferMs: 15000,
        bufferForPlaybackMs: 1000,
        bufferForPlaybackAfterRebufferMs: 2000,
      );
    }
    // bufferSeconds <= 0 means "Auto": start moderate, grow on repeated stalls.
    final configured = widget.settings.bufferSeconds;
    // A film is all there at once: the player itself can hold more of it, no
    // keeper needed. Not too much, a minute of 4K is 120 MB.
    final film = _isMovie && widget.settings.steadyMode;
    final sec = configured > 0
        ? configured
        : max(_autoBufferSec, film ? 40 : 0);
    final ms = sec * 1000;
    return BetterPlayerBufferingConfiguration(
      minBufferMs: ms,
      maxBufferMs: (film ? ms * 3 ~/ 2 : ms * 2).clamp(30000, 600000),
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
        _lastProgress = clock.now();
        _movieEnded = false;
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
        _movieReady = false;
        if (mounted) setState(() => _buffering = false);
        _scheduleReconnect();
        break;
      case BetterPlayerEventType.finished:
        if (_isMovie) {
          _onFilmEnd();
        } else if (!_archiveMode) {
          _scheduleReconnect();
        }
        break;
      // Tracks are reported only after the stream is prepared; rebuild so the
      // audio-track button (shown for streams with a choice) appears then.
      case BetterPlayerEventType.initialized:
        _loading = false;
        _clearLost();
        if (mounted) setState(() {});
        break;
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
    final now = clock.now();
    _rebufferTimes.add(now);
    _rebufferTimes.removeWhere(
      (t) => now.difference(t) > const Duration(minutes: 2),
    );
    if (_rebufferTimes.length >= 3 && _autoBufferSec < 90) {
      _autoBufferSec = (_autoBufferSec + 15).clamp(20, 90);
      _rebufferTimes.clear();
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
    if (_dataSource == null || _source != _archiveUrl) return;
    final v = _controller?.videoPlayerController?.value;
    if (v == null || !v.initialized) return;
    // Loaded but not asked for its position yet: this zero is no position, and
    // taken for one it would put the whole archive clock off.
    if (v.position == Duration.zero) return;
    final firstLook = track.measuredLead == null;
    track.sample(
      v.position,
      clock.now(),
      running: !_userPaused && !_backgrounded && !_buffering,
    );
    // Where this stream started inside its window: the next request aims
    // exactly that much earlier.
    if (firstLook && track.measuredLead != null && _kept == null) {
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
    final held = _archiveResumeAt;
    if (held != null) return held;
    _trackArchive();
    return _archiveStartEpoch! +
        (_archiveTrack?.played ?? _archiveLead).inSeconds;
  }

  // The real-world time of what is on screen — comparable with EPG times.
  DateTime _archiveRealNow() => DateTime.fromMillisecondsSinceEpoch(
    _archiveNowSec() * 1000,
    isUtc: true,
  ).add(_archiveClockLead);

  Future<Map<String, String>> _channelHeaders([Channel? of]) async {
    final ChannelHttpHeaders? headers;
    try {
      headers = await Sql.getChannelHeaders((of ?? _ch).id!);
    } catch (_) {
      return const {}; // better to try without them than not to play at all
    }
    return <String, String>{
      if (headers?.referrer != null) "Referer": headers!.referrer!,
      if (headers?.httpOrigin != null) "Origin": headers!.httpOrigin!,
      if (headers?.userAgent != null) "User-Agent": headers!.userAgent!,
    };
  }

  // Reads the archive playlist before the player does: its first segment says
  // exactly where the stream starts (and the channel's segment grid), and an
  // empty one says the moment isn't recorded (yet). Small (~1 KB). No status:
  // no answer at all, the player simply goes ahead.
  Future<({int? status, ArchiveProbe? probe})> _probeArchive(
    String url,
    int utc,
  ) async {
    try {
      final resp = await http
          .get(Uri.parse(url), headers: await _channelHeaders())
          .timeout(const Duration(seconds: 6));
      return (
        status: resp.statusCode,
        probe: resp.statusCode == 200
            ? parseArchivePlaylist(resp.body, requestedUtc: utc)
            : null,
      );
    } catch (_) {
      return (status: null, probe: null);
    }
  }

  // The server is asked again this long after it refused to open a recording: a
  // 502 also comes from an overloaded server, a 403 from the stream just left
  // still counting as open.
  static const _archiveAskAgain = [Duration(seconds: 1), Duration(seconds: 2)];
  // A recording that was playing is given more patience before the viewer is
  // taken out of it.
  static const _archiveMaxRefusals = 10;
  // Nothing recorded this close to now is a matter of time, not a gap.
  static const _archiveFreshSec = 15 * 60;
  int _archiveRefusals = 0;

  // Plays the archive so the picture shows [target] (archive time, seconds),
  // snapped to the channel's segment grid — down, or up for a jump forward.
  // Too close to now for the server to have anything: plays live instead.
  // [opening]: a recording was picked and nothing of it has played yet, so when
  // the server refuses there is no place to hold on to.
  Future<void> _startArchive(
    int target, {
    bool userAction = true,
    bool opening = false,
    bool roundUp = false,
  }) async {
    final now = epgNow().millisecondsSinceEpoch ~/ 1000;
    final days = _ch.catchupDays;
    if (days != null && days > 0) {
      final oldest = now - days * 86400 + 120;
      if (target < oldest) target = oldest;
    }
    // The player starts [_archiveLead] into the window, so the window has to
    // start that much before the target. The keeper makes it start at once.
    final kept = _keeps(_ch.url ?? '') && !_archiveUnfit;
    final lead = kept ? Duration.zero : _archiveLead;
    final utc = archiveRequestUtc(
      landingSec: target - lead.inSeconds,
      gridOffsetMs: _archiveGridMs,
      segmentMs: _archiveSegMs,
      roundUp: roundUp,
    );
    if (userAction) {
      _session++;
      _reconnectAttempts = 0;
      // The stream being left needs no more looking after.
      _cancelRetry();
      _dataSource = null;
      _archiveResumeAt = null;
    }
    if (userAction || opening) _archiveRefusals = 0;
    final session = _session;
    final request = ++_archiveRequest;
    bool outdated() =>
        !mounted ||
        exiting ||
        session != _session ||
        request != _archiveRequest; // a newer one took over
    final url = utc > now - _archiveMinLagSec ? null : _timeshiftUrl(utc);
    if (url == null) {
      if (userAction) _toast(S.of(context).live);
      await _playLive();
      return;
    }
    var answer = await _probeArchive(url, utc);
    if (!mounted || outdated()) return;
    bool refused() =>
        answer.status != null && (answer.probe == null || answer.probe!.empty);
    final fresh = now - utc < _archiveFreshSec;
    if (opening && !fresh) {
      for (final pause in _archiveAskAgain) {
        if (!refused()) break;
        await Future<void>.delayed(pause);
        if (!mounted || outdated()) return;
        answer = await _probeArchive(url, utc);
        if (!mounted || outdated()) return;
      }
    }
    final probe = answer.probe;
    if (fresh && probe != null && probe.empty) {
      if (userAction) _toast(S.of(context).live);
      await _playLive();
      return;
    }
    if (refused()) {
      // The answer to a refusal used to be the reconnect spinner, for ever.
      if (opening || ++_archiveRefusals >= _archiveMaxRefusals) {
        // A full house says nothing about the archive.
        if (opening && !const [401, 403, 429].contains(answer.status)) {
          _setArchiveOk(false);
          unawaited(ArchiveStatus.remember(_ch, false));
        }
        _toast(S.of(context).archiveFailed);
        await _playLive();
        return;
      }
    } else if (probe != null) {
      _archiveRefusals = 0;
      if (_archiveOk != true) _setArchiveOk(true);
      unawaited(ArchiveStatus.remember(_ch, true));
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
    _archiveTrack = ArchiveTracker(lead);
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
    final p = epgProgramAt(programs, at);
    if (p != null) _currentProgram = p;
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
      final ch = _ch;
      final guide = await fetchAllPrograms(url, cachedOnly: true);
      final progs = epgProgramsFor(guide, ch.name);
      if (!mounted || progs.isEmpty || !_archiveMode || ch != _ch) return;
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
    // Kept while a broken stream is being brought back, so that the pauses
    // between tries still grow.
    if (!_lost) _reconnectAttempts = 0;
    _archiveMode = false;
    _currentProgram = null;
    _archiveStartEpoch = null;
    _archiveTrack = null;
    _archiveResumeAt = null;
    _pausedAt = null;
    await _setup(_ch.url!, true);
  }

  Future<void> _playArchive(EpgProgram p) async {
    // p.start is an absolute instant (parsed with the EPG's own +0300), so
    // neither the device timezone nor the display setting enters here.
    _currentProgram = p;
    await _startArchive(
      _archiveSecFor(p.start.subtract(_archivePreRoll)),
      opening: true,
    );
  }

  // Loads & filters the archive programme list. Reads the shared guide cache —
  // the same one the grid and the "now playing" marquee use — so this is a map
  // lookup once the guide is loaded, not another EPG download per channel. The
  // first load still runs in a background isolate; the sheet shows a spinner
  // meanwhile and the video keeps playing.
  Future<List<EpgProgram>> _loadPrograms() async {
    final url = widget.settings.extendedArchive
        ? archiveEpgUrl
        : widget.settings.epgUrl.trim();
    if (url.isEmpty) return [];
    final ch = _ch;
    var all = await fetchPrograms(url, ch.name);
    if (ch == _ch) {
      // Kept only for the channel it was loaded for: the first download takes
      // minutes, and the viewer may have moved on meanwhile.
      if (all.isEmpty) all = _programs ?? all;
      if (all.isNotEmpty) _programs = all;
    }
    final now = epgNow();
    // Never list further back than the provider keeps — those entries would
    // just play nothing.
    final kept = ch.catchupDays ?? 0;
    final days = kept > 0 ? min(kept, 7) : 7;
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
          // No provider archive on this channel: nothing to rewind to. A failed
          // attempt earlier doesn't count: it may have been a bad moment.
          if (!_ch.hasCatchup) {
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
    if (_isMovie && _index > 0)
      _ControlAction(Icons.skip_previous, () => _openEpisode(-1)),
    _ControlAction(Icons.replay_30, () => _seekRelative(-30)),
    _ControlAction(Icons.replay_5, () => _seekRelative(-5)),
    _ControlAction(_isPlaying ? Icons.pause : Icons.play_arrow, _togglePlay),
    _ControlAction(Icons.forward_5, () => _seekRelative(5)),
    _ControlAction(Icons.forward_30, () => _seekRelative(30)),
    if (_hasNext) _ControlAction(Icons.skip_next, () => _openEpisode(1)),
    if (_ch.sourceId != Channel.portalSource)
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
    if (_isMovie && _subtitles.isNotEmpty)
      _ControlAction(Icons.subtitles, _openSubtitles),
    if (_qualities.length > 1)
      _ControlAction(Icons.high_quality, _openQuality),
    _ControlAction(Icons.aspect_ratio, _cycleAspect),
    // Programme / history. Shown on every live channel, not just the ones with
    // catch-up: on a phone or tablet the overlay hides itself after 5 s and the
    // bottom menu is gone while watching, so this is the only way into the
    // guide. Channels without an archive still list what is (and was) on and
    // picking a past show just keeps the live stream running. Greyed out where
    // recordings didn't open last time.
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
    // Replaces the previous one: queued up, the names of channels skipped long
    // ago would keep coming for seconds.
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          duration: const Duration(milliseconds: 900),
        ),
      );
  }

  void _togglePlay() {
    final c = _controller;
    if (c == null) return;
    if (_movieEnded) {
      _cancelNext();
      _userPaused = false;
      _windTarget = Duration.zero; // once more from the start
      _applyWind();
      return;
    }
    if (c.isPlaying() ?? false) {
      _userPaused = true; // deliberate pause — the watchdog must leave it alone
      _trackArchive();
      // Many leave it paused and switch the box off at the wall.
      if (_isMovie) _savePlace();
      _pausedAt = clock.now();
      c.pause();
    } else {
      // The archive window kept sliding during the pause; after more than a
      // few seconds the segments the player would continue with are gone and
      // the resume fails or lands elsewhere. Re-request from the paused moment.
      final pausedAt = _pausedAt;
      if (_archiveMode &&
          _archiveStartEpoch != null &&
          pausedAt != null &&
          (_streamDead ||
              clock.now().difference(pausedAt) > _archiveReanchorAfterPause)) {
        _startArchive(_archiveNowSec()); // read while still counted as paused
        return;
      }
      _userPaused = false;
      _pausedAt = null;
      if (_streamDead) {
        _reconnectNow(); // the connection was lost during the pause
        return;
      }
      _restartStallClock();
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
    if (_isMovie) {
      _wind(Duration(seconds: seconds));
      return;
    }
    var target = _position + Duration(seconds: seconds);
    if (target < Duration.zero) target = Duration.zero;
    final dur = _duration;
    if (dur > Duration.zero && target > dur) target = dur;
    _restartStallClock();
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
    final now = _audio ?? _controller?.betterPlayerAsmsAudioTrack;
    final picked = await _pick(S.of(context).selectAudio, [
      for (final (i, t) in tracks.indexed)
        t.label ?? t.language ?? 'Audio ${i + 1}',
    ], tracks.indexWhere((t) => t.id == now?.id && t.label == now?.label));
    if (picked == null || !mounted) return;
    _audio = tracks[picked];
    _setAudio(tracks[picked]);
  }

  // The plugin ignores a track whose language is not given.
  void _setAudio(BetterPlayerAsmsAudioTrack t) => _controller?.setAudioTrack(
    t.language != null
        ? t
        : BetterPlayerAsmsAudioTrack(id: t.id, label: t.label, language: ''),
  );

  Future<int?> _pick(String title, List<String> names, int current) =>
      showDialog<int>(
        context: context,
        builder: (ctx) => SelectDialog(
          title: title,
          selected: current < 0 ? 0 : current,
          action: (id) => Navigator.of(ctx).pop(id),
          data: [
            for (final (i, name) in names.indexed) IdData(id: i, data: name),
          ],
        ),
      );

  // ---- Films ----------------------------------------------------------------

  bool get _hasNext => _isMovie && _index + 1 < _playlist.length;

  void _wind(Duration by) => _windTo((_windTarget ?? _position) + by);

  void _windTo(Duration to, {bool dropped = true}) {
    _resetHideTimer();
    final last = _duration - _windTail;
    if (!_movieReady || last <= Duration.zero) return; // nothing to wind yet
    _cancelNext();
    if (to > last) to = last;
    if (to < Duration.zero) to = Duration.zero;
    _windFrom ??= _position;
    setState(() => _windTarget = to);
    _windTimer?.cancel();
    if (dropped) _windTimer = Timer(_windSettle, _applyWind);
  }

  Future<void> _applyWind() async {
    _windTimer?.cancel();
    final to = _windTarget;
    final c = _controller;
    if (to == null || c == null) return;
    _restartStallClock();
    final over = _movieEnded;
    _movieEnded = false;
    _moviePos = to;
    final from = _windFrom;
    _windFrom = null;
    if (from != null) _intro?.jumped(from.inSeconds, to.inSeconds);
    try {
      await c.seekTo(to);
      if (over && !_userPaused) await c.play();
    } catch (_) {
      // Failed meanwhile: the reconnect puts the film to [_moviePos].
    }
    // Held until now, or the bar would jump back for a moment.
    if (mounted && _windTarget == to) setState(() => _windTarget = null);
  }

  void _cancelWind() {
    _windTimer?.cancel();
    _windFrom = null;
    setState(() => _windTarget = null);
  }

  void _openedEpisode() {
    _intro?.opened(_ch.id ?? 0);
    widget.season?.onEpisode?.call(_ch);
  }

  void _skipIntro() {
    final to = _intro?.take();
    if (to == null) return;
    setState(() {
      _offerSkip = false;
      _windTarget = Duration(seconds: to);
    });
    _applyWind();
  }

  // One press is ten seconds. Held down, the steps grow, but a short episode
  // must not fly past.
  void _windKey(KeyEvent event, bool forward) {
    final now = clock.now();
    if (event is KeyDownEvent) {
      _windHeld = 0;
    } else {
      final last = _lastWind;
      if (last != null && now.difference(last) < _windRepeat) return;
      _windHeld++;
    }
    _lastWind = now;
    final most = max(10, _duration.inSeconds ~/ 100);
    final step = min(_windHeld < 10 ? 10 : _windHeld < 30 ? 30 : 60, most);
    _wind(Duration(seconds: forward ? step : -step));
  }

  // Keys that mean something else in a film; null = as everywhere.
  KeyEventResult? _onFilmKey(KeyEvent event, LogicalKeyboardKey k) {
    final pressed = event is KeyDownEvent;
    final enter =
        k == LogicalKeyboardKey.select || k == LogicalKeyboardKey.enter;
    if (_nextIn != null && enter) {
      if (pressed) _openEpisode(1);
      return KeyEventResult.handled;
    }
    if (_offerSkip && !_controlsVisible && enter) {
      if (pressed) _skipIntro();
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaPlayPause ||
        k == LogicalKeyboardKey.mediaPlay ||
        k == LogicalKeyboardKey.mediaPause) {
      if (pressed) {
        final playing = _controller?.isPlaying() ?? false;
        if (k == LogicalKeyboardKey.mediaPlayPause ||
            playing == (k == LogicalKeyboardKey.mediaPause)) {
          _togglePlay();
        }
        _showControls();
      }
      return KeyEventResult.handled;
    }
    if (k == LogicalKeyboardKey.mediaTrackNext ||
        k == LogicalKeyboardKey.mediaTrackPrevious) {
      if (pressed) {
        _openEpisode(k == LogicalKeyboardKey.mediaTrackNext ? 1 : -1);
      }
      return KeyEventResult.handled;
    }
    final media =
        k == LogicalKeyboardKey.mediaFastForward ||
        k == LogicalKeyboardKey.mediaRewind;
    final forward =
        k == LogicalKeyboardKey.arrowRight ||
        k == LogicalKeyboardKey.mediaFastForward;
    if (media ||
        ((forward || k == LogicalKeyboardKey.arrowLeft) &&
            (!_controlsVisible || _onBar))) {
      if (!_controlsVisible) _showControls();
      setState(() => _onBar = true);
      _windKey(event, forward);
      return KeyEventResult.handled;
    }
    if (!_controlsVisible) return null;
    if (k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.arrowDown) {
      setState(() => _onBar = k == LogicalKeyboardKey.arrowUp);
      _resetHideTimer();
      return KeyEventResult.handled;
    }
    if (enter && _onBar) {
      if (pressed) _windTarget == null ? _togglePlay() : _applyWind();
      _resetHideTimer();
      return KeyEventResult.handled;
    }
    return null;
  }

  // Twice a second while a film is open.
  void _watchFilm() {
    _restoreTracks();
    if (!_movieReady || _userPaused || _movieEnded) return;
    // Not only on the way out: boxes are switched off at the wall.
    if (clock.now().difference(_placeSaved) >= const Duration(minutes: 1)) {
      _savePlace();
    }
    final offer =
        _windTarget == null &&
        (_intro?.tick(_position.inSeconds, _duration.inSeconds) ?? false);
    if (offer != _offerSkip) setState(() => _offerSkip = offer);
  }

  void _savePlace({bool movingOn = false}) {
    _placeSaved = clock.now();
    final id = _ch.id;
    if (id == null) return;
    // A player that failed, or hasn't loaded yet, reports zero: keep the place
    // known from before.
    final pos = _movieReady && _position > Duration.zero
        ? _position
        : _moviePos;
    final place = placeToKeep(
      at: pos,
      length: _movieReady ? _duration : Duration.zero,
      ended: _movieEnded,
      seenBefore: _seenBefore,
      movingOn: movingOn,
    );
    if (place == null) return;
    unawaited(
      Sql.setPosition(
        id,
        place,
        length: _movieReady ? _duration.inSeconds : 0,
      ).then<void>((_) {}, onError: (_) {}),
    );
  }

  // A fresh load is prepared: bring back the audio and subtitles chosen before.
  void _restoreTracks() {
    final since = _tracksDue;
    final c = _controller;
    if (since == null || c == null || !(c.isVideoInitialized() ?? false)) {
      return;
    }
    // The plugin reads the tracks from the playlist on its own. Until it has,
    // it still holds those of the previous load.
    final tracks = c.betterPlayerAsmsAudioTracks;
    final read = tracks != null && !identical(tracks, _oldAudio);
    if (!read && clock.now().difference(since) < const Duration(seconds: 6)) {
      return;
    }
    _tracksDue = null;
    final wanted = _audio;
    if (wanted != null) {
      final same = !read
          ? wanted
          : tracks.where((t) => t.label == wanted.label).firstOrNull ??
                tracks.where((t) => t.language == wanted.language).firstOrNull;
      if (same != null) _setAudio(same);
    }
    final subtitle = _subtitle;
    if (subtitle != null) _setSubtitle(subtitle);
    if (mounted) setState(() {});
  }

  List<BetterPlayerSubtitlesSource> get _subtitles => [
    for (final s
        in _controller?.betterPlayerSubtitlesSourceList ??
            const <BetterPlayerSubtitlesSource>[])
      if (s.type != BetterPlayerSubtitlesSourceType.none) s,
  ];

  void _setSubtitle(String name) {
    final found = _subtitles.where((s) => (s.name ?? '') == name).firstOrNull;
    _controller?.setupSubtitleSource(
      found ??
          BetterPlayerSubtitlesSource(
            type: BetterPlayerSubtitlesSourceType.none,
          ),
    );
  }

  Future<void> _openSubtitles() async {
    final s = S.of(context);
    final names = [for (final t in _subtitles) t.name ?? ''];
    final now = _controller?.betterPlayerSubtitlesSource;
    final picked = await _pick(
      s.subtitles,
      [s.subtitlesOff, ...names],
      now?.type == BetterPlayerSubtitlesSourceType.none
          ? 0
          : names.indexOf(now?.name ?? '') + 1,
    );
    if (picked == null || !mounted) return;
    _setSubtitle(_subtitle = picked == 0 ? '' : names[picked - 1]);
  }

  // Qualities the film comes in, best first.
  List<int> get _qualities {
    if (!_isMovie) return const [];
    final held = _heldQuality == null ? null : _master;
    if (held != null) return held.qualities;
    return {
      for (final t
          in _controller?.betterPlayerAsmsTracks ??
              const <BetterPlayerAsmsTrack>[])
        if ((t.height ?? 0) > 0) linesOf(t.width ?? 0, t.height!),
    }.toList()..sort((a, b) => b.compareTo(a));
  }

  Future<void> _openQuality() async {
    final s = S.of(context);
    final qualities = _qualities;
    final picked = await _pick(s.quality, [
      s.qualityAuto,
      for (final q in qualities) qualityName(q),
    ], qualities.indexOf(_heldQuality ?? 0) + 1);
    if (picked == null || !mounted) return;
    final wanted = picked == 0 ? null : qualities[picked - 1];
    if (wanted == _heldQuality) return;
    _quality = wanted;
    if (_movieReady && _position > Duration.zero) _moviePos = _position;
    _userPaused = false;
    _reconnectAttempts = 0;
    await _setup(_ch.url!, false);
    if (mounted && wanted != null && _heldQuality == null) {
      _quality = null;
      _toast(s.qualityFailed);
    }
  }

  // Our address for the film in the chosen quality; null = as the provider
  // has it, which is also the way out of any trouble with ours.
  Future<String?> _hold(String url, Map<String, String> headers) async {
    _heldQuality = null;
    final wanted = _quality;
    if (!_isMovie ||
        wanted == null ||
        _reconnectAttempts > _keeperTries ||
        _formatOf(url) != BetterPlayerVideoFormat.hls) {
      return null;
    }
    try {
      final master = _master ??= await FilmMaster.fetch(
        url,
        headers,
      ).timeout(const Duration(seconds: 6));
      if (master == null || master.qualities.length < 2) return null;
      final lines = master.nearest(wanted);
      final address = await MasterHost.instance.serve(master.only(lines));
      _heldQuality = lines;
      return address;
    } catch (_) {
      return null;
    }
  }

  void _onFilmEnd() {
    if (_movieEnded || !_movieReady || !mounted || exiting) return;
    _movieEnded = true;
    _savePlace();
    if (_hasNext) {
      _hideControls();
      setState(() => _nextIn = _nextAfter);
      _nextTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        final left = _nextIn! - 1;
        if (left > 0) {
          setState(() => _nextIn = left);
        } else {
          _openEpisode(1);
        }
      });
    } else if (mounted) {
      _showControls();
    }
  }

  void _cancelNext() {
    _nextTimer?.cancel();
    if (_nextIn != null && mounted) setState(() => _nextIn = null);
  }

  Future<void> _openEpisode(int by) async {
    final to = _index + by;
    if (!_isMovie || to < 0 || to >= _playlist.length) return;
    _cancelNext();
    _windTimer?.cancel();
    if (!_movieEnded) _savePlace(movingOn: by > 0);
    final aspect = _aspectIdx;
    _changeChannel(() => _index = to);
    _aspectIdx = aspect; // the picture keeps the shape the viewer gave it
    _windTarget = null;
    _master = null;
    _moviePos = Duration.zero;
    _movieReady = false;
    _movieEnded = false;
    _windFrom = null;
    _offerSkip = false;
    _openedEpisode();
    await _controller?.pause(); // not the old one while the new one loads
    _userPaused = false;
    final session = _session;
    try {
      _moviePos = await _savedPlace();
    } catch (_) {}
    if (!mounted || exiting || session != _session) return;
    await _setup(_ch.url!, false);
  }

  Future<Duration> _savedPlace() async {
    _seenBefore = false;
    final place = await Sql.getPosition(_ch.id!) ?? 0;
    _seenBefore = place == seenToTheEnd;
    return Duration(seconds: max(0, place));
  }

  void _showControls() {
    _syncArchiveProgram();
    if (_isMovie) {
      _onBar = false;
      _focusedIndex = _controls.indexWhere((c) => c.onTap == _togglePlay);
    }
    setState(() => _controlsVisible = true);
    _resetHideTimer();
    _loadLiveProgram(); // refresh the "now" programme each time controls open
  }

  void _hideControls() {
    _hideTimer?.cancel();
    setState(() {
      _controlsVisible = false;
      _onBar = false;
    });
  }

  void _resetHideTimer() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 5), () {
      if (mounted) _hideControls();
    });
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    _resetInactivityTimer(); // any remote activity resets the inactivity timer
    final k = event.logicalKey;
    final controls = _controls;
    if (_isMovie) {
      final result = _onFilmKey(event, k);
      if (result != null) return result;
    }
    // Channel zapping (live only): up = previous, down = next. Also honours the
    // hardware Channel +/- keys when present.
    if (_isLive &&
        (k == LogicalKeyboardKey.arrowUp ||
            k == LogicalKeyboardKey.arrowDown ||
            k == LogicalKeyboardKey.channelUp ||
            k == LogicalKeyboardKey.channelDown)) {
      final last = _lastZap;
      if (event is KeyRepeatEvent &&
          last != null &&
          clock.now().difference(last) < _zapRepeat) {
        return KeyEventResult.handled;
      }
      final up =
          k == LogicalKeyboardKey.arrowUp || k == LogicalKeyboardKey.channelUp;
      _zap(up ? -1 : 1);
      return KeyEventResult.handled;
    }
    if (_offer.isNotEmpty && !_controlsVisible) {
      if (k == LogicalKeyboardKey.arrowLeft ||
          k == LogicalKeyboardKey.arrowRight) {
        final step = k == LogicalKeyboardKey.arrowLeft ? -1 : 1;
        setState(() {
          _offerTouched = true;
          _offerIndex = (_offerIndex + step).clamp(0, _offer.length - 1);
        });
        return KeyEventResult.handled;
      }
      if (k == LogicalKeyboardKey.select || k == LogicalKeyboardKey.enter) {
        if (event is KeyDownEvent) _pickOffered();
        return KeyEventResult.handled;
      }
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
        if (_nextIn != null) {
          _cancelNext();
        } else if (_windTarget != null) {
          _cancelWind();
        } else if (_controlsVisible) {
          _hideControls();
        } else if (_offer.isNotEmpty) {
          _offerDismissed = true;
          _closeOffer();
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
                if (_waiting)
                  Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(color: Colors.white),
                        if (_lost && _offer.isEmpty) ...[
                          const SizedBox(height: 16),
                          Text(
                            S.of(context).reconnecting,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 18,
                              shadows: [
                                Shadow(color: Colors.black, blurRadius: 6),
                              ],
                            ),
                          ),
                        ],
                        if (_offer.isNotEmpty) _buildOffer(context),
                      ],
                    ),
                  ),
                _buildOverlay(context),
                if (_nextIn != null) _buildNext(context),
                if (_offerSkip && !_controlsVisible) _buildSkip(context),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOffer(BuildContext context) {
    final s = S.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(32, 20, 32, 0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _hostUp == false ? s.serverUnreachable : s.otherStreams,
            textAlign: TextAlign.center,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 16,
              shadows: [Shadow(color: Colors.black, blurRadius: 6)],
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final (i, o) in _offer.indexed)
                _StreamTile(
                  name: o.channel.name,
                  selected: i == _offerIndex,
                  onTap: () {
                    _resetInactivityTimer();
                    _openStream(o.channel);
                  },
                ),
            ],
          ),
        ],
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
    final loaded = _controller?.videoPlayerController?.value.buffered;
    return FilmBar(
      position: _position,
      duration: _duration,
      buffered: loaded == null || loaded.isEmpty
          ? Duration.zero
          : loaded.last.end,
      target: _windTarget,
      focused: _controlsVisible && _onBar,
      onDrag: (to) => _windTo(to, dropped: false),
      onDrop: _applyWind,
    );
  }

  Widget _buildSkip(BuildContext context) {
    final s = S.of(context);
    return Positioned(
      right: 32,
      bottom: 32,
      child: GestureDetector(
        onTap: _skipIntro,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
          decoration: BoxDecoration(
            color: Colors.black87,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white, width: 2),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.fast_forward, color: Colors.white),
              const SizedBox(width: 10),
              Text(
                s.skipIntro,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildNext(BuildContext context) {
    final s = S.of(context);
    return Positioned(
      right: 32,
      bottom: 32,
      child: GestureDetector(
        onTap: () => _openEpisode(1),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 420),
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
          decoration: BoxDecoration(
            color: Colors.black87,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: Colors.white54),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                s.nextEpisodeIn(_nextIn!),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _hasNext ? _playlist[_index + 1].name : '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 15),
              ),
              const SizedBox(height: 4),
              Text(
                s.nextEpisodeHint,
                style: const TextStyle(color: Colors.white60, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildControlButtons() {
    final controls = _controls;
    return List.generate(controls.length, (i) {
      final focused = _controlsVisible && !_onBar && _focusedIndex == i;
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

  void onExit() async {
    if (exiting) return;
    exiting = true;
    // Leaving on purpose: forget the "currently watching" channel so the box
    // lands in the menu next time (Resume playback only continues a stream that
    // was interrupted by power-off, not one the user deliberately closed).
    Sql.setSetting('activeChannelId', null);
    if (_isMovie) _savePlace();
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
    _zapTimer?.cancel();
    _windTimer?.cancel();
    _nextTimer?.cancel();
    if (_isMovie) MasterHost.instance.close();
    _cancelRetry();
    _stopHostProbe();
    _letGo();
    _focusNode.dispose();
    _controller?.removeEventsListener(_onEvent); // dispose() pauses it first
    _controller?.dispose(forceDispose: true);
    super.dispose();
  }
}

/// One of the channel's other streams.
class _StreamTile extends StatelessWidget {
  final String name;
  final bool selected;
  final VoidCallback onTap;
  const _StreamTile({
    required this.name,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
        decoration: BoxDecoration(
          color: selected
              ? Colors.white
              : Colors.black.withValues(alpha: 0.75),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: selected ? Colors.white : Colors.white38,
            width: 2,
          ),
        ),
        child: Text(
          name,
          style: TextStyle(
            color: selected ? Colors.black : Colors.white,
            fontSize: 16,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

/// Archive programme list. Opens immediately and loads asynchronously so the
/// user can keep watching while the EPG is fetched/parsed in the background.
class _ArchiveSheet extends StatefulWidget {
  final Future<List<EpgProgram>> Function() load;
  final String Function(DateTime) stamp;
  // null = no recording was opened yet: the sheet says nothing.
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
        : S.of(context).archiveRefused;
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
