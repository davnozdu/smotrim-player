import 'dart:async';
import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/asms/better_player_asms_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/stream_keeper.dart';

// What stands between the player and a provider that drops, stalls, loses
// segments or goes away: every byte has to arrive, once and in order.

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

void main() {
  late Provider provider;
  late KeeperServer keeper;
  final trouble = <bool>[];
  final unfit = <String>[];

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

  Viewer open({int id = 1, bool again = false, String? url}) {
    keeper.open(id, url ?? provider.url, const {'X-Mine': '1'}, again: again);
    return Viewer('${keeper.base}/$id/live.m3u8');
  }

  test('starts at the oldest segment, one connection, nothing lost', () async {
    final oldest = provider.last - Provider.window + 1;
    final v = open();
    await v.watch(until: 9);
    expect(v.seen.first, closeTo(oldest, 1));
    expect(v.seen, inARow(v.seen.first, 9));
    expect(v.firstList.length, lessThanOrEqualTo(3)); // played from its start
    expect(provider.mostAtOnce, 1);
    expect(provider.agents, {'ExoPlayer'});
    expect(trouble, isEmpty);
  });

  test('a cut segment goes on where it stopped', () async {
    provider.cutOnce.addAll([for (var i = 95; i < 110; i += 2) i]);
    final v = open();
    final began = Stopwatch()..start();
    await v.watch(until: 8);
    expect(v.seen, inARow(v.seen.first, 8));
    expect(v.breaks, isEmpty);
    expect(began.elapsed.inSeconds, lessThan(4)); // two had yet to be aired
  });

  test('also when the server knows no ranges', () async {
    provider
      ..ranges = false
      ..cutOnce.addAll([for (var i = 95; i < 110; i += 2) i]);
    final v = open();
    await v.watch(until: 8);
    expect(v.seen, inARow(v.seen.first, 8));
  });

  test('a segment that stops coming is asked for again', () async {
    provider.hangOnce.add(provider.last - 2);
    final v = open();
    final began = Stopwatch()..start();
    await v.watch(until: 6);
    expect(v.seen, inARow(v.seen.first, 6));
    expect(began.elapsed.inSeconds, inInclusiveRange(4, 5));
  });

  test('a lost segment is passed over and marked', () async {
    final lost = provider.last + 1;
    provider.gone.add(lost);
    final v = open();
    await v.watch(until: 8);
    expect(v.seen, isNot(contains(lost)));
    expect(v.seen, contains(lost + 1));
    final after = v.got.keys.elementAt(v.seen.indexOf(lost + 1));
    expect(v.breaks, {after});
  });

  test('while the provider is away the player just waits', () async {
    final v = open();
    await v.watch(until: 6);
    provider.down = true;
    // As long as the playlist: whatever was missed can still be fetched.
    final back = Timer(const Duration(milliseconds: 4500), () {
      provider.down = false;
    });
    addTearDown(back.cancel);
    await v.watch(until: 14); // expects a 200 every time
    expect(v.seen, inARow(v.seen.first, 14));
    expect(v.lastText.split('#EXTM3U').length, 2);
    expect(trouble, [true, false]);
  });

  test('for long as well, and it hears that somebody is there', () async {
    final v = open();
    await v.watch(until: 6);
    provider.down = true;
    final back = Timer(const Duration(seconds: 13), () {
      provider.down = false;
    });
    addTearDown(back.cancel);
    await v.watch(until: 10);
    // The player takes 8 s without a byte for a dead connection.
    expect(v.longestSilence.inMilliseconds, lessThan(5000));
    expect(v.breaks.length, 1); // what was aired meanwhile is lost
  });

  test('a refusal is passed on', () async {
    provider.refuseWith = 403;
    expect((await open().list()).status, 403);
  });

  test('what it cannot keep it leaves to the player', () async {
    provider.extra = '#EXT-X-KEY:METHOD=AES-128,URI="key"\n';
    expect((await open().list()).status, 410);
    expect(unfit, [provider.url]);
    final asked = provider.asked.length;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(provider.asked.length, asked);
  });

  test('a list of one quality is followed, of several is not', () async {
    var qualities = 1;
    provider.special = (r) {
      if (!r.uri.path.endsWith('master.m3u8')) return false;
      r.response.write('#EXTM3U\n');
      for (var i = 0; i < qualities; i++) {
        r.response.write('#EXT-X-STREAM-INF:BANDWIDTH=${i + 1}\nindex.m3u8\n');
      }
      return true;
    };
    final master = provider.url.replaceFirst('index', 'master');
    final v = open(url: master);
    await v.watch(until: 4);
    expect(v.seen, inARow(v.seen.first, 4));
    qualities = 2;
    expect((await open(id: 2, url: master).list()).status, 410);
    expect(unfit, [master]);
  });

  test('taken up again it goes on, opened anew it starts anew', () async {
    final v = open();
    await v.watch(until: 4);
    final more = open(id: 2, again: true);
    await more.watch(until: 3);
    expect(more.seen, inARow(v.seen.last + 1, 3));
    expect((await v.list()).status, 410); // the old player has no say any more
    final anew = open(id: 3);
    await anew.watch(until: 1);
    expect(anew.seen.first, lessThan(more.seen.last));
  });

  test('the plugin looking for audio tracks does not count', () async {
    final v = open();
    final data = await BetterPlayerAsmsUtils.getDataFromUrl(v.address);
    expect(data, startsWith('#EXTM3U'));
    final holder = await BetterPlayerAsmsUtils.parse(data!, v.address);
    expect(holder.audios ?? [], isEmpty);
    expect(provider.asked, isEmpty);
  });

  test('strangers get nothing', () async {
    final v = open();
    final stranger = Viewer(
      v.address.replaceFirst(RegExp(r'/[0-9a-f]{32}/'), '/${'0' * 32}/'),
    );
    expect((await stranger.list()).status, 404);
    expect(provider.asked, isEmpty);
  });

  test('a player that asks for the rest gets the rest', () async {
    final v = open();
    await v.watch(until: 2);
    final n = v.got.keys.last;
    expect(await v.segment(n, from: 40000), v.got[n]!.sublist(40000));
    expect(await v.segment(n, from: Provider.size), isEmpty);
  });

  test('played segments are let go of', () async {
    final v = open();
    await v.watch(until: 6);
    expect(await v.segment(v.got.keys.elementAt(1)), isEmpty);
    // Their lines stay, or the place of the picture would be lost.
    expect(v.lastText, contains('\n${v.got.keys.first}.ts'));
  });

  test('from the app: opens, plays, closes', () async {
    final app = StreamKeeper();
    final address = await app.open(provider.url, const {});
    final v = Viewer(address);
    await v.watch(until: 4);
    expect(v.seen, inARow(v.seen.first, 4));
    expect(app.troubled, isFalse);
    app.close('http://127.0.0.1/another');
    await v.watch(until: 5);
    app.close(address);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final asked = provider.asked.length;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(provider.asked.length, asked);

    provider.extra = '#EXT-X-KEY:METHOD=AES-128,URI="key"\n';
    await Viewer(await app.open(provider.url, const {})).list();
    expect(app.isUnfit(provider.url), isTrue);
  });
}
