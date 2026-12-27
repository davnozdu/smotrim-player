import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart'
    show VideoPlayerPlatform;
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

// A channel hangs: its other streams are offered, and gone with the trouble.

final exo = FakeExo();

/// When each stream was asked whether it is alive.
final checks = <({DateTime at, String url})>[];
var running = 0;
var mostAtOnce = 0;

Channel channel(String name, String url, {String group = 'tv'}) => Channel(
  id: name.hashCode,
  name: name,
  group: group,
  url: 'http://host/$url/index.m3u8',
  mediaType: MediaType.livestream,
  sourceId: 1,
  favorite: false,
);

final ntv = channel('НТВ', 'ntv');
final dead = channel('НТВ', 'dead');
final hd = channel('НТВ HD', 'hd');
final fhd = channel('НТВ FHD', 'dead-fhd');
final uhd = channel('НТВ UHD', 'uhd');
final tnt = channel('ТНТ', 'tnt');
final rbc = channel('РБК', 'rbc');

Future<void> open(
  WidgetTester t,
  List<Channel> channels, {
  bool auto = false,
  Map<String, String>? pins,
}) async {
  exo.start();
  await t.pumpWidget(
    MaterialApp(
      home: Player(
        channel: channels.first,
        playlist: channels,
        checkStream: (url, {headers = const {}}) async {
          checks.add((at: clock.now(), url: url));
          running++;
          if (running > mostAtOnce) mostAtOnce = running;
          await Future<void>.delayed(const Duration(milliseconds: 400));
          running--;
          return !url.contains('dead') && exo.net == Net.up;
        },
        settings: Settings(
          resumePlayback: false,
          epgUrl: '',
          extendedArchive: false,
          inactivityMinutes: 0,
          autoSwitchStream: auto,
          categoryPins: pins,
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
  while (!ok() && clock.now().difference(start).inSeconds < 60) {
    await t.pump(const Duration(milliseconds: 250));
  }
  return clock.now().difference(start).inMilliseconds / 1000;
}

Future<void> close(WidgetTester t) async {
  await t.pumpWidget(const SizedBox());
  await wait(t, 40);
  exo.stop();
}

Finder tile(Channel c) => find.text(c.name);
Finder dot(Channel c) => find.byKey(ValueKey('alive ${c.name}'));
bool shown(Finder f) => f.evaluate().isNotEmpty;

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
    checks.clear();
    running = mostAtOnce = 0;
  });

  testWidgets('offered after 3 s, with a green dot for the living', (t) async {
    await open(t, [dead, tnt, hd, fhd, uhd]);
    final took = await secondsUntil(t, () => shown(tile(hd)));
    expect(took, inInclusiveRange(3, 4));
    expect(shown(tile(tnt)), isFalse);
    expect(shown(dot(hd)), isFalse); // not known yet
    await wait(t, 1.5);
    expect(shown(dot(hd)), isTrue);
    expect(shown(dot(uhd)), isTrue);
    expect(shown(dot(fhd)), isFalse);
    expect(mostAtOnce, lessThanOrEqualTo(2));
    await close(t);
  });

  testWidgets('gone as soon as the picture is back', (t) async {
    await open(t, [ntv, hd, uhd]);
    await wait(t, 20);
    expect(exo.playing, isTrue);
    exo.net = Net.refused;
    await secondsUntil(t, () => shown(tile(hd)));
    expect(shown(tile(hd)), isTrue);
    exo.net = Net.up;
    await secondsUntil(t, () => exo.playing);
    await wait(t, 1);
    expect(shown(tile(hd)), isFalse);
    expect(exo.current.url, contains('/ntv/')); // still the same stream
    await close(t);
  });

  testWidgets('nothing is searched or checked while it plays', (t) async {
    await open(t, [ntv, hd, uhd]);
    await wait(t, 120);
    expect(checks, isEmpty);
    expect(shown(tile(hd)), isFalse);
    await close(t);
  });

  testWidgets('checks stop with the trouble and are rare meanwhile', (t) async {
    await open(t, [dead, hd, uhd]);
    await wait(t, 34);
    expect(checks.length, inInclusiveRange(4, 8)); // 2 streams, every 10 s
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await secondsUntil(t, () => exo.playing);
    final before = checks.length;
    await wait(t, 60);
    expect(checks, hasLength(before));
    await close(t);
  });

  testWidgets('left, right and OK switch at once', (t) async {
    await open(t, [dead, tnt, hd, uhd]);
    await wait(t, 6);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(
      await secondsUntil(t, () => exo.playing),
      lessThanOrEqualTo(1),
    );
    expect(exo.current.url, contains('/uhd/'));
    expect(exo.alive, hasLength(1));
    await wait(t, 2);
    expect(shown(tile(hd)), isFalse);
    // Down goes on to the neighbour of the channel that hung.
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await wait(t, 2);
    expect(exo.current.url, contains('/tnt/'));
    await close(t);
  });

  testWidgets('a finger does too', (t) async {
    await open(t, [dead, hd, uhd]);
    await wait(t, 6);
    await t.tap(tile(uhd));
    await secondsUntil(t, () => exo.playing);
    expect(exo.current.url, contains('/uhd/'));
    await close(t);
  });

  testWidgets('OK takes a living one even if a dead one is first', (t) async {
    await open(t, [dead, channel('НТВ SD', 'dead-sd'), hd]);
    await wait(t, 6);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await secondsUntil(t, () => exo.playing);
    expect(exo.current.url, contains('/hd/'));
    await close(t);
  });

  testWidgets('up and down still change channels', (t) async {
    await open(t, [dead, tnt, hd]);
    await wait(t, 6);
    expect(shown(tile(hd)), isTrue);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await t.pump();
    expect(shown(tile(hd)), isFalse);
    await secondsUntil(t, () => exo.playing);
    expect(exo.current.url, contains('/tnt/'));
    await close(t);
  });

  testWidgets('Back puts the tiles away, the player stays', (t) async {
    await open(t, [dead, hd]);
    await wait(t, 6);
    await t.binding.handlePopRoute();
    await wait(t, 10);
    expect(shown(tile(hd)), isFalse);
    expect(find.byType(Player), findsOneWidget);
    // Now OK brings up the ordinary controls.
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await wait(t, 1);
    expect(exo.current.url, contains('/dead/'));
    await close(t);
  });

  testWidgets('says so when the others are dead as well', (t) async {
    await open(t, [dead, fhd]);
    await wait(t, 6);
    expect(find.textContaining('do not respond either'), findsOneWidget);
    await close(t);
  });

  testWidgets('a locked category is not offered', (t) async {
    await open(t, [
      dead,
      channel('НТВ HD', 'hd', group: 'locked'),
    ], pins: {'locked': '1234'});
    await wait(t, 8);
    expect(shown(tile(hd)), isFalse);
    await close(t);
  });

  group('automatic switching', () {
    testWidgets('is off by default', (t) async {
      await open(t, [dead, hd]);
      await wait(t, 30);
      expect(exo.current.url, contains('/dead/'));
      await close(t);
    });

    testWidgets('goes to the first one that works', (t) async {
      await open(t, [dead, channel('НТВ SD', 'dead-sd'), hd, uhd], auto: true);
      final took = await secondsUntil(t, () => exo.playing);
      printOnFailure('took $took s');
      expect(took, lessThanOrEqualTo(6));
      expect(exo.current.url, contains('/hd/'));
      await close(t);
    });

    testWidgets('never to a channel that is only similar', (t) async {
      await open(t, [dead, channel('НТВ +0 (Липецк)', 'lip')], auto: true);
      await wait(t, 20);
      expect(shown(find.text('НТВ +0 (Липецк)')), isTrue);
      expect(exo.current.url, contains('/dead/'));
      await close(t);
    });

    testWidgets('does not run in circles', (t) async {
      // The check finds them fine, yet neither plays.
      exo.stuckUrls.addAll(['/ntv/', '/hd/', '/uhd/']);
      await open(t, [ntv, hd, uhd], auto: true);
      await wait(t, 120);
      final urls = [for (final l in exo.loads) l.url];
      var switches = 0;
      for (var i = 1; i < urls.length; i++) {
        if (urls[i] != urls[i - 1]) switches++;
      }
      expect(switches, 2);
      await close(t);
    });

    testWidgets('leaves a slow but living line alone', (t) async {
      await open(t, [ntv, hd], auto: true);
      await wait(t, 20);
      exo.net = Net.slow;
      await wait(t, 30);
      expect(exo.loads.map((l) => l.url).toSet(), hasLength(1));
      await close(t);
    });

    testWidgets('waits out an outage of the whole line', (t) async {
      await open(t, [ntv, hd, rbc], auto: true);
      await wait(t, 20);
      exo.net = Net.refused;
      await wait(t, 60);
      exo.net = Net.up;
      expect(
        await secondsUntil(t, () => exo.playing),
        lessThanOrEqualTo(4),
      );
      await close(t);
    });
  });
}
