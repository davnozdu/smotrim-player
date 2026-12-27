@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart'
    show VideoPlayerPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/db_factory.dart';
import 'package:open_tv/backend/film_master.dart';
import 'package:open_tv/backend/film_place.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/media_recent.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/media_library.dart';
import 'package:open_tv/player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'support/fake_exo.dart';

// A series as the viewer sees it: which episodes were watched and how far, and
// one press to go on. With a real database underneath.

final exo = FakeExo();

Map<String, Object> episode(int n) => {
  'type': 'stream',
  'title': 'Episode $n',
  'fid': 500 + n,
  'url': 'http://host/$n/master.m3u8',
  'request': {'cmd': 'flick', 'fid': 500 + n},
};
const season = {
  'type': 'multistream',
  'title': 'Season 1',
  'fid': 500,
  'request': {'cmd': 'flick', 'fid': 500},
};

MediaPortal portal() => MediaPortal.parse(
  'portal::[key:k]http://portal.example/',
  client: MockClient((r) async {
    final q = jsonDecode(r.body) as Map;
    final Object answer = switch (q['cmd']) {
      null => {
        'items': [
          {
            'type': 'category',
            'title': 'films',
            'request': {'cmd': 'flicks', 'fid': 1},
          },
        ],
      },
      'flicks' => {
        'items': [
          for (var n = 90; n < 93; n++) {...episode(n), 'title': 'Film $n'},
        ],
      },
      _ => {
        'items': [for (var n = 1; n <= 30; n++) episode(n)],
      },
    };
    return http.Response.bytes(utf8.encode(jsonEncode(answer)), 200);
  }),
)!;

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
    await DbFactory.db;
    HttpOverrides.global = FakeWeb();
    IOOverrides.global = FakeLine(exo);
    VideoPlayerPlatform.instance = exo;
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    MasterHost.instance = FakeMasterHost();
  });
  tearDownAll(() async {
    // Not awaited: what the finished tests' clocks still hold never ends.
    unawaited(DbFactory.db.then((db) => db.close()));
    await dir.delete(recursive: true);
  });
  setUp(() async {
    final db = await DbFactory.db;
    await db.execute('DELETE FROM movie_positions');
    await db.execute('DELETE FROM settings');
    exo.reset();
    exo.length = const Duration(minutes: 20);
  });

  // The database answers in real time, the rest runs on the test's clock.
  Future<void> wait(WidgetTester t, num seconds) async {
    for (var i = 0; i < seconds * 4; i++) {
      await t.runAsync(() => Future.delayed(const Duration(milliseconds: 4)));
      await t.pump(const Duration(milliseconds: 250));
    }
  }

  Future<void> open(WidgetTester t, Widget page) async {
    t.view.physicalSize = const Size(1920, 1080);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    exo.start();
    await t.pumpWidget(MaterialApp(home: page));
    await wait(t, 3);
  }

  Future<void> press(WidgetTester t, List<LogicalKeyboardKey> keys) async {
    for (final k in keys) {
      await t.sendKeyEvent(k);
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await wait(t, 12);
    exo.stop();
  }

  Future<FilmPlace?> placeOf(WidgetTester t, int n) async => (await t.runAsync(
    () => Sql.getPlaces([-500 - n]),
  ))![-500 - n];

  const ok = LogicalKeyboardKey.select;
  final page = MediaDetails(
    portal: portal(),
    item: PortalItem.fromJson(season)!,
  );
  String focused() {
    final texts = <String>[];
    void visit(Element e) {
      if (e.widget case Text(:final data?)) texts.add(data);
      e.visitChildren(visit);
    }

    FocusManager.instance.primaryFocus!.context!.visitChildElements(visit);
    return texts.join('|');
  }

  testWidgets('a season not begun starts with its first episode', (t) async {
    await open(t, page);
    expect(focused(), 'Watch: Episode 1');
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.textContaining('Seen'), findsNothing);
    await close(t);
  });

  testWidgets('shows what was seen, and how far', (t) async {
    await t.runAsync(() async {
      for (var n = 1; n <= 20; n++) {
        await Sql.setPosition(-500 - n, seenToTheEnd, length: 1200);
      }
      await Sql.setPosition(-521, 300, length: 1200);
    });
    await open(t, page);
    expect(find.textContaining('Seen 20 of 30'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle), findsNWidgets(20));
    expect(find.text('05:00 of 20:00'), findsOneWidget);
    expect(
      t.widget<LinearProgressIndicator>(
        find.byType(LinearProgressIndicator),
      ).value,
      0.25,
    );
    expect(focused(), 'Continue: Episode 21, from 05:00');
    // Down leads straight to that episode, and it is on the screen.
    await press(t, [LogicalKeyboardKey.arrowDown]);
    await wait(t, 1);
    expect(focused(), startsWith('Episode 21'));
    final row = t.getRect(find.text('Episode 21'));
    expect(row.top, inInclusiveRange(0, 540));
    await press(t, [LogicalKeyboardKey.arrowDown]);
    await t.pump();
    expect(focused(), startsWith('Episode 22'));
    await close(t);
  });

  testWidgets('paused is saved at once, and shown on return', (t) async {
    await open(t, page);
    await press(t, [ok]);
    await wait(t, 45);
    expect(exo.playing, isTrue);
    expect(await placeOf(t, 1), isNull);
    await press(t, [LogicalKeyboardKey.mediaPlayPause]);
    await wait(t, 1);
    expect(exo.playing, isFalse);
    final place = (await placeOf(t, 1))!;
    expect(place.seconds, inInclusiveRange(38, 46));
    expect(place.length, 1200);

    // On to the next one, and out of it.
    await press(t, [LogicalKeyboardKey.mediaTrackNext]);
    await wait(t, 50);
    await t.binding.handlePopRoute();
    await wait(t, 3);
    expect(find.byType(Player), findsNothing);
    expect(focused(), startsWith('Continue: Episode 2, from 00:'));
    expect(find.byType(LinearProgressIndicator), findsNWidgets(2));
    final recent = (await t.runAsync(MediaRecent.load))!.single;
    expect(recent.episodeTitle, 'Episode 2');
    await close(t);
  });

  testWidgets('"next" during the credits leaves a seen episode', (t) async {
    await open(t, page);
    await press(t, [ok]);
    await wait(t, 4);
    exo.current.position = const Duration(minutes: 17, seconds: 30);
    await wait(t, 1);
    await press(t, [LogicalKeyboardKey.mediaTrackNext]);
    await wait(t, 3);
    expect((await placeOf(t, 1))!.seen, isTrue);
    await t.binding.handlePopRoute();
    await wait(t, 3);
    expect(focused(), 'Watch: Episode 2');
    await close(t);
  });

  testWidgets('the library opens where the viewer stopped', (t) async {
    await t.runAsync(() async {
      await Sql.setPosition(-503, 600, length: 1200);
      await Sql.setPosition(-590, 300, length: 1200);
      await Sql.setPosition(-591, seenToTheEnd, length: 1200);
      await MediaRecent.opened(
        PortalItem.fromJson(season)!,
        episode: 503,
        title: 'Episode 3',
      );
    });
    await open(t, MediaLibrary(portal: portal()));
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Episode 3'), findsOneWidget);
    double? part() => t
        .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
        .value;
    expect(part(), 0.5);
    expect(focused(), contains('Watched'));

    // Films carry their marks too.
    await t.tap(find.text('Films').last);
    await wait(t, 1);
    expect(find.text('Film 90'), findsOneWidget);
    expect(part(), 0.25);
    expect(find.byIcon(Icons.check_circle), findsOneWidget);
    await close(t);
  });
}
