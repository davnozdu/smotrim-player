@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/db_factory.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/portal_sync.dart';

// Those who logged in with an older version have a playlist and no library key.
// After the update they get it by themselves, on every kind of device.

const login = 'id=12345678&pin=123456';
const tv = 'https://tv.smotrim.cz/playlist.php?$login';
const api = 'https://api.smotrim.cz/sub.php?$login';
const old = 'https://api.smotrim.cz/playlist.php?$login';
const key = 'portal::[key:abc]http://p.example/api/v1/';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final asked = <String>[];

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('smotrim-test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    await DbFactory.db;
  });
  tearDownAll(() async {
    unawaited(DbFactory.db.then((db) => db.close()));
    await dir.delete(recursive: true);
  });
  tearDown(() => PortalSync.client = http.Client.new);

  Future<void> updated(List<String> urls, {Set<String> dead = const {}}) async {
    final db = await DbFactory.db;
    await db.execute('DELETE FROM settings');
    await db.execute('DELETE FROM sources');
    for (final (i, url) in urls.indexed) {
      await db.execute(
        'INSERT INTO sources (name, source_type, url) VALUES (?, 1, ?)',
        ['List $i', url],
      );
    }
    PortalSync.available.value = false;
    asked.clear();
    PortalSync.client = () => MockClient((r) async {
      asked.add('${r.url}');
      if (dead.contains(r.url.host)) throw const SocketException('no line');
      if ('${r.url}'.startsWith(old.split('?').first)) {
        return http.Response('Token required', 401);
      }
      return http.Response(
        '#EXTM3U x-media-portal="$key"\n#EXTINF:-1,One\nhttp://a/1\n',
        200,
      );
    });
  }

  Future<List<Object?>> urls() async => [
    for (final r in await (await DbFactory.db).getAll(
      'SELECT url FROM sources ORDER BY id',
    ))
      r.columnAt(0),
  ];

  for (final (name, url) in [('today', tv), ('backup', api), ('old', old)]) {
    test('the $name address brings the key', () async {
      await updated([url]);
      await PortalSync.refresh();
      expect(await MediaPortal.saved(), isNotNull);
      expect(PortalSync.available.value, isTrue);
    });
  }

  test('an old address is replaced, so that the channels update too', () async {
    await updated(['http://iptv.example/list.m3u8', old]);
    await PortalSync.refresh();
    expect(await urls(), ['http://iptv.example/list.m3u8', tv]);
    // A good one stays, whoever of the two answered.
    await updated([tv], dead: {'tv.smotrim.cz'});
    await PortalSync.refresh();
    expect(await MediaPortal.saved(), isNotNull);
    expect(await urls(), [tv]);
  });

  test('without an answer nothing is touched', () async {
    await updated([old], dead: {'tv.smotrim.cz', 'api.smotrim.cz'});
    await PortalSync.refresh();
    expect(await MediaPortal.saved(), isNull);
    expect(await urls(), [old]);
  });

  testWidgets('it comes seconds after the start, whatever is on the screen', (
    t,
  ) async {
    await t.runAsync(() => updated([tv]));
    await t.pumpWidget(const SizedBox()); // a phone has no tile menu
    PortalSync.start();
    await t.pump(const Duration(seconds: 9));
    for (var i = 0; i < 20 && !PortalSync.available.value; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(PortalSync.available.value, isTrue);
    expect(asked, [tv]);
    PortalSync.stop();
    await t.pump(const Duration(seconds: 1)); // the database's own timers
  });

  testWidgets('and is known at once at the next start', (t) async {
    await t.runAsync(() async {
      await updated([tv]);
      await PortalSync.refresh();
    });
    PortalSync.available.value = false;
    asked.clear();
    PortalSync.start();
    for (var i = 0; i < 20 && !PortalSync.available.value; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(PortalSync.available.value, isTrue);
    expect(asked, isEmpty);
    PortalSync.stop();
    await t.pump(const Duration(seconds: 1)); // the database's own timers
  });
}
