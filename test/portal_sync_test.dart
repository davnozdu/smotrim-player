import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/portal_sync.dart';
import 'package:open_tv/media_library.dart';
import 'package:open_tv/tv_home.dart';

const portal = 'portal::[key:abc-123]http://portal.example/api/v1/';
const channels = '#EXTINF:-1 group-title="News",One\nhttp://h/1/index.m3u8\n';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PortalSync.available.value = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => throw PlatformException(code: 'no storage'),
        );
  });

  group('the key in the playlist', () {
    test('is found next to other attributes', () {
      expect(
        PortalSync.fromPlaylist(
          '\uFEFF#EXTM3U url-tvg="http://e/x.xml" x-media-portal="$portal"\r\n'
          '$channels',
        ),
        portal,
      );
    });

    test('is not there: no library', () {
      for (final head in [
        '',
        '#EXTM3U\n',
        '#EXTM3U x-media-portal=""\n',
        '#EXTM3U x-media-portal="   "\n',
        '#EXTM3U x-media-portal="none"\n',
        '#EXTM3U x-media-portal="portal::[key:]http://p/"\n',
        '#EXTM3U x-media-portal="$portal\n', // quote never closed
        '<html>x-media-portal="$portal"</html>',
      ]) {
        expect(PortalSync.fromPlaylist('$head$channels'), isNull, reason: head);
      }
    });

    test('a channel cannot bring one', () {
      expect(
        PortalSync.fromPlaylist(
          '#EXTM3U\n#EXTINF:-1,x\n#EXTM3U x-media-portal="$portal"\n',
        ),
        isNull,
      );
    });
  });

  group('asking the server', () {
    test('reads no further than the first channel', () async {
      var sent = 0;
      Stream<List<int>> body() async* {
        yield utf8.encode('#EXTM3U x-media-portal="$portal"\n$channels');
        for (var i = 0; i < 1000; i++) {
          sent++;
          yield utf8.encode(channels);
        }
      }

      final answer = await PortalSync.ask(
        'http://server/playlist.php',
        client: MockClient.streaming(
          (_, _) async => http.StreamedResponse(body(), 200),
        ),
      );
      expect(PortalSync.fromPlaylist(answer.head!), portal);
      expect(answer.refused, isFalse);
      expect(sent, lessThan(3));
    });

    Future<({String? head, bool refused})> answered(http.Response r) =>
        PortalSync.ask(
          'http://server/playlist.php',
          client: MockClient((_) async => r),
        );

    test('an error or a foreign page says nothing', () async {
      for (final r in [
        http.Response('', 500),
        http.Response('Too many attempts. Try again later.', 429),
        http.Response('Upstream playlist unavailable', 502),
        http.Response('<html>check your browser</html>', 200),
        // Not our server speaking, but the hosting in front of it.
        http.Response('<html>403 Forbidden</html>', 403),
        http.Response('', 403),
        http.Response('Token required', 401),
      ]) {
        final answer = await answered(r);
        expect((answer.head, answer.refused), (null, false), reason: r.body);
      }
      final broken = await PortalSync.ask(
        'http://server/playlist.php',
        client: MockClient((_) async => throw Exception('no line')),
      );
      expect((broken.head, broken.refused), (null, false));
    });

    test('only our own words are a refusal', () async {
      expect(
        (await answered(http.Response('Access denied', 403))).refused,
        isTrue,
      );
      expect(
        (await answered(http.Response('Invalid id or pin', 400))).refused,
        isTrue,
      );
    });

    test('every address we ever gave out leads to our servers today', () {
      const tv = 'https://tv.smotrim.cz/playlist.php?id=12345678&pin=123456';
      const api = 'https://api.smotrim.cz/sub.php?id=12345678&pin=123456';
      for (final (stored, asked) in [
        (tv, [tv, api]),
        (api, [api, tv]),
        // Versions before 1.7.45: closed to players since.
        (
          'https://api.smotrim.cz/playlist.php?id=12345678&pin=123456',
          [tv, api],
        ),
        ('http://tv.smotrim.cz/playlist.php?pin=123456&id=12345678', [tv, api]),
        // Ours, but nobody's in particular.
        ('https://tv.smotrim.cz/playlist.php', <String>[]),
        ('https://tv.smotrim.cz/playlist.php?id=12345678', <String>[]),
      ]) {
        expect(PortalSync.addresses(stored), asked, reason: stored);
      }
    });

    test('nothing throws, even without storage', () async {
      await PortalSync.load();
      await PortalSync.refresh();
      await PortalSync.remember('#EXTM3U x-media-portal="$portal"');
    });
  });

  testWidgets('the menu: two rows of four', (t) async {
    t.view.physicalSize = const Size(1920, 1080);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: TvHome()));
    await t.pump();
    Offset at(String label) => t.getCenter(find.text(label));
    const rows = [
      ['Channels', 'Guide', 'Favorites', 'Films'],
      ['Become a subscriber', 'Renew subscription', 'History', 'Settings'],
    ];
    for (final row in rows) {
      for (var i = 0; i < 4; i++) {
        expect(at(row[i]).dy, closeTo(at(row.first).dy, 5), reason: row[i]);
        if (i > 0) expect(at(row[i]).dx, greaterThan(at(row[i - 1]).dx));
      }
    }
    expect(at('Settings').dy, greaterThan(at('Films').dy + 50));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 9)); // the marquee, the key's timer
  });

  testWidgets('the library without a key says so', (t) async {
    await t.pumpWidget(const MaterialApp(home: MediaLibrary()));
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Contact your dealer for activation'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  });
}
