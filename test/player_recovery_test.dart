import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart'
    show VideoPlayerPlatform, VideoFormat;
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'support/fake_exo.dart';

// What the viewer lives through when the connection drops, hangs or crawls:
// how soon the picture is back, and that nothing is restarted needlessly.

final exo = FakeExo();

Channel channel(
  int id, {
  String? url,
  MediaType type = MediaType.livestream,
  int catchupDays = 0,
}) => Channel(
      id: id,
      name: 'Channel $id',
      url: url ?? 'http://host/$id/index.m3u8',
      mediaType: type,
      sourceId: 1,
      favorite: false,
      catchupDays: catchupDays,
    );

Future<void> openPlayer(
  WidgetTester t, [
  List<Channel>? channels,
  DateTime? archiveStart,
]) async {
  final list = channels ?? [for (var i = 1; i <= 6; i++) channel(i)];
  exo.start();
  await t.pumpWidget(
    MaterialApp(
      home: Player(
        channel: list.first,
        playlist: list,
        archiveStart: archiveStart,
        settings: Settings(
          resumePlayback: false,
          epgUrl: '',
          extendedArchive: false,
          inactivityMinutes: 0,
        ),
      ),
    ),
  );
}

Future<void> wait(WidgetTester t, num seconds) async {
  for (var i = 0; i < seconds * 4; i++) {
    await t.pump(const Duration(milliseconds: 250));
  }
}

/// Seconds until [ok]; gives up after [max].
Future<double> secondsUntil(
  WidgetTester t,
  bool Function() ok, {
  int max = 120,
}) async {
  final start = clock.now();
  while (!ok() && clock.now().difference(start).inSeconds < max) {
    await t.pump(const Duration(milliseconds: 250));
  }
  return clock.now().difference(start).inMilliseconds / 1000;
}

Future<void> close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await wait(t, 40); // whatever was still under way runs out
  exo.stop();
}

void lifecycle(WidgetTester t, List<AppLifecycleState> states) {
  for (final s in states) {
    t.binding.handleAppLifecycleStateChanged(s);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = NoHttp();
  IOOverrides.global = FakeLine(exo);
  VideoPlayerPlatform.instance = exo;

  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    // No storage in tests: the player has to manage without the database.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => throw PlatformException(code: 'no storage'),
        );
    exo.reset();
  });

  group('the picture is back within 4 s of the network', () {
    for (final net in [Net.refused, Net.blackhole]) {
      for (final outage in [15, 30, 60, 120, 300]) {
        testWidgets('${net.name}, $outage s', (t) async {
          await openPlayer(t);
          await wait(t, 20);
          expect(exo.playing, isTrue);

          exo.net = net;
          await wait(t, outage);
          expect(exo.playing, isFalse);
          exo.net = Net.up;

          final took = await secondsUntil(t, () => exo.playing);
          printOnFailure('took $took s');
          expect(took, lessThanOrEqualTo(4));
          await close(t);
        });
      }
    }
  });

  testWidgets('a hung stream is reconnected within 3 s of freezing', (t) async {
    await openPlayer(t);
    await wait(t, 20);
    exo.current.hung = true; // the network itself is fine
    await secondsUntil(t, () => !exo.playing);

    final took = await secondsUntil(t, () => exo.playing);
    printOnFailure('took $took s');
    expect(took, lessThanOrEqualTo(3));
    expect(exo.loads, hasLength(2));
    await close(t);
  });

  testWidgets('says that it is reconnecting, and stops saying it', (t) async {
    await openPlayer(t);
    await wait(t, 20);
    exo.net = Net.refused;
    await wait(t, 20);
    expect(find.textContaining('reconnecting'), findsOneWidget);
    exo.net = Net.up;
    await wait(t, 6);
    expect(find.textContaining('reconnecting'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await close(t);
  });

  testWidgets('a slow line that keeps delivering is left alone', (t) async {
    exo.net = Net.slow;
    await openPlayer(t, [channel(1)]);
    await secondsUntil(t, () => exo.playing);
    expect(exo.playing, isTrue);
    expect(exo.loads, hasLength(1));
    await close(t);
  });

  testWidgets('a dead channel is not hammered for hours', (t) async {
    await openPlayer(t, [channel(1, url: 'http://host/dead/index.m3u8')]);
    await wait(t, 600);
    final before = exo.loads.length;
    await wait(t, 600);
    expect(exo.loads.length - before, inInclusiveRange(20, 60));
    await close(t);
  });

  group('pause', () {
    Future<void> pressOk(WidgetTester t) async {
      await t.sendKeyEvent(LogicalKeyboardKey.select);
      await t.pump();
    }

    testWidgets('a drop does not restart playback, resuming reconnects', (
      t,
    ) async {
      await openPlayer(t);
      await wait(t, 20);
      await pressOk(t); // shows the controls
      await pressOk(t); // pauses
      expect(exo.current.playWhenReady, isFalse);

      exo.net = Net.refused;
      await wait(t, 10);
      exo.net = Net.up;
      await wait(t, 60);
      expect(exo.playing, isFalse);
      expect(exo.loads, hasLength(1));

      await pressOk(t);
      await pressOk(t);
      expect(
        await secondsUntil(t, () => exo.playing),
        lessThanOrEqualTo(2),
      );
      await close(t);
    });
  });

  group('sleep', () {
    const down = [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ];
    const up = [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ];

    testWidgets('the channel is back at once, and silent meanwhile', (t) async {
      await openPlayer(t);
      await wait(t, 20);
      lifecycle(t, down);
      await wait(t, 60);
      expect(exo.playing, isFalse);
      expect(exo.loads, hasLength(1));
      lifecycle(t, up);
      expect(
        await secondsUntil(t, () => exo.playing),
        lessThanOrEqualTo(2),
      );
      await close(t);
    });

    testWidgets('a stream that was just reconnecting comes back too', (
      t,
    ) async {
      await openPlayer(t);
      await wait(t, 20);
      exo.net = Net.refused;
      await wait(t, 20);
      lifecycle(t, down);
      final before = exo.loads.length;
      await wait(t, 60);
      expect(exo.loads, hasLength(before));
      exo.net = Net.up;
      lifecycle(t, up);
      expect(
        await secondsUntil(t, () => exo.playing),
        lessThanOrEqualTo(2),
      );
      await close(t);
    });

    testWidgets('a channel paused by the viewer stays paused', (t) async {
      await openPlayer(t);
      await wait(t, 20);
      await t.sendKeyEvent(LogicalKeyboardKey.select);
      await t.sendKeyEvent(LogicalKeyboardKey.select);
      lifecycle(t, down);
      await wait(t, 10);
      lifecycle(t, up);
      await wait(t, 30);
      expect(exo.playing, isFalse);
      await close(t);
    });
  });

  group('zapping', () {
    testWidgets('works while a channel hangs', (t) async {
      await openPlayer(t, [
        channel(1),
        channel(2, url: 'http://host/dead/index.m3u8'),
        channel(3),
      ]);
      await wait(t, 20);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await wait(t, 2);
      expect(exo.playing, isFalse);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      expect(
        await secondsUntil(t, () => exo.playing),
        lessThanOrEqualTo(1),
      );
      expect(exo.current.url, contains('/3/'));
      expect(exo.alive, hasLength(1));
      await close(t);
    });

    testWidgets('skips the channels in between', (t) async {
      await openPlayer(t);
      await wait(t, 20);
      for (var i = 0; i < 4; i++) {
        await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await t.pump(const Duration(milliseconds: 200));
      }
      await wait(t, 2);
      expect(exo.current.url, contains('/5/'));
      expect(
        [for (final l in exo.loads) l.url],
        [contains('/1/'), contains('/2/'), contains('/5/')],
      );
      // Only the last name is shown, not a queue of all of them.
      expect(find.text('Channel 3'), findsNothing);
      await close(t);
    });

    testWidgets('during the first load leaves no second player behind', (
      t,
    ) async {
      exo.net = Net.slow;
      await openPlayer(t);
      await wait(t, 2);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await wait(t, 30);
      expect(exo.alive, hasLength(1));
      expect(exo.current.url, contains('/2/'));
      await close(t);
      expect(exo.alive, isEmpty);
    });
  });

  testWidgets('a film continues where it broke off', (t) async {
    await openPlayer(t, [
      channel(1, url: 'http://host/film.mp4', type: MediaType.movie),
    ]);
    await wait(t, 60);
    expect(exo.current.position, greaterThan(const Duration(seconds: 50)));
    exo.net = Net.refused;
    await wait(t, 30);
    final at = exo.current.position;
    exo.net = Net.up;
    final took = await secondsUntil(t, () => exo.playing);
    expect(took, lessThanOrEqualTo(4));
    await wait(t, 2);
    printOnFailure('broke at $at, now ${exo.current.position}');
    expect(exo.current.position, greaterThan(const Duration(seconds: 55)));
    await close(t);
  });

  group('archive', () {
    int utcOf(String url) => int.parse(Uri.parse(url).queryParameters['utc']!);
    Future<void> openArchive(WidgetTester t) => openPlayer(t, [
      channel(1, catchupDays: 7),
    ], DateTime.now().subtract(const Duration(hours: 3)));

    testWidgets('-30 s goes back 30 s', (t) async {
      await openArchive(t);
      await wait(t, 10);
      expect(exo.playing, isTrue);
      final played = exo.current.position.inSeconds - 30;
      await t.sendKeyEvent(LogicalKeyboardKey.select); // controls, on "pause"
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.select);
      await wait(t, 2);
      expect(exo.loads, hasLength(2));
      expect(
        utcOf(exo.loads.last.url) - utcOf(exo.loads.first.url),
        closeTo(played - 30, 7),
      );
      await close(t);
    });

    testWidgets('after an outage it goes on from the same place', (t) async {
      await openArchive(t);
      await wait(t, 60);
      exo.net = Net.refused;
      await secondsUntil(t, () => !exo.playing);
      final played = exo.current.position.inSeconds - 30;
      await wait(t, 45);
      exo.net = Net.up;
      expect(
        await secondsUntil(t, () => exo.playing),
        lessThanOrEqualTo(4),
      );
      expect(
        utcOf(exo.loads.last.url) - utcOf(exo.loads.first.url),
        closeTo(played, 7),
      );
      await close(t);
    });
  });

  group('stream format', () {
    Future<List<VideoFormat?>> formatsFor(WidgetTester t, String url) async {
      await openPlayer(t, [channel(1, url: url)]);
      await wait(t, 12);
      final f = [for (final p in exo.players.values) p.format];
      await close(t);
      return f;
    }

    testWidgets('dots in the name do not hide the playlist', (t) async {
      expect(await formatsFor(t, 'http://host/my.channel.m3u8?t=1'), [
        VideoFormat.hls,
      ]);
    });

    testWidgets('what has played once is what a reconnect uses', (t) async {
      await openPlayer(t, [channel(1, url: 'http://host/live/user/12345')]);
      await wait(t, 20);
      final used = exo.current.format;
      exo.current.hung = true;
      await secondsUntil(t, () => exo.loads.length > 1);
      expect(exo.current.format, used);
      await close(t);
    });

    testWidgets('an address without an extension plays', (t) async {
      expect(await formatsFor(t, 'http://host/live/user/12345'), [
        VideoFormat.other,
      ]);
    });
  });
}
