// ignore: implementation_imports
import 'dart:io';

// ignore: implementation_imports
import 'package:better_player_plus/src/video_player/video_player_platform_interface.dart'
    show VideoPlayerPlatform;
import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/archive_status.dart';
import 'package:open_tv/models/channel.dart';
import 'package:visibility_detector/visibility_detector.dart';

import 'player_recovery_test.dart' show channel, close, exo, openPlayer, wait;
import 'support/fake_exo.dart';

// Opening a recording when the provider answers something else than a recording,
// and keeping within its limit of two streams.

/// Ten-second segments from the first boundary after `utc`, as the provider
/// lists them.
http.Response recording(Uri url) {
  final utc = int.parse(url.queryParameters['utc']!);
  final first = (utc ~/ 10 + 1) * 10;
  return http.Response(
    '#EXTM3U\n${[for (var i = 0; i < 6; i++) '#EXTINF:10.0,\n/arch/${(first + i * 10) * 1000}.ts\n'].join()}',
    200,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = NoHttp();
  IOOverrides.global = FakeLine(exo);
  VideoPlayerPlatform.instance = exo;
  final asked = <Uri>[];

  setUp(() {
    VisibilityDetectorController.instance.updateInterval = Duration.zero;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => throw PlatformException(code: 'no storage'),
        );
    exo.reset();
    asked.clear();
    ArchiveStatus.invalidate();
  });

  Future<Channel> open(
    WidgetTester t,
    http.Response Function(int n, Uri url) answer, {
    Duration? ago = const Duration(hours: 3),
  }) async {
    final ch = channel(1, catchupDays: 7);
    await http.runWithClient(
      () => openPlayer(t, [
        ch,
        channel(2, catchupDays: 7),
      ], ago == null ? null : clock.now().subtract(ago)),
      () => MockClient((r) async {
        asked.add(r.url);
        return answer(asked.length, r.url);
      }),
    );
    return ch;
  }

  bool archive(String url) => url.contains('utc=');

  testWidgets('a recording plays, and that is remembered', (t) async {
    final ch = await open(t, (_, u) => recording(u));
    await wait(t, 5);
    expect(exo.playing, isTrue);
    expect(archive(exo.current.url!), isTrue);
    expect(ArchiveStatus.cached(ch), isTrue);
    expect(asked, hasLength(1));
    await close(t);
  });

  for (final status in [502, 404]) {
    testWidgets('$status for good: live within 5 s, and says why', (t) async {
      final ch = await open(t, (_, u) => http.Response('', status));
      await wait(t, 4.5);
      expect(find.textContaining('did not open'), findsOneWidget);
      expect(exo.playing, isTrue);
      expect(archive(exo.current.url!), isFalse);
      expect(exo.loads, hasLength(1), reason: 'no endless reconnecting');
      expect(ArchiveStatus.isKnownNoArchive(ch), isTrue);
      await close(t);
    });
  }

  testWidgets('nothing recorded at that hour: live too', (t) async {
    await open(t, (_, u) => http.Response('#EXTM3U\n', 200));
    await wait(t, 4.5);
    expect(archive(exo.current.url!), isFalse);
    expect(exo.playing, isTrue);
    await close(t);
  });

  testWidgets('an overloaded server is asked again', (t) async {
    await open(
      t,
      (n, u) => n < 3 ? http.Response('', 502) : recording(u),
    );
    await wait(t, 5);
    expect(archive(exo.current.url!), isTrue);
    expect(exo.playing, isTrue);
    await close(t);
  });

  testWidgets('too many streams is not taken for "no archive"', (t) async {
    final ch = await open(t, (_, u) => http.Response('', 403));
    await wait(t, 5);
    expect(ArchiveStatus.cached(ch), isNull);
    await close(t);
  });

  testWidgets('a recording under way survives a server hiccup', (t) async {
    var down = false;
    await open(t, (_, u) => down ? http.Response('', 502) : recording(u));
    await wait(t, 20);
    down = true;
    exo.net = Net.refused;
    await wait(t, 22);
    exo.net = Net.up;
    down = false;
    await wait(t, 8);
    expect(archive(exo.current.url!), isTrue);
    expect(exo.playing, isTrue);
    await close(t);
  });

  testWidgets('watching live asks for nothing else', (t) async {
    await open(t, (_, u) => recording(u), ago: null);
    await wait(t, 30);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown); // the next channel
    await wait(t, 30);
    expect(exo.playing, isTrue);
    expect(asked.where((u) => u.query.contains('utc=')), isEmpty);
    await close(t);
  });
}
