import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/stream_keeper.dart';

/// A live channel: a segment per second, six in the playlist.
class Provider {
  late final HttpServer _http;
  final _born = DateTime.now();
  static const window = 6;
  static const size = 60000;

  bool down = false;
  int? refuseWith;
  bool ranges = true;
  final gone = <int>{};
  final cutOnce = <int>{};
  final hangOnce = <int>{};
  String extra = '';
  bool Function(HttpRequest r)? special;

  final asked = <String>[];
  final agents = <String?>{};
  int _open = 0;
  int mostAtOnce = 0;

  String get url => 'http://127.0.0.1:${_http.port}/live/index.m3u8';
  int get last => 100 + DateTime.now().difference(_born).inSeconds;

  static List<int> bytesOf(int seq) =>
      List.generate(size, (i) => (seq * 31 + i * 7 + i ~/ 251) & 255);

  static Future<Provider> start() async {
    final p = Provider();
    p._http = await HttpServer.bind('127.0.0.1', 0);
    p._http.listen((r) => p._answer(r).catchError((_) {}));
    addTearDown(() => p._http.close(force: true));
    return p;
  }

  Future<void> _answer(HttpRequest r) async {
    final name = r.uri.pathSegments.last;
    asked.add(name);
    agents.add(r.headers.value('user-agent'));
    if (down) {
      (await r.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    if (refuseWith case final status?) {
      r.response.statusCode = status;
      return r.response.close();
    }
    if (special?.call(r) ?? false) return r.response.close();
    if (name.endsWith('.m3u8')) {
      final to = last, from = to - window + 1;
      r.response.write(
        '#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXT-X-MEDIA-SEQUENCE:$from\n$extra'
        '${[for (var s = from; s <= to; s++) '#EXTINF:1.0,\n$s.ts?token=t\n'].join()}',
      );
      return r.response.close();
    }
    final seq = int.parse(name.split('.').first);
    if (gone.contains(seq)) {
      r.response.statusCode = 404;
      return r.response.close();
    }
    var bytes = bytesOf(seq);
    final range = r.headers.value('range');
    if (range != null && ranges) {
      final from = int.parse(range.substring(6, range.length - 1));
      r.response
        ..statusCode = 206
        ..headers.set('content-range', 'bytes $from-${size - 1}/$size');
      bytes = bytes.sublist(from);
    }
    r.response.contentLength = bytes.length;
    _open++;
    if (_open > mostAtOnce) mostAtOnce = _open;
    try {
      final cut = cutOnce.remove(seq);
      if (cut || hangOnce.remove(seq)) {
        final line = await r.response.detachSocket()
          ..add(bytes.sublist(0, 25000));
        await line.flush();
        await Future<void>.delayed(Duration(milliseconds: cut ? 50 : 20000));
        line.destroy();
        return;
      }
      r.response.add(bytes);
      await r.response.close();
    } finally {
      _open--;
    }
  }
}

/// Reads like ExoPlayer: the playlist, then what is new in it, one by one.
class Viewer {
  Viewer(this.address);
  final String address;
  final _http = HttpClient()..userAgent = 'ExoPlayer';
  final got = <int, List<int>>{};
  final breaks = <int>{};
  List<int> firstList = const [];
  String lastText = '';
  Duration longestSilence = Duration.zero;
  int? _next;

  Future<({int status, String text})> list() async {
    final quiet = Stopwatch()..start();
    void heard() {
      if (quiet.elapsed > longestSilence) longestSilence = quiet.elapsed;
      quiet.reset();
    }

    final r = await (await _http.getUrl(Uri.parse(address))).close();
    heard();
    final text = StringBuffer();
    await for (final bytes in r) {
      heard();
      text.write(String.fromCharCodes(bytes));
    }
    heard();
    return (status: r.statusCode, text: '$text');
  }

  Future<List<int>> segment(int n, {int from = 0}) async {
    final q = await _http.getUrl(Uri.parse(address).resolve('$n.ts'));
    if (from > 0) q.headers.set('range', 'bytes=$from-');
    final r = await q.close();
    return [await for (final b in r) ...b];
  }

  Future<void> watch({required int until}) async {
    while (got.length < until) {
      final (:status, :text) = await list();
      expect(status, 200, reason: 'got ${got.length} segments so far');
      lastText = text;
      expect(text, startsWith('#EXTM3U\n'));
      final first = int.parse(
        RegExp(r'MEDIA-SEQUENCE:(\d+)').firstMatch(text)!.group(1)!,
      );
      final numbers = <int>[];
      var fresh = false;
      for (final line in text.split('\n')) {
        if (line == '#EXT-X-DISCONTINUITY') fresh = true;
        if (line.isEmpty || line.startsWith('#')) continue;
        final n = int.parse(line.split('.').first);
        expect(n, first + numbers.length);
        if (fresh) breaks.add(n);
        fresh = false;
        numbers.add(n);
      }
      if (firstList.isEmpty) firstList = numbers;
      _next ??= numbers.first;
      for (final n in numbers.where((n) => n >= _next!)) {
        got[n] = await segment(n);
        _next = n + 1;
        if (got.length >= until) break;
      }
    }
  }

  /// The provider's numbers of what was seen; fails on a damaged segment.
  List<int> get seen => [for (final b in got.values) identify(b)];

  static int identify(List<int> bytes) {
    for (var seq = 90; seq < 200; seq++) {
      final want = Provider.bytesOf(seq);
      if (want.length != bytes.length) break;
      var same = true;
      for (var i = 0; same && i < want.length; i++) {
        same = want[i] == bytes[i];
      }
      if (same) return seq;
    }
    fail('a damaged segment of ${bytes.length} bytes');
  }
}

Matcher inARow(int from, int count) =>
    equals([for (var i = 0; i < count; i++) from + i]);

/// A provider, and a keeper in front of it. Call it once, first in main().
class KeeperBench {
  KeeperBench() {
    setUp(() async {
      trouble.clear();
      unfit.clear();
      provider = await Provider.start();
      keeper = await KeeperServer.start(
        onTrouble: (_, t) => trouble.add(t),
        onUnfit: unfit.add,
      );
    });
    tearDown(() => keeper.shutDown());
  }
  late Provider provider;
  late KeeperServer keeper;
  final trouble = <bool>[];
  final unfit = <String>[];

  Viewer open({
    int id = 1,
    bool again = false,
    bool whole = false,
    String? url,
  }) {
    keeper.open(
      id,
      url ?? provider.url,
      const {'X-Mine': '1'},
      again: again,
      whole: whole,
    );
    return Viewer('${keeper.base}/$id/live.m3u8');
  }
}
