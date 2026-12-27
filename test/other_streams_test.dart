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
  });

  testWidgets('offered after 3 s, the lightest first', (t) async {
    await open(t, [dead, tnt, uhd, fhd, hd]);
    final took = await secondsUntil(t, () => shown(tile(hd)));
    expect(took, inInclusiveRange(3, 4));
    expect(shown(tile(tnt)), isFalse);
    double left(Channel c) => t.getTopLeft(tile(c)).dx;
    expect(left(hd), lessThan(left(fhd)));
    expect(left(fhd), lessThan(left(uhd)));
    await close(t);
  });

  // The provider allows two streams at a time and complains about the third.
  testWidgets('the offered streams are never contacted', (t) async {
    await open(t, [dead, hd, fhd, uhd]);
    await wait(t, 120);
    expect(shown(tile(hd)), isTrue);
    expect(exo.loads.map((l) => l.url).toSet(), {dead.url});
    await close(t);
  });

  testWidgets('a slow first start offers the lightest one', (t) async {
    exo.net = Net.slow;
    await open(t, [hd, uhd, ntv]);
    final took = await secondsUntil(t, () => shown(tile(ntv)));
    expect(took, inInclusiveRange(3, 4));
    expect(find.textContaining('slow internet'), findsOneWidget);
    await wait(t, 1);
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump(const Duration(milliseconds: 100));
    expect(exo.current.url, contains('/ntv/'));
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

  testWidgets('without a connection it says so', (t) async {
    await open(t, [ntv, hd]);
    await wait(t, 20);
    exo.net = Net.refused;
    await secondsUntil(t, () => shown(tile(hd)));
    await wait(t, 5);
    expect(find.textContaining('No connection to the server'), findsOneWidget);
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

    testWidgets('never to a channel that is only similar', (t) async {
      await open(t, [dead, channel('НТВ +0 (Липецк)', 'lip')], auto: true);
      await wait(t, 20);
      expect(shown(find.text('НТВ +0 (Липецк)')), isTrue);
      expect(exo.current.url, contains('/dead/'));
      await close(t);
    });

    testWidgets('tries each once and does not run in circles', (t) async {
      exo.stuckUrls.addAll(['/ntv/', '/hd/', '/uhd/']);
      await open(t, [ntv, hd, uhd], auto: true);
      await wait(t, 180);
      final switched = [
        for (final (i, l) in exo.loads.indexed)
          if (i > 0 && l.url != exo.loads[i - 1].url) l.at,
      ];
      expect(switched, hasLength(2));
      expect(
        switched[1].difference(switched[0]),
        greaterThanOrEqualTo(const Duration(seconds: 2)),
      );
      await close(t);
    });

    testWidgets('starts with the lightest, whatever the order', (t) async {
      await open(t, [dead, uhd, fhd, hd], auto: true);
      final took = await secondsUntil(t, () => exo.playing);
      printOnFailure('took $took s');
      expect(took, lessThanOrEqualTo(5));
      expect(exo.current.url, contains('/hd/'));
      expect(exo.loads.map((l) => l.url).toSet(), hasLength(2));
      await close(t);
    });

    testWidgets('goes to a lighter stream on a slow line', (t) async {
      exo.net = Net.slow;
      await open(t, [uhd, hd, ntv], auto: true);
      await secondsUntil(t, () => exo.current.url!.contains('/ntv/'));
      expect(exo.current.url, contains('/ntv/'));
      final loads = exo.loads.length;
      await wait(t, 60); // and stays there
      expect(exo.loads.skip(loads).map((l) => l.url).toSet().length, lessThan(2));
      expect(exo.current.url, contains('/ntv/'));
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
      expect(exo.loads.map((l) => l.url).toSet(), {ntv.url});
      await close(t);
    });
  });
}
