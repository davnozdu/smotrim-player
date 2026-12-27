import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/epg.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/tv_guide.dart';

// Where the cursor stands in the guide: on what is on now, and it stays at its
// moment while moving between channels.

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final now = DateTime.now().toUtc();
  String stamp(int minutes) =>
      '${now.add(Duration(minutes: minutes)).toIso8601String().replaceAll(RegExp(r'[-:T]'), '').substring(0, 14)} +0000';

  // Ten channels; the shows of each are shifted against its neighbour's.
  final feed = StringBuffer('<tv>\n');
  for (var c = 0; c < 10; c++) {
    feed.write(
      '<channel id="$c">\n<display-name>Канал $c</display-name>\n</channel>\n',
    );
  }
  for (var c = 0; c < 10; c++) {
    final shift = c * 7;
    for (var m = -480 - shift; m < 600; m += 60) {
      final on = m <= 0 && m + 60 > 0;
      feed.write(
        '<programme start="${stamp(m)}" stop="${stamp(m + 60)}" channel="$c">\n'
        '<title>${on ? 'СЕЙЧАС' : 'п$m'} $c</title>\n</programme>\n',
      );
    }
  }
  feed.write('</tv>\n');

  late Directory dir;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('guide_test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    forgetEpgForTest();
    setEpgScopeForTest({for (var c = 0; c < 10; c++) 'Канал $c': 7});
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> openGuide(WidgetTester t) async {
    await t.runAsync(() async {
      HttpOverrides.global = null;
      final server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((r) {
        r.response.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
        r.response.write(feed);
        r.response.close();
      });
      final settings = Settings(
        epgUrl: 'http://127.0.0.1:${server.port}/epg.xml',
        extendedArchive: false,
      );
      await t.pumpWidget(
        MaterialApp(
          home: TvGuide(
            loadChannels: () async => (
              settings,
              [
                for (var c = 0; c < 10; c++)
                  Channel(
                    id: c,
                    name: 'Канал $c',
                    url: 'http://host/$c/index.m3u8',
                    mediaType: MediaType.livestream,
                    sourceId: 1,
                    favorite: false,
                    catchupDays: 7,
                  ),
              ],
            ),
          ),
        ),
      );
      // The channels first, the programmes once they are downloaded.
      for (var i = 0; i < 100 && find.textContaining('СЕЙЧАС').evaluate().isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        await t.pump();
      }
      await server.close(force: true);
    });
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
  }

  String? focused(WidgetTester t) =>
      (t.state(find.byType(TvGuide)) as dynamic).focusedTitle as String?;

  testWidgets('opens on what is on now', (t) async {
    await openGuide(t);
    expect(focused(t), 'СЕЙЧАС 0');
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('down and up stay at "now"', (t) async {
    await openGuide(t);
    for (var c = 1; c < 10; c++) {
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await t.pump(const Duration(milliseconds: 300));
      expect(focused(t), 'СЕЙЧАС $c');
    }
    for (var c = 8; c >= 0; c--) {
      await t.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await t.pump(const Duration(milliseconds: 300));
      expect(focused(t), 'СЕЙЧАС $c');
    }
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('two shows back and through all channels and back', (t) async {
    await openGuide(t);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await t.pump(const Duration(milliseconds: 300));
    final there = focused(t);
    expect(there, isNot(contains('СЕЙЧАС')));
    for (final key in [LogicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowUp]) {
      for (var i = 0; i < 9; i++) {
        await t.sendKeyEvent(key);
        await t.pump(const Duration(milliseconds: 300));
      }
    }
    expect(focused(t), there);
    await t.pumpWidget(const SizedBox());
  });
}
