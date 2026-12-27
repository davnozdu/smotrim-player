import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/portal_sync.dart';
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

      final head = await PortalSync.fetchHead(
        'http://server/playlist.php',
        client: MockClient.streaming(
          (_, _) async => http.StreamedResponse(body(), 200),
        ),
      );
      expect(PortalSync.fromPlaylist(head!), portal);
      expect(sent, lessThan(3));
    });

    test('an error or a foreign page changes nothing', () async {
      for (final resp in [
        http.Response('', 403),
        http.Response('', 500),
        http.Response('<html>check your browser</html>', 200),
      ]) {
        expect(
          await PortalSync.fetchHead(
            'http://server/playlist.php',
            client: MockClient((_) async => resp),
          ),
          isNull,
        );
      }
    });

    test('nothing throws, even without storage', () async {
      await PortalSync.load();
      await PortalSync.refresh();
      await PortalSync.remember('#EXTM3U x-media-portal="$portal"');
    });
  });

  testWidgets('the menu shows the library only to those who have it', (t) async {
    t.view.physicalSize = const Size(1920, 1080);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    await t.pumpWidget(const MaterialApp(home: TvHome()));
    await t.pump();
    expect(find.text('Films'), findsNothing);
    double top(String label) => t.getTopLeft(find.text(label)).dy;
    Matcher level(String label) => closeTo(top(label), 5); // same row
    expect(top('Become a subscriber'), level('Channels'));

    PortalSync.available.value = true;
    await t.pump();
    expect(find.text('Films'), findsOneWidget);
    expect(top('Films'), level('Channels'));
    expect(top('Become a subscriber'), level('Settings'));
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1)); // the marquee's last timer
  });
}
