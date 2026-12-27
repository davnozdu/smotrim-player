import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:better_player_plus/better_player_plus.dart';
// ignore_for_file: implementation_imports, invalid_use_of_visible_for_testing_member
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart';
import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:open_tv/backend/film_master.dart';
import 'package:open_tv/backend/stream_keeper.dart';

/// What the line to the provider is doing.
enum Net {
  /// Segments arrive.
  up,

  /// They do, but barely: six seconds to the first byte, then a fifth of a
  /// second of video for every second of waiting.
  slow,

  /// Connections are refused or DNS fails: ExoPlayer runs out of its own
  /// retries in about 3 s and reports a fatal error.
  refused,

  /// Packets vanish. Nothing arrives and ExoPlayer needs ~35 s to give up.
  blackhole,
}

class FakePlayer {
  FakePlayer(this.id, this.buffering);
  final int id;
  final BetterPlayerBufferingConfiguration? buffering;
  // onCancel: otherwise cancelling waits on a future outside the test's clock.
  final events = StreamController<VideoEvent>(onCancel: () async {});
  String? url;
  VideoFormat? format;
  bool playWhenReady = false;
  bool ready = false;
  bool failed = false;
  bool disposed = false;
  Duration position = Duration.zero;
  Duration buffered = Duration.zero;
  bool ended = false;
  DateTime? waitingSince;

  /// The connection this load runs over is dead: nothing more will arrive on
  /// it, even though a new one would work.
  bool hung = false;

  /// A request sent into a black hole is only given up on 8 s later (the
  /// connect/read timeout), even if the line has come back meanwhile.
  DateTime? lostRequestUntil;
}

/// ExoPlayer as better_player_plus 1.2.1 presents it, reduced to what the
/// player reacts to: loading, playing, starving, failing, recovering.
class FakeExo extends VideoPlayerPlatform {
  static const step = Duration(milliseconds: 500);
  Timer? _tick;

  /// The plugin keeps the first platform instance it sees for good, so one
  /// fake serves the whole test file and is wiped between tests.
  void reset() {
    net = Net.up;
    players.clear();
    loads.clear();
    stuckUrls.clear();
    length = null;
    audio.clear();
    seeks.clear();
  }

  /// How long a film is. Left out, it is a minute long and never ends.
  Duration? length;

  /// Audio tracks asked for, and places jumped to.
  final audio = <({String? name, int? index})>[];
  final seeks = <Duration>[];

  /// Call inside the test body: the timer has to live on the test's clock.
  void start() => _tick = Timer.periodic(step, (_) => _step());

  Net net = Net.up;

  /// Streams that load for ever although the line is fine.
  final stuckUrls = <String>{};

  /// Media held ahead of the picture when all is well.
  Duration cushion = const Duration(seconds: 10);
  int _nextId = 1;
  final players = <int, FakePlayer>{};
  final loads = <({DateTime at, String url})>[];

  Iterable<FakePlayer> get alive => players.values.where((p) => !p.disposed);
  FakePlayer get current => alive.last;
  bool get playing =>
      alive.any((p) => p.ready && p.playWhenReady && p.buffered > p.position);

  void stop() => _tick?.cancel();

  void _step() {
    for (final p in alive.toList()) {
      if (p.url == null || p.failed) continue;
      // The keeper on this very device answers whatever the line is doing.
      final kept = p.url!.startsWith(FakeKeeper.base);
      if (net == Net.slow && !p.ready) {
        p.waitingSince ??= clock.now();
        if (clock.now().difference(p.waitingSince!).inSeconds < 6) continue;
        p.buffered += const Duration(milliseconds: 100);
        if (p.buffered < const Duration(milliseconds: 2500)) continue;
      }
      if (net == Net.blackhole && !kept) {
        p.lostRequestUntil = clock.now().add(const Duration(seconds: 8));
      }
      final waitsForTimeout =
          p.lostRequestUntil != null &&
          clock.now().isBefore(p.lostRequestUntil!);
      final up =
          net != Net.refused &&
          net != Net.blackhole &&
          !p.hung &&
          !waitsForTimeout &&
          !p.url!.contains('dead') &&
          !stuckUrls.any(p.url!.contains);
      if (up) {
        p.waitingSince = null;
        if (!p.ready) {
          p.ready = true;
          // The archive starts three segments into its playlist window.
          if (p.url!.contains('utc=')) p.position = const Duration(seconds: 30);
          p.buffered = p.position + cushion;
          p.events.add(VideoEvent(
            eventType: VideoEventType.initialized,
            key: null,
            duration: length ?? const Duration(seconds: 60),
            size: const Size(1280, 720),
          ));
          p.events.add(VideoEvent(eventType: VideoEventType.bufferingEnd, key: null));
        }
        if (p.ended) continue;
        if (p.playWhenReady) p.position += step;
        p.buffered = p.position + cushion;
        final end = length;
        if (end != null && p.position >= end) {
          p.ended = true;
          p.position = p.buffered = end;
          p.events.add(VideoEvent(eventType: VideoEventType.completed, key: null));
        }
      } else {
        if (p.ready && p.playWhenReady && p.position < p.buffered) {
          p.position += step; // eats what was buffered
          continue;
        }
        if (p.waitingSince == null) {
          p.waitingSince = clock.now();
          p.events.add(VideoEvent(eventType: VideoEventType.bufferingStart, key: null));
        }
        final gaveUp = kept && p.ready
            ? const Duration(minutes: 10)
            : net == Net.blackhole || p.hung || waitsForTimeout
            ? const Duration(seconds: 35)
            : const Duration(seconds: 3);
        if (clock.now().difference(p.waitingSince!) >= gaveUp) {
          p.failed = true;
          p.ready = false;
          p.events.addError(PlatformException(
            code: 'VideoError',
            message: 'Video player had error ExoPlaybackException: Source error',
          ));
        }
      }
    }
  }

  @override
  bool get isMock => true;
  @override
  Future<void> init() async {}
  @override
  Future<int?> create({
    BetterPlayerBufferingConfiguration? bufferingConfiguration,
  }) async {
    final id = _nextId++;
    players[id] = FakePlayer(id, bufferingConfiguration);
    return id;
  }

  @override
  Future<void> dispose(int? textureId) async {
    players[textureId]?.disposed = true;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int? textureId) =>
      players[textureId]!.events.stream;

  @override
  Future<void> setDataSource(int? textureId, DataSource dataSource) async {
    loads.add((at: clock.now(), url: dataSource.uri!));
    final p = players[textureId]!;
    p
      ..url = dataSource.uri
      ..format = dataSource.formatHint
      ..ready = false
      ..failed = false
      ..ended = false
      ..hung = false
      ..lostRequestUntil = null
      ..waitingSince = null
      ..position = Duration.zero
      ..buffered = Duration.zero;
  }

  @override
  Future<void> play(int? textureId) async =>
      players[textureId]?.playWhenReady = true;
  @override
  Future<void> pause(int? textureId) async =>
      players[textureId]?.playWhenReady = false;
  @override
  Future<void> seekTo(int? textureId, Duration? position) async {
    seeks.add(position!);
    players[textureId]
      ?..position = position
      ..ended = false;
  }

  @override
  Future<Duration> getPosition(int? textureId) async {
    final p = players[textureId]!;
    p.events.add(VideoEvent(
      eventType: VideoEventType.bufferingUpdate,
      key: null,
      buffered: [DurationRange(Duration.zero, p.buffered)],
    ));
    return p.position;
  }

  @override
  Future<DateTime?> getAbsolutePosition(int? textureId) async => null;
  @override
  Future<void> setLooping(int? textureId, bool looping) async {}
  @override
  Future<void> setVolume(int? textureId, double volume) async {}
  @override
  Future<void> setSpeed(int? textureId, double speed) async {}
  @override
  Future<void> setAspectRatio(int? textureId, String aspectRatio) async {}
  @override
  Future<void> setTrackParameters(int? t, int? w, int? h, int? b) async {}
  @override
  Future<void> setAudioTrack(int? textureId, String? name, int? index) async {
    // Before the stream is prepared ExoPlayer knows no tracks and ignores it.
    if (players[textureId]!.ready) audio.add((name: name, index: index));
  }

  @override
  Future<void> setMixWithOthers(int? textureId, bool mixWithOthers) async {}
  @override
  Widget buildView(int? textureId) => const SizedBox.expand();
}

/// Hands out addresses on this device and knows when the line is down.
class FakeKeeper extends StreamKeeper {
  FakeKeeper(this.exo);
  final FakeExo exo;
  static const base = 'http://127.0.0.1:1/';

  final opened = <({String url, bool again, bool whole})>[];
  String? open_;
  bool broken = false;
  final unfit = <String>{};

  @override
  bool isUnfit(String url) => unfit.contains(url);
  @override
  bool get troubled => open_ != null && exo.net != Net.up;
  @override
  Future<String> open(
    String url,
    Map<String, String> headers, {
    bool again = false,
    bool whole = false,
  }) async {
    if (broken) throw const SocketException('no server');
    opened.add((url: url, again: again, whole: whole));
    return open_ = '$base${opened.length}/live.m3u8';
  }

  @override
  void close(String address) {
    if (address == open_) open_ = null;
  }
}

/// Side requests (the plugin's own playlist prefetch, the archive probe) find
/// no network, so tests exercise the player alone and never leave the machine.
class NoHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _NoHttpClient();
}

class _NoHttpClient implements HttpClient {
  Future<HttpClientRequest> _refuse() async =>
      throw const SocketException('no network in tests');
  @override
  Future<HttpClientRequest> getUrl(Uri url) => _refuse();
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => _refuse();
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Hands out the playlists in [pages]; any other address finds no network.
class FakeWeb extends HttpOverrides {
  final pages = <String, String>{};

  /// How long a playlist takes to arrive.
  Duration delay = Duration.zero;
  @override
  HttpClient createHttpClient(SecurityContext? context) => _WebClient(this);
}

class _WebClient extends _NoHttpClient {
  _WebClient(this.web);
  final FakeWeb web;
  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    if (web.delay > Duration.zero) await Future<void>.delayed(web.delay);
    final text = web.pages['$url'];
    return text == null ? _refuse() : _WebRequest(text);
  }
}

class _WebRequest implements HttpClientRequest {
  _WebRequest(this.text);
  final String text;
  @override
  final HttpHeaders headers = _WebHeaders();
  @override
  Future<HttpClientResponse> close() async => _WebResponse(text);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _WebHeaders implements HttpHeaders {
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _WebResponse extends Stream<List<int>> implements HttpClientResponse {
  _WebResponse(this.text);
  final String text;
  @override
  int get statusCode => 200;
  @override
  List<RedirectInfo> get redirects => const [];
  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => Stream.value(utf8.encode(text)).listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// Keeps the playlist it is given instead of opening a port for it.
class FakeMasterHost extends MasterHost {
  final served = <String>[];
  bool broken = false;
  static const address = 'http://127.0.0.1:2/film/master.m3u8';
  @override
  Future<String> serve(String text) async {
    if (broken) throw const SocketException('no server');
    served.add(text);
    return address;
  }

  @override
  void close() {}
}

/// Bare connections to the stream's server succeed or fail with the line.
final class FakeLine extends IOOverrides {
  FakeLine(this.exo);
  final FakeExo exo;

  @override
  Future<Socket> socketConnect(
    dynamic host,
    int port, {
    dynamic sourceAddress,
    int sourcePort = 0,
    Duration? timeout,
  }) async {
    if (exo.net == Net.blackhole) {
      await Future<void>.delayed(timeout ?? const Duration(seconds: 60));
    }
    if (exo.net == Net.refused || exo.net == Net.blackhole) {
      throw const SocketException('no route');
    }
    return _FakeSocket();
  }
}

class _FakeSocket implements Socket {
  @override
  void destroy() {}
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
