import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

/// Stands between the player and the provider and keeps a live channel going
/// over a bad line.
///
/// A live playlist lists the last minute or so. ExoPlayer starts 30 s before
/// its end, so it can never hold more than 30 s, and when a connection breaks
/// for good it gives up and starts anew, losing what it had. The keeper
///  * begins at the oldest segment on offer, which doubles the reserve;
///  * holds what it has downloaded, also after the provider took it off;
///  * goes on with a broken segment from the byte where it stopped;
///  * is a server that never fails: when the provider is out of reach the
///    playlist just stops growing, and goes on where it stopped.
///
/// Segments are fetched one at a time, over one connection: the provider
/// allows two streams per subscriber.
///
/// Everything runs in an isolate of its own, away from the interface.
class StreamKeeper {
  /// One for the whole app: the provider counts streams, not screens.
  static StreamKeeper instance = StreamKeeper();

  Future<({SendPort port, String base})>? _server;
  int _lastId = 0;
  ({int id, String address})? _open;
  final _unfit = <String>{};
  final _troubled = <int>{};

  /// Whether [url] turned out to be something the keeper can't handle (not a
  /// live HLS playlist of plain segments). It plays directly then.
  bool isUnfit(String url) => _unfit.contains(url);

  /// The provider is out of reach at the moment. The keeper is on it: loading
  /// the channel again would not help.
  bool get troubled => _troubled.contains(_open?.id);

  /// Starts keeping [url] and returns the address to play. With [again] it goes
  /// on where the player left off, if this is what it was keeping. Whatever
  /// else was kept is let go at once. The provider isn't asked for anything
  /// until the player is.
  ///
  /// [whole]: a recording. It is played from the first segment of its playlist,
  /// not from a minute before the last.
  Future<String> open(
    String url,
    Map<String, String> headers, {
    bool again = false,
    bool whole = false,
  }) async {
    final id = ++_lastId;
    final ({SendPort port, String base}) server;
    try {
      server = await (_server ??= _start());
    } catch (_) {
      _server = null;
      rethrow;
    }
    final address = '${server.base}/$id/live.m3u8';
    if (id == _lastId) {
      _open = (id: id, address: address);
      _troubled.clear();
      server.port.send((
        id: id,
        url: url,
        headers: headers,
        again: again,
        whole: whole,
      ));
    }
    return address;
  }

  /// Lets go of the provider's stream, if [address] is still the one kept.
  void close(String address) {
    if (_open?.address != address) return;
    _open = null;
    _troubled.clear();
    _server?.then((s) => s.port.send(null), onError: (_) {});
  }

  Future<({SendPort port, String base})> _start() async {
    final ready = Completer<({SendPort port, String base})>();
    final inbox = ReceivePort();
    inbox.listen((message) {
      switch (message) {
        case (final SendPort port, final String base):
          ready.complete((port: port, base: base));
        case (final int id, final bool troubled):
          troubled ? _troubled.add(id) : _troubled.remove(id);
        case final String url:
          _unfit.add(url);
        default: // the isolate is gone: the next channel starts a new one
          inbox.close();
          _server = null;
          if (!ready.isCompleted) ready.completeError(StateError('keeper'));
      }
    });
    await Isolate.spawn(_run, inbox.sendPort, onExit: inbox.sendPort);
    return ready.future;
  }

  static Future<void> _run(SendPort out) async {
    final server = await KeeperServer.start(
      onTrouble: (id, troubled) => out.send((id, troubled)),
      onUnfit: out.send,
    );
    final inbox = ReceivePort();
    out.send((inbox.sendPort, server.base));
    inbox.listen((message) {
      if (message == null) {
        server.close();
      } else {
        final m =
            message
                as ({
                  int id,
                  String url,
                  Map<String, String> headers,
                  bool again,
                  bool whole,
                });
        server.open(m.id, m.url, m.headers, again: m.again, whole: m.whole);
      }
    });
  }
}

/// The local side: hands the player its playlist and segments.
class KeeperServer {
  KeeperServer._(this._http, this._key, this.onTrouble, this.onUnfit);
  final HttpServer _http;
  // Other apps on the box can reach the port, but not guess the address.
  final String _key;
  final void Function(int id, bool troubled)? onTrouble;
  final void Function(String url)? onUnfit;
  _Session? _session;

  String get base => 'http://127.0.0.1:${_http.port}/$_key';

  static Future<KeeperServer> start({
    void Function(int id, bool troubled)? onTrouble,
    void Function(String url)? onUnfit,
  }) async {
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final random = Random.secure();
    final key = [
      for (var i = 0; i < 4; i++)
        random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0'),
    ].join();
    final server = KeeperServer._(http, key, onTrouble, onUnfit);
    http.listen((r) => unawaited(server._answer(r)));
    return server;
  }

  void open(
    int id,
    String url,
    Map<String, String> headers, {
    bool again = false,
    bool whole = false,
  }) {
    final before = _session;
    if (again &&
        before != null &&
        before.url == url &&
        !before.stream.closed) {
      _session = _Session(id, before.stream..ranDry(), before.stream.nextToRead);
    } else {
      before?.stream.close();
      _session = _Session(id, KeptStream(Uri.parse(url), headers, whole: whole), 0);
    }
    final session = _session!;
    session.stream.onTrouble = (troubled) => onTrouble?.call(id, troubled);
    session.stream.onUnfit = () => onUnfit?.call(url);
  }

  void close() {
    _session?.stream.close();
    _session = null;
  }

  Future<void> shutDown() async {
    close();
    await _http.close(force: true);
  }

  Future<void> _answer(HttpRequest request) async {
    final response = request.response;
    try {
      final path = request.uri.pathSegments;
      if (path.length != 3 || path[0] != _key) {
        response.statusCode = HttpStatus.notFound;
      } else {
        // The player can be quicker than the message that opens the channel.
        final id = int.tryParse(path[1]);
        // Whatever there is goes out at once: a flush alone keeps back what is
        // less than 8 KB.
        response.bufferOutput = false;
        for (var i = 0; i < 20 && (_session?.id ?? -1) < (id ?? 0); i++) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final session = _session;
        if (session == null || session.id != id) {
          response.statusCode = HttpStatus.gone;
        } else if (path[2].endsWith('.m3u8')) {
          // The player's plugin reads the playlist as well, looking for audio
          // tracks. There are none in it, and it is not the one who plays.
          final agents = request.headers[HttpHeaders.userAgentHeader];
          if (agents?.first.startsWith('Dart/') ?? false) {
            response.write('#EXTM3U\n#EXT-X-TARGETDURATION:10\n');
          } else {
            await _playlist(session, request, agents?.first);
          }
        } else {
          await _segment(session, request, int.tryParse(path[2].split('.')[0]));
        }
      }
    } catch (_) {
      // The player hung up.
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _playlist(
    _Session session,
    HttpRequest request,
    String? userAgent,
  ) async {
    final stream = session.stream..start(userAgent);
    final response = request.response;
    bool news() =>
        stream.closed || stream.lastReady > session.listed || stream.unfit;
    // Nothing new: the answer waits for it, so that the player has the next
    // segment the moment it is there instead of asking again in 5 s.
    final waited = Stopwatch()..start();
    final playing = session.listed >= session.start;
    final silence = playing ? _silence : _patience;
    while (!news() && stream.refusal == null && waited.elapsed < silence) {
      await stream.change(silence - waited.elapsed);
    }
    var begun = false;
    if (playing && !news()) {
      // The same list twice, and the player gives the channel up as stuck. An
      // answer that keeps coming, if only in comments, it will wait for.
      begun = true;
      _describe(response);
      response.write('#EXTM3U\n');
      while (!news() && waited.elapsed < _longWait) {
        response.write('#\n');
        await response.flush();
        stream.touch();
        final next = waited.elapsed + _silence;
        while (!news() && waited.elapsed < next) {
          await stream.change(next - waited.elapsed);
        }
      }
    }
    if (stream.closed) {
      if (!begun) response.statusCode = HttpStatus.gone;
      return;
    }
    final list = stream.segments
        .where((s) => s.number >= session.start && s.number >= 0)
        .toList();
    if (list.isEmpty) {
      // Until something has played, the provider's refusal is the player's
      // business: it knows what to say and what else to offer.
      response.statusCode = stream.refusal ?? HttpStatus.serviceUnavailable;
      return;
    }
    // A player starts three target durations before the end of the first
    // playlist it sees. So that one ends there, and playback starts at its
    // first segment.
    if (session.listed < session.start) {
      final reach = _reach(list, stream.targetSeconds);
      list.removeWhere((s) => s.number > reach);
    }
    session.listed = max(session.listed, list.last.number);
    final text = StringBuffer(begun ? '' : '#EXTM3U\n')
      ..writeln('#EXT-X-VERSION:3')
      ..writeln('#EXT-X-TARGETDURATION:${stream.targetSeconds.ceil()}')
      ..writeln('#EXT-X-MEDIA-SEQUENCE:${list.first.number}')
      ..writeln('#EXT-X-DISCONTINUITY-SEQUENCE:${stream.breaksBefore(list.first)}');
    for (final s in list) {
      if (s.fresh) text.writeln('#EXT-X-DISCONTINUITY');
      text
        ..writeln('#EXTINF:${s.seconds.toStringAsFixed(3)},')
        ..writeln('${s.number}.ts');
    }
    if (!begun) _describe(response);
    response.write(text);
  }

  static void _describe(HttpResponse response) => response.headers
    ..contentType = ContentType('application', 'vnd.apple.mpegurl')
    ..set(HttpHeaders.cacheControlHeader, 'no-store');

  // Number of the last segment within 2.5 target durations from the start.
  static int _reach(List<KeptSegment> list, double target) {
    var seconds = 0.0;
    for (final s in list) {
      seconds += s.seconds;
      if (seconds >= target * 2.5) return s.number;
    }
    return list.last.number;
  }

  Future<void> _segment(_Session session, HttpRequest request, int? n) async {
    final stream = session.stream..touch();
    final response = request.response;
    final segment = stream.segments
        .where((s) => s.number == n && s.number >= 0 && !s.dropped)
        .firstOrNull;
    if (segment == null) {
      response.statusCode = HttpStatus.notFound;
      return;
    }
    final range = RegExp(r'^bytes=(\d+)-$').firstMatch(
      request.headers.value(HttpHeaders.rangeHeader) ?? '',
    );
    var from = int.parse(range?.group(1) ?? '0');
    if (segment.done && from > 0 && from >= segment.have) {
      // Said this way, the player takes what it has for the whole.
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes */${segment.have}',
      );
      return;
    }
    response.headers.contentType = ContentType('video', 'mp2t');
    if (range != null) {
      response.statusCode = HttpStatus.partialContent;
      final size = segment.size ?? (segment.done ? segment.have : null);
      if (size != null) {
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $from-${size - 1}/$size',
        );
      }
    }
    // Said as soon as it is known: the player reckons with it.
    final whole = segment.done ? segment.have : segment.size;
    if (whole != null) response.contentLength = whole - from;
    var part = 0;
    while (true) {
      while (part < segment.parts.length) {
        final bytes = segment.parts[part++];
        if (from >= bytes.length) {
          from -= bytes.length;
          continue;
        }
        response.add(from == 0 ? bytes : bytes.sublist(from));
        from = 0;
      }
      await response.flush();
      stream.touch();
      if (part < segment.parts.length) continue;
      if (segment.done || stream.closed) break;
      await stream.change(const Duration(seconds: 2));
    }
    if (segment.done) stream.wasRead(segment.number);
  }

  // All shorter than the 8 s after which ExoPlayer takes a server for dead.
  static const _patience = Duration(seconds: 6);
  static const _silence = Duration(seconds: 3);
  static const _longWait = Duration(minutes: 2);
}

class _Session {
  _Session(this.id, this.stream, this.start) : listed = start - 1;
  final int id;
  String get url => stream.source.toString();
  final KeptStream stream;

  /// The first segment for this run of the player, and the last one it has
  /// been told of.
  final int start;
  int listed;
}

class KeptSegment {
  KeptSegment(this.seq, this.uri, this.seconds, this.fresh);
  final int seq; // the provider's number
  Uri uri;
  final double seconds;

  /// The picture before it doesn't lead up to it (a gap, another programme).
  bool fresh;

  /// Our number, given once the player may have it: ours have no holes.
  int number = -1;
  final parts = <List<int>>[];
  int have = 0;
  int? size;
  bool done = false;

  /// Played: only its line in the playlist is left.
  bool dropped = false;
}

/// The provider's side: follows the playlist, fetches the segments, holds them.
class KeptStream {
  KeptStream(
    this.source,
    this.headers, {
    this.whole = false,
    this.maxBytes = 32 << 20,
  });
  final Uri source;

  /// Begin at the first segment on offer, however far back.
  final bool whole;
  final Map<String, String> headers;

  /// Beyond this much unread video the download waits.
  final int maxBytes;
  void Function(bool troubled)? onTrouble;
  void Function()? onUnfit;

  final segments = <KeptSegment>[];
  bool closed = false;
  bool unfit = false;

  /// The status the provider refuses the channel with, before anything of it
  /// has arrived.
  int? refusal;
  double targetSeconds = 10;

  final _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 4)
    ..idleTimeout = const Duration(seconds: 30);
  final _time = Stopwatch()..start();
  String? _userAgent;
  bool _started = false;
  Duration _touched = Duration.zero;
  int _nextNumber = 0;
  int? _lastSeq;
  int _windowFirst = 0;
  int _breaksDropped = 0;
  int _lastRead = -1;
  // Until when the player has something to play, by our reckoning.
  Duration _suppliedTill = Duration.zero;
  bool _playlistDown = false;
  bool _segmentDown = false;
  bool _told = false;
  bool _ranges = true;
  double _bestRate = 0; // bytes per second, of whole segments
  Completer<void> _change = Completer();

  static const _stall = Duration(seconds: 4);
  static const _firstByte = Duration(seconds: 6);
  static const _idle = Duration(seconds: 45);
  static const _startBack = 60.0;
  static const _keepLines = 180.0;

  int get lastReady => _nextNumber - 1;
  int get nextToRead => _lastRead + 1;

  Future<void> change(Duration atMost) => _change.future.timeout(
    atMost.isNegative ? Duration.zero : atMost,
    onTimeout: () {},
  );

  void _notify() {
    final before = _change;
    _change = Completer();
    before.complete();
  }

  void touch() => _touched = _time.elapsed;

  void start(String? userAgent) {
    touch();
    if (_started || closed) return;
    _started = true;
    _userAgent = userAgent;
    unawaited(_follow());
    unawaited(_load());
  }

  void close() {
    if (closed) return;
    closed = true;
    _client.close(force: true);
    segments.clear();
    _notify();
  }

  int breaksBefore(KeptSegment first) =>
      _breaksDropped +
      segments.takeWhile((s) => s != first).where((s) => s.fresh).length;

  void wasRead(int number) {
    if (number <= _lastRead) return;
    _lastRead = number;
    final now = _time.elapsed;
    if (_suppliedTill < now) _suppliedTill = now;
    // The lines stay for a while: the picture is far behind what is read, and
    // its place is counted from the first line.
    var behind = 0.0;
    var stale = 0;
    for (final s in segments.reversed) {
      if (s.number < 0 || s.number > number) continue;
      if (s.number == number) {
        _suppliedTill += Duration(milliseconds: (s.seconds * 1000).round());
      } else {
        // The one just read stays whole, for a player that asks once more.
        s.dropped = true;
        s.parts.clear();
      }
      behind += s.seconds;
      if (behind > _keepLines) stale++;
    }
    for (var i = 0; i < stale; i++) {
      if (segments.removeAt(0).fresh) _breaksDropped++;
    }
    _notify();
  }

  /// The player starts anew, with nothing in hand.
  void ranDry() => _suppliedTill = Duration.zero;

  // It is about to run out: it gets the next segment while that comes in.
  bool get _urgent =>
      _suppliedTill - _time.elapsed < const Duration(seconds: 6);

  // Trouble is what lasts: a single failed request is made good unnoticed.
  void _tell() {
    final now = _playlistDown || _segmentDown;
    if (now == _told) return;
    _told = now;
    onTrouble?.call(now);
  }

  Future<HttpClientResponse> _request(Uri uri, {int from = 0}) async {
    final request = await _client.getUrl(uri);
    if (_userAgent != null) {
      request.headers.set(HttpHeaders.userAgentHeader, _userAgent!);
    }
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    headers.forEach(request.headers.set);
    if (from > 0) {
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$from-');
    }
    return request.close().timeout(
      _firstByte,
      onTimeout: () {
        request.abort();
        throw TimeoutException('no answer');
      },
    );
  }

  static Duration _pause(int failures) => Duration(
    milliseconds: const [200, 500, 1000][min(failures - 1, 2)],
  );

  Future<void> _follow() async {
    var failures = 0;
    var uri = source;
    while (!closed) {
      if (_time.elapsed - _touched > _idle) return close(); // nobody watches
      final began = _time.elapsed;
      var pause = Duration.zero;
      try {
        final response = await _request(uri);
        if (response.statusCode != 200) {
          await response.drain<void>().timeout(_stall);
          throw _Refused(response.statusCode);
        }
        var base = uri;
        for (final r in response.redirects) {
          base = base.resolveUri(r.location);
        }
        final text = await response
            .timeout(_stall)
            .transform(const Utf8Decoder(allowMalformed: true))
            .join();
        final list = LivePlaylist.parse(text, base);
        if (list == null) {
          // One picture quality behind a list of qualities is still one stream.
          final only = LivePlaylist.onlyVariant(text, base);
          if (only != null && uri == source) {
            uri = only;
            continue;
          }
          if (_lastSeq == null) {
            unfit = true;
            onUnfit?.call();
            return close();
          }
          throw const FormatException();
        }
        failures = 0;
        refusal = null;
        _playlistDown = false;
        final news = _take(list);
        pause =
            Duration(
              milliseconds: (targetSeconds * (news ? 1000 : 500)).round(),
            ) -
            (_time.elapsed - began);
        if (pause < const Duration(milliseconds: 500)) {
          pause = const Duration(milliseconds: 500);
        }
      } catch (e) {
        if (closed) return;
        failures++;
        if (failures > 1) _playlistDown = true;
        if (failures > 2) uri = source; // the way to it may have changed
        if (e is _Refused && _lastSeq == null && failures > 1) {
          refusal = e.status;
        }
        pause = _pause(failures);
      }
      _tell();
      _notify();
      await Future<void>.delayed(pause);
    }
  }

  // Takes the playlist's new segments over. Returns whether there were any.
  bool _take(LivePlaylist list) {
    targetSeconds = max(list.targetSeconds, 1);
    _windowFirst = list.firstSeq;
    final items = list.items;
    if (items.isEmpty) return false;
    final lastSeq = list.firstSeq + items.length - 1;
    var known = _lastSeq;
    var fresh = false;
    if (known != null && lastSeq < known - items.length) {
      known = null; // the provider has started counting anew
      fresh = true;
    } else if (known != null && list.firstSeq > known + 1) {
      fresh = true; // away for longer than the window is long
    }
    var from = 0;
    if (known == null) {
      var seconds = 0.0;
      from = items.length;
      final back = whole ? double.infinity : _startBack;
      while (from > 0 && seconds + items[from - 1].seconds <= back) {
        seconds += items[--from].seconds;
      }
      from = min(from, items.length - 1);
    }
    var news = false;
    for (var i = from; i < items.length; i++) {
      final item = items[i];
      final seq = list.firstSeq + i;
      if (known != null && seq <= known) {
        // Its address may carry a key that has changed meanwhile.
        for (final s in segments) {
          if (s.seq == seq && !s.done) s.uri = item.uri;
        }
        continue;
      }
      segments.add(
        KeptSegment(seq, item.uri, item.seconds, fresh || item.fresh),
      );
      fresh = false;
      news = true;
    }
    _lastSeq = lastSeq < (known ?? 0) ? known : lastSeq;
    return news;
  }

  Future<void> _load() async {
    while (!closed) {
      final next = segments.where((s) => !s.done).firstOrNull;
      final held = segments
          .where((s) => s.number > _lastRead || s.number < 0)
          .fold(0, (sum, s) => sum + s.have);
      if (next == null || held > maxBytes) {
        await change(const Duration(seconds: 5));
        continue;
      }
      await _fetch(next);
    }
  }

  void _publish(KeptSegment s) {
    if (s.number < 0) s.number = _nextNumber++;
    _notify();
  }

  Future<void> _fetch(KeptSegment s) async {
    var failures = 0; // in a row, without a single byte
    var restarts = 0;
    while (!closed && !s.done) {
      final had = s.have;
      final watch = Stopwatch()..start();
      try {
        final response = await _request(s.uri, from: had);
        final status = response.statusCode;
        if (status != 200 && status != 206) {
          await response.drain<void>().timeout(_stall);
          throw _Refused(status);
        }
        // Asked for the rest and given the whole: the known part is skipped.
        var skip = status == 200 ? had : 0;
        if (skip > 0) _ranges = false;
        if (response.contentLength > 0) {
          s.size = response.contentLength + (status == 206 ? had : 0);
        }
        var got = 0;
        await for (var bytes in response.timeout(_stall)) {
          got += bytes.length;
          if (skip >= bytes.length) {
            skip -= bytes.length;
            continue;
          }
          if (skip > 0) bytes = bytes.sublist(skip);
          skip = 0;
          s.parts.add(bytes);
          s.have += bytes.length;
          if (_segmentDown) {
            _segmentDown = false;
            _tell();
          }
          if (_urgent || s.number >= 0) _publish(s);
          if (restarts < 2 && _crawls(s, got, watch.elapsed)) {
            restarts++;
            throw const _Crawling();
          }
        }
        if (s.size != null && s.have < s.size!) throw const _Cut();
        s.done = true;
        final seconds = watch.elapsedMicroseconds / 1e6;
        if (had == 0 && seconds > 0) {
          _bestRate = max(_bestRate * 0.95, s.have / seconds);
        }
        _publish(s);
      } catch (e) {
        if (closed) return;
        if (s.have > had) failures = 0;
        if (e is _Crawling) continue;
        failures++;
        if (failures > 2) {
          _segmentDown = true;
          _tell();
        }
        // Gone for good, or refused again and again while the channel goes on.
        final later = segments.last != s;
        final passed = s.seq < _windowFirst - 2;
        final hopeless =
            !_playlistDown &&
            switch (e) {
              // Long off the playlist, as after a pause: there may be many.
              _Refused(status: 404 || 410) when s.seq < _windowFirst => true,
              _Refused(status: 404 || 410) => failures >= 3 && later,
              _Refused() => failures >= 5 && later,
              _ => failures >= 5 && passed,
            };
        if (hopeless) {
          _segmentDown = false;
          _tell();
          return _giveUp(s);
        }
        await Future<void>.delayed(
          e is _Refused ? const Duration(seconds: 1) : _pause(failures),
        );
      }
    }
  }

  // A connection can end up on a bad route and stay alive at a trickle, while a
  // new one runs at full speed.
  bool _crawls(KeptSegment s, int got, Duration time) {
    final size = s.size;
    if (!_ranges || size == null || time < const Duration(seconds: 3)) {
      return false;
    }
    final rate = got / (time.inMicroseconds / 1e6);
    return rate < size / s.seconds * 0.7 && rate < _bestRate * 0.3;
  }

  void _giveUp(KeptSegment s) {
    final i = segments.indexOf(s);
    if (i < 0) return;
    if (i + 1 < segments.length) segments[i + 1].fresh = true;
    if (s.have > 0) {
      s.done = true; // half of it is better than nothing
      _publish(s);
    } else {
      segments.removeAt(i);
      _notify();
    }
  }
}

class _Refused implements Exception {
  const _Refused(this.status);
  final int status;
}

class _Cut implements Exception {
  const _Cut();
}

class _Crawling implements Exception {
  const _Crawling();
}

/// A live playlist of plain MPEG-TS segments.
class LivePlaylist {
  LivePlaylist._(this.firstSeq, this.targetSeconds, this.items);
  final int firstSeq;
  final double targetSeconds;
  final List<({Uri uri, double seconds, bool fresh})> items;

  /// Null for anything else: a film, encrypted or fragmented segments, a list
  /// of qualities, no playlist at all.
  static LivePlaylist? parse(String text, Uri base) {
    if (!text.trimLeft().startsWith('#EXTM3U')) return null;
    var firstSeq = 0;
    var target = 0.0;
    double? seconds;
    var fresh = false;
    var live = false;
    final items = <({Uri uri, double seconds, bool fresh})>[];
    for (final raw in const LineSplitter().convert(text)) {
      final line = raw.trim();
      String value() => line.substring(line.indexOf(':') + 1);
      if (line.startsWith('#EXT-X-ENDLIST') ||
          line.startsWith('#EXT-X-STREAM-INF') ||
          line.startsWith('#EXT-X-MAP') ||
          line.startsWith('#EXT-X-BYTERANGE') ||
          (line.startsWith('#EXT-X-KEY') && !line.contains('METHOD=NONE'))) {
        return null;
      } else if (line.startsWith('#EXT-X-MEDIA-SEQUENCE:')) {
        firstSeq = int.tryParse(value()) ?? 0;
      } else if (line.startsWith('#EXT-X-TARGETDURATION:')) {
        live = true;
        target = double.tryParse(value()) ?? 0;
      } else if (line.startsWith('#EXTINF:')) {
        seconds = double.tryParse(value().split(',').first) ?? 10;
      } else if (line == '#EXT-X-DISCONTINUITY') {
        fresh = true;
      } else if (line.isNotEmpty && !line.startsWith('#')) {
        if (seconds == null) return null;
        final uri = Uri.tryParse(line);
        if (uri == null) return null;
        items.add((
          uri: base.resolveUri(uri),
          seconds: seconds,
          fresh: fresh,
        ));
        target = max(target, seconds);
        seconds = null;
        fresh = false;
      }
    }
    return live ? LivePlaylist._(firstSeq, target, items) : null;
  }

  static Uri? onlyVariant(String text, Uri base) {
    if (!text.contains('#EXT-X-STREAM-INF') || text.contains('#EXT-X-MEDIA:')) {
      return null;
    }
    final uris = const LineSplitter()
        .convert(text)
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !l.startsWith('#'))
        .toList();
    if (uris.length != 1) return null;
    final uri = Uri.tryParse(uris.single);
    return uri == null ? null : base.resolveUri(uri);
  }
}
