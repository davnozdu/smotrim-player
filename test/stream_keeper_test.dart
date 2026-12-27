// ignore: implementation_imports
import 'package:better_player_plus/src/asms/better_player_asms_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/stream_keeper.dart';

import 'support/live_provider.dart';

// What stands between the player and a provider that drops, stalls, loses
// segments or goes away: every byte has to arrive, once and in order.

void main() {
  final bench = KeeperBench();

  test('starts at the oldest segment, one connection, nothing lost', () async {
    final oldest = bench.provider.last - Provider.window + 1;
    final v = bench.open();
    await v.watch(until: 9);
    expect(v.seen.first, closeTo(oldest, 1));
    expect(v.seen, inARow(v.seen.first, 9));
    expect(v.firstList.length, lessThanOrEqualTo(3)); // played from its start
    expect(bench.provider.mostAtOnce, 1);
    expect(bench.provider.agents, {'ExoPlayer'});
    expect(bench.trouble, isEmpty);
  });

  test('a recording is taken from the very start of its window', () async {
    // Ten segments of ten seconds; live starts a minute back in such a list.
    bench.provider.special = (r) {
      if (!r.uri.path.endsWith('.m3u8')) return false;
      r.response.write(
        '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXT-X-MEDIA-SEQUENCE:100\n'
        '${[for (var s = 100; s < 110; s++) '#EXTINF:10.0,\n$s.ts\n'].join()}',
      );
      return true;
    };
    final live = bench.open();
    await live.watch(until: 2);
    expect(live.seen, [104, 105]);
    final recording = bench.open(id: 2, whole: true);
    await recording.watch(until: 3);
    expect(recording.seen, [100, 101, 102]);
    expect(recording.firstList.length, lessThanOrEqualTo(3)); // played from there
  });

  test('a cut segment goes on where it stopped', () async {
    bench.provider.cutOnce.addAll([for (var i = 95; i < 110; i += 2) i]);
    final v = bench.open();
    final began = Stopwatch()..start();
    await v.watch(until: 8);
    expect(v.seen, inARow(v.seen.first, 8));
    expect(v.breaks, isEmpty);
    expect(began.elapsed.inSeconds, lessThan(4)); // two had yet to be aired
  });

  test('also when the server knows no ranges', () async {
    bench.provider
      ..ranges = false
      ..cutOnce.addAll([for (var i = 95; i < 110; i += 2) i]);
    final v = bench.open();
    await v.watch(until: 8);
    expect(v.seen, inARow(v.seen.first, 8));
  });

  test('a lost segment is passed over and marked', () async {
    final lost = bench.provider.last + 1;
    bench.provider.gone.add(lost);
    final v = bench.open();
    await v.watch(until: 8);
    expect(v.seen, isNot(contains(lost)));
    expect(v.seen, contains(lost + 1));
    final after = v.got.keys.elementAt(v.seen.indexOf(lost + 1));
    expect(v.breaks, {after});
  });

  test('a refusal is passed on', () async {
    bench.provider.refuseWith = 403;
    expect((await bench.open().list()).status, 403);
  });

  test('what it cannot keep it leaves to the player', () async {
    bench.provider.extra = '#EXT-X-KEY:METHOD=AES-128,URI="key"\n';
    expect((await bench.open().list()).status, 410);
    expect(bench.unfit, [bench.provider.url]);
    final asked = bench.provider.asked.length;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(bench.provider.asked.length, asked);
  });

  test('a list of one quality is followed, of several is not', () async {
    var qualities = 1;
    bench.provider.special = (r) {
      if (!r.uri.path.endsWith('master.m3u8')) return false;
      r.response.write('#EXTM3U\n');
      for (var i = 0; i < qualities; i++) {
        r.response.write('#EXT-X-STREAM-INF:BANDWIDTH=${i + 1}\nindex.m3u8\n');
      }
      return true;
    };
    final master = bench.provider.url.replaceFirst('index', 'master');
    final v = bench.open(url: master);
    await v.watch(until: 4);
    expect(v.seen, inARow(v.seen.first, 4));
    qualities = 2;
    expect((await bench.open(id: 2, url: master).list()).status, 410);
    expect(bench.unfit, [master]);
  });

  test('taken up again it goes on, opened anew it starts anew', () async {
    final v = bench.open();
    await v.watch(until: 4);
    final more = bench.open(id: 2, again: true);
    await more.watch(until: 3);
    expect(more.seen, inARow(v.seen.last + 1, 3));
    expect((await v.list()).status, 410); // the old player has no say any more
    final anew = bench.open(id: 3);
    await anew.watch(until: 1);
    expect(anew.seen.first, lessThan(more.seen.last));
  });

  test('the plugin looking for audio tracks does not count', () async {
    final v = bench.open();
    final data = await BetterPlayerAsmsUtils.getDataFromUrl(v.address);
    expect(data, startsWith('#EXTM3U'));
    final holder = await BetterPlayerAsmsUtils.parse(data!, v.address);
    expect(holder.audios ?? [], isEmpty);
    expect(bench.provider.asked, isEmpty);
  });

  test('strangers get nothing', () async {
    final v = bench.open();
    final stranger = Viewer(
      v.address.replaceFirst(RegExp(r'/[0-9a-f]{32}/'), '/${'0' * 32}/'),
    );
    expect((await stranger.list()).status, 404);
    expect(bench.provider.asked, isEmpty);
  });

  test('a player that asks for the rest gets the rest', () async {
    final v = bench.open();
    await v.watch(until: 2);
    final n = v.got.keys.last;
    expect(await v.segment(n, from: 40000), v.got[n]!.sublist(40000));
    expect(await v.segment(n, from: Provider.size), isEmpty);
  });

  test('played segments are let go of', () async {
    final v = bench.open();
    await v.watch(until: 6);
    expect(await v.segment(v.got.keys.elementAt(1)), isEmpty);
    // Their lines stay, or the place of the picture would be lost.
    expect(v.lastText, contains('\n${v.got.keys.first}.ts'));
  });

  test('from the app: opens, plays, closes', () async {
    final app = StreamKeeper();
    final address = await app.open(bench.provider.url, const {});
    final v = Viewer(address);
    await v.watch(until: 4);
    expect(v.seen, inARow(v.seen.first, 4));
    expect(app.troubled, isFalse);
    app.close('http://127.0.0.1/another');
    await v.watch(until: 5);
    app.close(address);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final asked = bench.provider.asked.length;
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(bench.provider.asked.length, asked);

    bench.provider.extra = '#EXT-X-KEY:METHOD=AES-128,URI="key"\n';
    await Viewer(await app.open(bench.provider.url, const {})).list();
    expect(app.isUnfit(bench.provider.url), isTrue);
  });
}
