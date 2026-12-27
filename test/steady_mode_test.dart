import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart'
    show VideoPlayerPlatform;
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/stream_keeper.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/media_type.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/player.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'support/fake_exo.dart';

// "Steady mode": the player and the keeper leave each other's work alone, and
// whatever becomes of the keeper, the channel plays.

final exo = FakeExo();
late FakeKeeper keeper;

String address(int id) => 'http://host/$id/index.m3u8';

Channel channel(int id) => Channel(
  id: id,
  name: 'Channel $id',
  url: address(id),
  mediaType: MediaType.livestream,
  sourceId: 1,
  favorite: false,
  catchupDays: 3,
);

Future<void> open(
  WidgetTester t, {
  bool steady = true,
  DateTime? archiveStart,
}) async {
  final list = [for (var i = 1; i <= 3; i++) channel(i)];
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
          steadyMode: steady,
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

Future<double> secondsUntil(WidgetTester t, bool Function() ok) async {
  final start = clock.now();
  while (!ok() && clock.now().difference(start).inSeconds < 120) {
    await t.pump(const Duration(milliseconds: 250));
  }
  return clock.now().difference(start).inMilliseconds / 1000;
}

Future<void> close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await wait(t, 40);
  exo.stop();
}

bool get kept => exo.loads.last.url.startsWith(FakeKeeper.base);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = NoHttp();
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
    StreamKeeper.instance = keeper = FakeKeeper(exo);
  });

  testWidgets('off unless asked for', (t) async {
    expect(Settings().steadyMode, isFalse);
    await open(t, steady: false);
    await wait(t, 3);
    expect(exo.playing, isTrue);
    expect(exo.loads.single.url, address(1));
    expect(keeper.opened, isEmpty);
    await close(t);
  });

  testWidgets('channels go through the keeper, one at a time', (t) async {
    await open(t);
    await wait(t, 3);
    expect(exo.playing, isTrue);
    expect(kept, isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.channelUp);
    await wait(t, 3);
    expect(exo.playing, isTrue);
    expect(kept, isTrue);
    expect(keeper.opened.length, 2);
    expect(keeper.opened.map((o) => o.again), everyElement(isFalse));
    expect(keeper.opened.last.url, isNot(address(1)));
    await close(t);
    expect(keeper.open_, isNull);
  });

  testWidgets('an outage is left to the keeper', (t) async {
    for (final net in [Net.refused, Net.blackhole]) {
      exo.reset();
      StreamKeeper.instance = keeper = FakeKeeper(exo);
      await open(t);
      await wait(t, 5);
      exo.net = net;
      await wait(t, 45);
      expect(exo.playing, isFalse);
      expect(exo.loads.length, 1, reason: '$net');
      exo.net = Net.up;
      expect(await secondsUntil(t, () => exo.playing), lessThan(1.1));
      await wait(t, 20);
      expect(exo.loads.length, 1, reason: '$net');
      await close(t);
    }
  });

  testWidgets('but not for ever', (t) async {
    await open(t);
    await wait(t, 5);
    exo.net = Net.refused;
    await wait(t, 180);
    expect(kept, isFalse); // by now without it
    expect(keeper.open_, isNull);
    exo.net = Net.up;
    expect(await secondsUntil(t, () => exo.playing), lessThan(4));
    await close(t);
  });

  testWidgets('a stream that hangs all the same is taken up again', (t) async {
    await open(t);
    await wait(t, 5);
    exo.current.hung = true;
    await secondsUntil(t, () => exo.loads.length > 1);
    await wait(t, 3);
    expect(exo.playing, isTrue);
    expect(kept, isTrue);
    expect(keeper.opened.last, (url: address(1), again: true, whole: false));
    await close(t);
  });

  testWidgets('without a keeper the channel plays directly', (t) async {
    keeper.broken = true;
    await open(t);
    await wait(t, 3);
    expect(exo.playing, isTrue);
    expect(exo.loads.single.url, address(1));
    await close(t);
  });

  testWidgets('so does one the keeper cannot handle, at once', (t) async {
    exo.stuckUrls.add(FakeKeeper.base);
    await open(t);
    await wait(t, 1);
    keeper.unfit.add(address(1));
    expect(await secondsUntil(t, () => exo.playing), lessThan(2));
    expect(exo.loads.last.url, address(1));
    expect(keeper.open_, isNull);
    await close(t);
  });

  testWidgets('and one it gets nowhere with', (t) async {
    exo.stuckUrls.add(FakeKeeper.base);
    await open(t);
    expect(await secondsUntil(t, () => exo.playing), lessThan(45));
    expect(exo.loads.last.url, address(1));
    await close(t);
  });

  group('a recording', () {
    int utcOf(String url) => int.parse(Uri.parse(url).queryParameters['utc']!);
    final start = DateTime.now().subtract(const Duration(hours: 5));

    testWidgets('goes through the keeper too, from the start of its window', (
      t,
    ) async {
      await open(t, steady: false, archiveStart: start);
      await wait(t, 3);
      final direct = utcOf(exo.loads.last.url);
      await close(t);
      await open(t, archiveStart: start);
      await wait(t, 3);
      expect(exo.playing, isTrue);
      expect(kept, isTrue);
      expect(keeper.opened.single.whole, isTrue);
      // Left to itself the player starts 30 s into the window, and is given
      // one that begins as much earlier. The keeper's starts where it should.
      expect(utcOf(keeper.opened.single.url) - direct, 30);
      await close(t);
    });

    testWidgets('-30 s goes back 30 s', (t) async {
      await open(t, archiveStart: start);
      await wait(t, 60);
      final played = exo.current.position.inSeconds;
      expect(played, greaterThan(50));
      for (final k in [
        LogicalKeyboardKey.select, // controls, on "pause"
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.select,
      ]) {
        await t.sendKeyEvent(k);
      }
      await wait(t, 3);
      expect(keeper.opened, hasLength(2));
      expect(
        utcOf(keeper.opened.last.url) - utcOf(keeper.opened.first.url),
        closeTo(played - 30, 7),
      );
      expect(exo.playing, isTrue);
      await close(t);
    });

    testWidgets('a short outage is left to the keeper, a long one is not', (
      t,
    ) async {
      await open(t, archiveStart: start);
      await wait(t, 30);
      exo.net = Net.refused;
      await wait(t, 45);
      expect(exo.playing, isFalse);
      expect(exo.loads, hasLength(1));
      final played = exo.current.position.inSeconds;
      await wait(t, 90);
      exo.net = Net.up;
      expect(await secondsUntil(t, () => exo.playing), lessThan(5));
      // Asked for anew where it froze: the old window has moved on.
      final last = exo.loads.last.url;
      final direct = !last.startsWith(FakeKeeper.base);
      expect(
        utcOf(direct ? last : keeper.opened.last.url) +
            (direct ? 30 : 0) -
            utcOf(keeper.opened.first.url),
        closeTo(played, 7),
      );
      await close(t);
    });

    testWidgets('the keeper cannot handle plays directly, same moment', (
      t,
    ) async {
      exo.stuckUrls.add(FakeKeeper.base);
      await open(t, archiveStart: start);
      await wait(t, 1);
      final first = utcOf(keeper.opened.single.url);
      keeper.unfit.add(keeper.opened.single.url);
      expect(await secondsUntil(t, () => exo.playing), lessThan(3));
      expect(utcOf(exo.loads.last.url) + 30, closeTo(first, 7));
      expect(keeper.open_, isNull);
      expect(keeper.opened, hasLength(1));
      await close(t);
    });
  });

  testWidgets('a film just gets a bigger reserve in the player', (t) async {
    for (final (steady, least, most) in [(false, 20, 40), (true, 40, 60)]) {
      exo.start();
      await t.pumpWidget(
        MaterialApp(
          home: Player(
            channel: channel(1)..mediaType = MediaType.movie,
            settings: Settings(
              resumePlayback: false,
              epgUrl: '',
              extendedArchive: false,
              inactivityMinutes: 0,
              steadyMode: steady,
            ),
          ),
        ),
      );
      await wait(t, 3);
      expect(exo.playing, isTrue);
      expect(exo.loads.last.url, address(1));
      expect(keeper.opened, isEmpty);
      expect(exo.current.buffering!.minBufferMs, least * 1000);
      // A minute of 4K is 120 MB, and old boxes have little more than that.
      expect(exo.current.buffering!.maxBufferMs, most * 1000);
      await close(t);
    }
  });

  testWidgets('asleep nothing is kept, awake it starts at the live edge', (
    t,
  ) async {
    await open(t);
    await wait(t, 5);
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await wait(t, 1);
    expect(keeper.open_, isNull);
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      t.binding.handleAppLifecycleStateChanged(s);
    }
    await wait(t, 3);
    expect(exo.playing, isTrue);
    expect(keeper.opened.last, (url: address(1), again: false, whole: false));
    await close(t);
  });
}
