import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart'
    show VideoPlayerPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/film_master.dart';
import 'package:open_tv/backend/intro.dart';
import 'package:open_tv/film_bar.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'support/fake_exo.dart';

// Watching a film with a remote: winding along the bar, audio, subtitles,
// quality, and one episode after another.

final exo = FakeExo();
final web = FakeWeb();
late FakeMasterHost host;

String address(int id) => 'http://host/$id/master.m3u8';

String master({List<String> audio = const [], bool subtitles = false}) => [
  '#EXTM3U',
  for (final (i, a) in audio.indexed)
    '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="$a",LANGUAGE="l$i",'
        'DEFAULT=${i == 0 ? 'YES' : 'NO'},URI="a$i.m3u8"',
  if (subtitles)
    '#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="Русские",LANGUAGE="ru",'
        'DEFAULT=NO,URI="http://host/subs.m3u8"',
  for (final (i, r) in ['854x480', '1280x720', '1920x1080'].indexed) ...[
    '#EXT-X-STREAM-INF:BANDWIDTH=${(i + 1) * 1000000},RESOLUTION=$r,'
        'CODECS="avc1.4d401e,mp4a.40.2"${audio.isEmpty ? '' : ',AUDIO="a"'}',
    'v$i.m3u8',
  ],
  '',
].join('\n');

Channel film(int id) => Channel(
  id: -id,
  name: 'Film $id',
  url: address(id),
  mediaType: MediaType.movie,
  sourceId: Channel.portalSource,
  favorite: false,
  catchupDays: 0,
);

Future<void> open(
  WidgetTester t, {
  int films = 1,
  int index = 0,
  Season? season,
}) async {
  t.view.physicalSize = const Size(1920, 1080);
  t.view.devicePixelRatio = 2;
  addTearDown(t.view.reset);
  final list = [for (var i = 1; i <= films; i++) film(i)];
  exo.start();
  await t.pumpWidget(
    MaterialApp(
      home: Player(
        channel: list[index],
        playlist: list,
        playlistIndex: index,
        season: season,
        settings: Settings(
          resumePlayback: false,
          epgUrl: '',
          extendedArchive: false,
          inactivityMinutes: 0,
        ),
      ),
    ),
  );
  await wait(t, 4);
  expect(exo.playing, isTrue);
}

Future<void> wait(WidgetTester t, num seconds) async {
  for (var i = 0; i < seconds * 4; i++) {
    await t.pump(const Duration(milliseconds: 250));
  }
}

Future<void> close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await wait(t, 40);
  exo.stop();
}

Future<void> press(WidgetTester t, List<LogicalKeyboardKey> keys) async {
  for (final k in keys) {
    await t.sendKeyEvent(k);
    await t.pump(const Duration(milliseconds: 50));
  }
}

const up = LogicalKeyboardKey.arrowUp;
const down = LogicalKeyboardKey.arrowDown;
const left = LogicalKeyboardKey.arrowLeft;
const right = LogicalKeyboardKey.arrowRight;
const ok = LogicalKeyboardKey.select;
const playPause = LogicalKeyboardKey.mediaPlayPause;

int get at => exo.current.position.inSeconds;
FilmBar bar(WidgetTester t) => t.widget<FilmBar>(find.byType(FilmBar));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = web;
  IOOverrides.global = FakeLine(exo);
  VideoPlayerPlatform.instance = exo;

  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => throw PlatformException(code: 'no storage'),
        );
    exo.reset();
    exo.length = const Duration(minutes: 90);
    web.pages.clear();
    web.delay = Duration.zero;
    MasterHost.instance = host = FakeMasterHost();
  });

  group('winding', () {
    testWidgets('OK shows the buttons, "up" reaches the bar', (t) async {
      await open(t);
      await press(t, [ok]);
      expect(bar(t).focused, isFalse);
      await press(t, [up]);
      expect(bar(t).focused, isTrue);
      await press(t, [down]);
      expect(bar(t).focused, isFalse);
      expect(exo.seeks, isEmpty);
      await close(t);
    });

    testWidgets('OK pauses the film, whatever was pressed before', (t) async {
      await open(t);
      await press(t, [ok, right, right, right]);
      await wait(t, 6); // the buttons go away
      await press(t, [ok, ok]);
      expect(exo.playing, isFalse);
      await close(t);
    });

    testWidgets('presses on the bar add up to one jump', (t) async {
      await open(t);
      await press(t, [ok, up]);
      final from = at;
      await press(t, [right, right, right]);
      expect(exo.seeks, isEmpty);
      expect(bar(t).target!.inSeconds, closeTo(from + 30, 1));
      await wait(t, 1);
      expect(exo.seeks, hasLength(1));
      expect(exo.seeks.single.inSeconds, closeTo(from + 30, 1));
      expect(bar(t).target, isNull);
      await close(t);
    });

    testWidgets('left and right work without calling up the bar', (t) async {
      await open(t);
      final from = at;
      await press(t, [right]);
      expect(bar(t).focused, isTrue);
      await wait(t, 1);
      expect(exo.seeks.single.inSeconds, closeTo(from + 10, 1));
      await close(t);
    });

    testWidgets('a held key gets through a film, not past its end', (t) async {
      await open(t);
      await press(t, [ok, up]);
      Future<void> hold(num seconds) async {
        await t.sendKeyDownEvent(right);
        for (var ms = 0; ms < seconds * 1000; ms += 50) {
          await t.pump(const Duration(milliseconds: 50));
          await t.sendKeyRepeatEvent(right);
        }
        await t.sendKeyUpEvent(right);
      }

      await hold(3);
      final reached = bar(t).target!;
      expect(reached.inMinutes, inInclusiveRange(8, 20));
      expect(exo.seeks, isEmpty);
      await hold(20);
      await wait(t, 1);
      expect(exo.seeks, hasLength(1));
      // Not the very end: that would be "watched".
      expect(at, inInclusiveRange(90 * 60 - 10, 90 * 60 - 1));
      await close(t);
    });

    testWidgets('OK jumps at once, Back stays where it was', (t) async {
      await open(t);
      await press(t, [ok, up, right, right, ok]);
      expect(exo.seeks, hasLength(1));
      await t.pump(const Duration(milliseconds: 600));
      expect(exo.playing, isTrue);
      await press(t, [right, right]);
      await t.binding.handlePopRoute();
      await wait(t, 2);
      expect(exo.seeks, hasLength(1));
      expect(find.byType(Player), findsOneWidget);
      await close(t);
    });

    testWidgets('the ±30 buttons add up too', (t) async {
      await open(t);
      await press(t, [ok, right, right]);
      final from = at;
      await press(t, [ok, ok, ok]);
      await wait(t, 1);
      expect(exo.seeks.single.inSeconds, closeTo(from + 90, 1));
      await close(t);
    });

    testWidgets('a finger puts the film where it is dropped', (t) async {
      await open(t);
      await t.tapAt(const Offset(480, 200));
      await t.pump(const Duration(milliseconds: 300));
      final track = t.getRect(find.byKey(FilmBar.trackKey));
      await t.tapAt(Offset(track.left + track.width / 2, track.center.dy));
      await wait(t, 1);
      expect(exo.seeks.single.inMinutes, 45);
      final drag = await t.startGesture(track.center);
      await drag.moveBy(const Offset(40, 0));
      await drag.moveTo(Offset(track.left + track.width / 4, track.center.dy));
      await t.pump();
      expect(bar(t).target!.inMinutes, 22);
      expect(exo.seeks, hasLength(1)); // not while the finger is down
      await drag.up();
      await wait(t, 1);
      expect(exo.seeks, hasLength(2));
      expect(exo.seeks.last.inMinutes, 22);
      await close(t);
    });

    testWidgets('the play/pause key always does just that', (t) async {
      await open(t);
      await press(t, [playPause]);
      expect(exo.playing, isFalse);
      await press(t, [up, playPause]);
      expect(exo.playing, isTrue);
      expect(exo.seeks, isEmpty);
      await close(t);
    });

    testWidgets('live channels keep their keys', (t) async {
      exo.length = null;
      exo.start();
      await t.pumpWidget(
        MaterialApp(
          home: Player(
            channel: Channel(
              id: 1,
              name: 'Live',
              url: 'http://host/live/index.m3u8',
              mediaType: MediaType.livestream,
              sourceId: 1,
              favorite: false,
              catchupDays: 0,
            ),
            settings: Settings(
              resumePlayback: false,
              epgUrl: '',
              extendedArchive: false,
              inactivityMinutes: 0,
            ),
          ),
        ),
      );
      await wait(t, 4);
      await press(t, [ok]);
      expect(find.byType(FilmBar), findsNothing);
      await press(t, [ok]);
      expect(exo.playing, isFalse);
      await close(t);
    });
  });

  group('audio', () {
    const names = ['Русский', 'Русский 2', 'Английский'];

    testWidgets('is chosen by name and kept through an outage', (t) async {
      web.pages[address(1)] = master(audio: names);
      await open(t);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.audiotrack));
      await t.pump(const Duration(milliseconds: 300));
      expect(find.text('Английский'), findsOneWidget);
      await t.tap(find.text('Английский'));
      await t.pump(const Duration(milliseconds: 300));
      expect(exo.audio.last, (name: 'Английский', index: 2));

      exo.net = Net.refused;
      await wait(t, 20);
      exo.audio.clear();
      exo.net = Net.up;
      await wait(t, 8);
      expect(exo.playing, isTrue);
      expect(exo.audio.last, (name: 'Английский', index: 2));
      await close(t);
    });

    testWidgets('the current track is marked', (t) async {
      web.pages[address(1)] = master(audio: names);
      await open(t);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.audiotrack));
      await t.pump(const Duration(milliseconds: 300));
      Finder mark(String name) => find.descendant(
        of: find.widgetWithText(ListTile, name),
        matching: find.byIcon(Icons.check),
      );
      expect(mark('Русский'), findsOneWidget);
      expect(mark('Английский'), findsNothing);
      await t.tap(find.text('Русский 2'));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.byIcon(Icons.audiotrack));
      await t.pump(const Duration(milliseconds: 300));
      expect(mark('Русский 2'), findsOneWidget);
      expect(mark('Русский'), findsNothing);
      await close(t);
    });

    testWidgets('no choice, no button', (t) async {
      web.pages[address(1)] = master();
      await open(t);
      await press(t, [ok]);
      expect(find.byIcon(Icons.audiotrack), findsNothing);
      expect(find.byIcon(Icons.subtitles), findsNothing);
      await close(t);
    });
  });

  testWidgets('subtitles of the stream can be turned on and off', (t) async {
    web.pages[address(1)] = master(subtitles: true);
    web.pages['http://host/subs.m3u8'] =
        '#EXTM3U\n#EXT-X-TARGETDURATION:5400\n#EXTINF:5400,\n'
        'http://host/subs.vtt\n#EXT-X-ENDLIST\n';
    web.pages['http://host/subs.vtt'] =
        'WEBVTT\n\n00:00:01.000 --> 00:30:00.000\nПривет\n';
    await open(t);
    expect(find.textContaining('Привет', findRichText: true), findsNothing);
    await press(t, [ok]);
    await t.tap(find.byIcon(Icons.subtitles));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('Русские'));
    await wait(t, 2);
    expect(find.textContaining('Привет', findRichText: true), findsWidgets);
    await t.tap(find.byIcon(Icons.subtitles));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text('Off'));
    await wait(t, 2);
    expect(find.textContaining('Привет', findRichText: true), findsNothing);
    await close(t);
  });

  group('quality', () {
    testWidgets('fixed on the fly, in the same place, same audio', (t) async {
      web.pages[address(1)] = master(audio: ['Русский', 'Английский']);
      web.pages[FakeMasterHost.address] = web.pages[address(1)]!;
      await open(t);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.audiotrack));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('Английский'));
      await wait(t, 20);
      final from = at;
      exo.audio.clear();

      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.high_quality));
      await t.pump(const Duration(milliseconds: 300));
      for (final q in ['1080p', '720p', '480p']) {
        expect(find.text(q), findsOneWidget);
      }
      await t.tap(find.text('720p'));
      await wait(t, 4);
      expect(exo.loads.last.url, FakeMasterHost.address);
      expect(host.served.last, contains('1280x720'));
      expect(host.served.last, isNot(contains('1920x1080')));
      expect(exo.playing, isTrue);
      expect(at, closeTo(from + 4, 4));
      expect(exo.audio.last, (name: 'Английский', index: 1));

      // And back to automatic.
      await t.tap(find.byIcon(Icons.high_quality));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('Auto'));
      await wait(t, 4);
      expect(exo.loads.last.url, address(1));
      expect(exo.playing, isTrue);
      await close(t);
    });

    testWidgets('goes on to the next episode, from its own playlist', (
      t,
    ) async {
      for (final i in [1, 2]) {
        web.pages[address(i)] = master().replaceAll('v0', 'film$i-v0');
      }
      await open(t, films: 2);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.high_quality));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('480p'));
      await wait(t, 3);
      expect(host.served.last, contains('http://host/1/film1-v0.m3u8'));
      await press(t, [LogicalKeyboardKey.mediaTrackNext]);
      await wait(t, 3);
      expect(host.served.last, contains('http://host/2/film2-v0.m3u8'));
      expect(exo.playing, isTrue);
      await close(t);
    });

    testWidgets('stays automatic when it cannot be fixed', (t) async {
      web.pages[address(1)] = master();
      host.broken = true;
      await open(t);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.high_quality));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('480p'));
      await wait(t, 4);
      expect(exo.loads.last.url, address(1));
      expect(exo.playing, isTrue);
      await close(t);
    });

    testWidgets('one quality, no button', (t) async {
      web.pages[address(1)] =
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=16000000,'
          'RESOLUTION=3840x2160,CODECS="hev1.2.4.L150.90,mp4a.40.2"\nv.m3u8\n';
      await open(t);
      await press(t, [ok]);
      expect(find.byIcon(Icons.high_quality), findsNothing);
      await close(t);
    });
  });

  group('episodes', () {
    testWidgets('the next one follows by itself, in the same voice', (t) async {
      for (final i in [1, 2]) {
        web.pages[address(i)] = master(audio: ['Русский', 'Английский']);
      }
      exo.length = const Duration(seconds: 60);
      await open(t, films: 2);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.audiotrack));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('Английский'));
      await wait(t, 58);
      expect(find.textContaining('Next episode'), findsOneWidget);
      expect(exo.loads.last.url, address(1)); // time to say no
      await wait(t, 14);
      expect(exo.loads.last.url, address(2));
      expect(exo.playing, isTrue);
      expect(exo.audio.last, (name: 'Английский', index: 1));
      expect(at, lessThan(12));
      await close(t);
    });

    testWidgets('a voice is found again in another order', (t) async {
      web.pages[address(1)] = master(audio: ['Русский', 'Английский']);
      web.pages[address(2)] = master(audio: ['Английский', 'Русский']);
      await open(t, films: 2);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.audiotrack));
      await t.pump(const Duration(milliseconds: 300));
      await t.tap(find.text('Английский'));
      await wait(t, 1);
      exo.audio.clear();
      web.delay = const Duration(seconds: 3); // the film starts sooner
      await press(t, [LogicalKeyboardKey.mediaTrackNext]);
      await wait(t, 8);
      expect(exo.loads.last.url, address(2));
      expect(exo.audio.map((a) => a.index).toSet(), {0});
      await close(t);
    });

    testWidgets('OK does not wait for it, Back calls it off', (t) async {
      exo.length = const Duration(seconds: 20);
      await open(t, films: 3);
      await wait(t, 18);
      expect(find.textContaining('Next episode'), findsOneWidget);
      await press(t, [ok]);
      await wait(t, 1);
      expect(exo.loads.last.url, address(2));
      await wait(t, 21);
      expect(find.textContaining('Next episode'), findsOneWidget);
      await t.binding.handlePopRoute();
      await wait(t, 20);
      expect(find.byType(Player), findsOneWidget);
      expect(exo.loads.last.url, address(2));
      await close(t);
    });

    testWidgets('winding back at the end stays in this one', (t) async {
      exo.length = const Duration(seconds: 60);
      await open(t, films: 2);
      await wait(t, 58);
      expect(find.textContaining('Next episode'), findsOneWidget);
      await press(t, [left, left]);
      expect(find.textContaining('Next episode'), findsNothing);
      await wait(t, 10);
      expect(exo.loads.last.url, address(1));
      expect(at, inInclusiveRange(40, 55));
      expect(exo.playing, isTrue);
      await close(t);
    });

    testWidgets('buttons lead to the neighbours', (t) async {
      await open(t, films: 3, index: 1);
      await press(t, [ok]);
      await t.tap(find.byIcon(Icons.skip_next));
      await wait(t, 3);
      expect(exo.loads.last.url, address(3));
      await press(t, [ok]);
      expect(find.byIcon(Icons.skip_next), findsNothing);
      await t.tap(find.byIcon(Icons.skip_previous));
      await wait(t, 3);
      expect(exo.loads.last.url, address(2));
      expect(exo.alive, hasLength(1));
      await close(t);
    });

    testWidgets('tells which one is being watched', (t) async {
      final told = <int?>[];
      await open(
        t,
        films: 3,
        season: Season(onEpisode: (c) => told.add(c.id)),
      );
      expect(told, [-1]);
      await press(t, [LogicalKeyboardKey.mediaTrackNext]);
      await wait(t, 3);
      expect(told, [-1, -2]);
      await close(t);
    });

    testWidgets('titles wound past twice are offered to be skipped', (t) async {
      final kept = <Intro?>[];
      await open(t, films: 3, season: Season(onIntro: kept.add));
      Future<int> windPast() async {
        while (at < 34) {
          await wait(t, 0.5);
          expect(find.textContaining('Skip intro'), findsNothing);
        }
        final from = at;
        await press(t, [right, right, right, right, right, right]);
        await wait(t, 20);
        return from;
      }

      final from = await windPast();
      expect(kept.single!.from, closeTo(from, 1));
      expect(kept.single!.to, closeTo(from + 60, 1));
      expect(kept.single!.sure, isFalse);
      await press(t, [LogicalKeyboardKey.mediaTrackNext]);
      await wait(t, 3);
      await windPast(); // nothing was offered here yet
      expect(kept.last!.sure, isTrue);

      await press(t, [LogicalKeyboardKey.mediaTrackNext]);
      await wait(t, 12);
      expect(find.textContaining('Skip intro'), findsNothing);
      await wait(t, 22);
      expect(find.textContaining('Skip intro'), findsOneWidget);
      await press(t, [ok]);
      await wait(t, 2);
      expect(at, inInclusiveRange(kept.last!.to, kept.last!.to + 4));
      expect(find.textContaining('Skip intro'), findsNothing);
      expect(exo.playing, isTrue);
      await wait(t, 20);
      expect(kept, hasLength(2)); // the skip itself teaches nothing
      await close(t);
    });

    testWidgets('the offer steps aside for the buttons', (t) async {
      await open(t, films: 2, season: const Season(intro: Intro(14, 90, 9, sure: true)));
      await wait(t, 6);
      expect(find.textContaining('Skip intro'), findsOneWidget);
      await press(t, [right]); // winding by hand
      expect(find.textContaining('Skip intro'), findsNothing);
      await wait(t, 2);
      expect(at, lessThan(40));
      await close(t);
    });

    testWidgets('after the end "play" starts the film over', (t) async {
      exo.length = const Duration(seconds: 10);
      await open(t);
      await wait(t, 10);
      expect(exo.current.ended, isTrue);
      await press(t, [playPause]);
      await wait(t, 2);
      expect(at, lessThan(5));
      expect(exo.current.ended, isFalse);
      expect(exo.playing, isTrue);
      await close(t);
    });
  });
}
