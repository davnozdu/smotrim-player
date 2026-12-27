import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/db_factory.dart';
import 'package:open_tv/backend/intro.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/media_recent.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:sqlite_async/sqlite_async.dart';

// The viewer's history in a real database: what an update keeps, how it is
// read, and that it doesn't grow for ever.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('smotrim-test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    // As the version before left it.
    final old = SqliteDatabase(path: '${dir.path}/db.sqlite');
    await DbFactory.migrations(5).migrate(old);
    await old.execute(
      'INSERT INTO movie_positions (channel_id, position) '
      'VALUES (-11, 2407), (-12, -1)',
    );
    await old.close();
  });
  tearDownAll(() async {
    await (await DbFactory.db).close();
    await dir.delete(recursive: true);
  });

  PortalItem season(int id) => PortalItem.fromJson({
    'type': 'multistream',
    'title': 'Season $id',
    'fid': id,
    'request': {'cmd': 'flick', 'fid': id},
  })!;

  final now = DateTime(2026, 12, 27);
  Future<T> on<T>(DateTime day, Future<T> Function() f) =>
      withClock(Clock.fixed(day), f);

  test('an update keeps the places known before', () async {
    final p = await Sql.getPlaces([-11, -12, -13]);
    expect(p[-11]!.seconds, 2407);
    expect(p[-11]!.part, isNull); // the length was not kept then
    expect(p[-12]!.seen, isTrue);
    expect(p[-13], isNull);
    // Dated today, not 1970: they are not thrown away at once.
    await Sql.forgetOldPlaces();
    expect(await Sql.getPlaces([-11, -12]), hasLength(2));
  });

  test('a place, its length and its day', () async {
    await on(now, () => Sql.setPosition(-21, 300, length: 1200));
    var p = (await Sql.getPlaces([-21]))[-21]!;
    expect((p.seconds, p.length, p.part), (300, 1200, 0.25));
    expect(p.at, now.millisecondsSinceEpoch ~/ 1000);
    // Saved before the film was loaded: the length is known from before.
    final later = now.add(const Duration(days: 3));
    await on(later, () => Sql.setPosition(-21, 360));
    p = (await Sql.getPlaces([-21]))[-21]!;
    expect(p.at, later.millisecondsSinceEpoch ~/ 1000);
    expect((p.seconds, p.length), (360, 1200));
    expect(await Sql.getPosition(-21), 360);
  });

  test('a year later it is forgotten', () async {
    await on(DateTime(2025, 12, 20), () => Sql.setPosition(-31, 300));
    await on(DateTime(2026, 1, 10), () => Sql.setPosition(-32, 300));
    await on(now, Sql.forgetOldPlaces);
    expect((await Sql.getPlaces([-31, -32])).keys, [-32]);
  });

  test('a thousand episodes stay small and quick', () async {
    final db = await DbFactory.db;
    Future<int> size() async =>
        (await db.get('PRAGMA page_count')).columnAt(0) *
            (await db.get('PRAGMA page_size')).columnAt(0)
        as int;
    final before = await size();
    await db.writeTransaction((tx) async {
      for (var i = 0; i < 1000; i++) {
        await tx.execute(
          'INSERT INTO movie_positions '
          '(channel_id, position, length, watched_at) VALUES (?, 600, 1200, ?)',
          [-200000 - i, now.millisecondsSinceEpoch ~/ 1000],
        );
      }
    });
    expect(await size() - before, lessThan(100 * 1024));
    final w = Stopwatch()..start();
    final p = await Sql.getPlaces([for (var i = 0; i < 100; i++) -200000 - i]);
    expect(p, hasLength(100));
    expect(w.elapsedMilliseconds, lessThan(200));
  });

  test('which episode, in which season', () async {
    await on(now, () async {
      await MediaRecent.opened(season(1), episode: 101, title: 'Episode 1');
      await MediaRecent.opened(season(2), episode: 201, title: 'Episode 1');
      await MediaRecent.opened(season(1), episode: 102, title: 'Episode 2');
      final list = await MediaRecent.load();
      expect([for (final r in list) r.item.id], [1, 2]);
      expect((list[0].episode, list[0].episodeTitle), (102, 'Episode 2'));
    });
  });

  test('the titles belong to the season, and outlive an episode', () async {
    await on(now, () async {
      await MediaRecent.intro(1, const Intro(65, 125, 102, sure: true));
      await MediaRecent.opened(season(1), episode: 103, title: 'Episode 3');
      final list = await MediaRecent.load();
      expect(list.first.intro!.to, 125);
      expect(list.first.intro!.sure, isTrue);
      expect(list.last.intro, isNull);
      await MediaRecent.intro(1, null);
      expect((await MediaRecent.load()).first.intro, isNull);
    });
  });

  test('written at the same moment, nothing is lost', () async {
    await on(now, () async {
      await Future.wait([
        for (var i = 10; i < 20; i++) MediaRecent.opened(season(i)),
        MediaRecent.intro(1, const Intro(5, 95, 102)),
      ]);
      final list = await MediaRecent.load();
      expect(list, hasLength(12));
      expect(list.firstWhere((r) => r.item.id == 1).intro!.from, 5);
    });
  });

  test('the next guest of a hotel sees nothing of it', () async {
    await on(now, () async {
      final before = await MediaRecent.load();
      expect(before, isNotEmpty);
      await Sql.setPosition(-41, 300);
      await Sql.resetGuestData();
      expect(await MediaRecent.load(), isEmpty);
      expect(await Sql.getPlaces([-41]), isEmpty);
      for (final r in before.reversed) {
        await MediaRecent.opened(r.item);
      }
    });
  });

  test('a season not watched for a year leaves the list', () async {
    await on(DateTime(2027, 12, 26), () async {
      await MediaRecent.opened(season(99));
      expect(await MediaRecent.load(), hasLength(13));
    });
    await on(DateTime(2027, 12, 29), () async {
      expect([for (final r in await MediaRecent.load()) r.item.id], [99]);
    });
  });
}
