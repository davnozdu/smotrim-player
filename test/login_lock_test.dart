import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/db_factory.dart';
import 'package:open_tv/backend/portal_sync.dart';
import 'package:open_tv/backend/restore_service.dart';
import 'package:open_tv/backend/subscriber.dart';
import 'package:open_tv/l10n/strings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  final asked = <String>[];
  var now = DateTime(2026, 12, 27, 20);

  setUpAll(() {
    dir = Directory.systemTemp.createTempSync('login_lock');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
  });
  tearDownAll(() => dir.deleteSync(recursive: true));

  void servers(http.Response Function(Uri) answer) =>
      PortalSync.client = () => MockClient((r) async {
        asked.add(r.url.host);
        return answer(r.url);
      });
  // Only this PIN is right.
  http.Response real(Uri u) => u.queryParameters['pin'] == '111111'
      ? http.Response('#EXTM3U\n#EXTINF:-1,One\nhttp://a.example/1\n', 200)
      : http.Response('Access denied', 403);

  setUp(() async {
    final db = await DbFactory.db;
    await db.execute('DELETE FROM settings');
    await db.execute('DELETE FROM sources');
    asked.clear();
    servers(real);
  });
  tearDown(() => PortalSync.client = http.Client.new);

  // How the login ends: null when it worked.
  Future<RestoreException?> login(String pin) =>
      withClock(Clock(() => now), () async {
        try {
          await RestoreService.restore('11111111', pin);
          return null;
        } on RestoreException catch (e) {
          return e;
        }
      });

  test('four mistakes are forgiven', () async {
    for (var i = 0; i < 4; i++) {
      expect((await login('22222$i'))!.code, RestoreError.badCredentials);
    }
    expect(await login('111111'), isNull);
    // And forgotten.
    for (var i = 0; i < 4; i++) {
      expect((await login('22222$i'))!.code, RestoreError.badCredentials);
    }
  });

  test('one right login makes a subscriber for good', () async {
    Future<bool> isOne() async {
      final db = await DbFactory.db;
      await db.execute('DELETE FROM sources');
      return Subscriber.isOne();
    }

    await login('222222');
    expect(await isOne(), isFalse);
    await login('111111');
    expect(await isOne(), isTrue);
  });

  test('then one has to wait, longer every time', () async {
    for (var i = 0; i < 4; i++) {
      await login('22222$i');
    }
    for (final minutes in [1, 5, 15, 60, 60]) {
      final e = (await login('333333'))!;
      expect(
        (e.code, e.wait),
        (RestoreError.throttled, Duration(minutes: minutes)),
      );
      // Nothing is asked meanwhile, not even with the right PIN.
      asked.clear();
      now = now.add(Duration(minutes: minutes) - const Duration(seconds: 20));
      final again = (await login('111111'))!;
      expect(
        (again.code, again.wait),
        (RestoreError.throttled, const Duration(seconds: 20)),
      );
      expect(asked, isEmpty);
      now = now.add(const Duration(seconds: 21));
    }
    expect(await login('111111'), isNull);
  });

  test('a clock set back does not lock the door for ever', () async {
    for (var i = 0; i < 8; i++) {
      await login('22222$i');
      now = now.add(const Duration(minutes: 61));
    }
    await login('333333');
    now = now.subtract(const Duration(days: 400));
    final e = (await login('333333'))!;
    expect(e.wait! <= const Duration(hours: 1), isTrue);
    now = now.add(const Duration(minutes: 61));
    expect(await login('111111'), isNull);
  });

  test('only our own no counts as a mistake', () async {
    for (final r in [
      http.Response('<html>403 Forbidden</html>', 403),
      http.Response('Too many attempts. Try again later.', 429),
      http.Response('Server error', 500),
    ]) {
      servers((_) => r);
      for (var i = 0; i < 8; i++) {
        final e = (await login('111111'))!;
        expect(e.wait, isNull, reason: r.body);
        expect(
          e.code,
          r.statusCode == 429 ? RestoreError.throttled : RestoreError.server,
        );
      }
    }
    servers(real);
    expect(await login('111111'), isNull);
  });

  test('a 403 of the hosting is not a no: the mirror is asked', () async {
    servers(
      (u) => u.host.startsWith('tv.')
          ? http.Response('<html>403 Forbidden</html>', 403)
          : real(u),
    );
    expect(await login('111111'), isNull);
    expect(asked, ['tv.smotrim.cz', 'api.smotrim.cz']);
  });

  test('the wait is told in whole minutes', () {
    final s = S('en');
    String text(Duration? wait) =>
        restoreErrorText(s, RestoreException(RestoreError.throttled, wait));
    expect(text(null), s.restoreErrThrottled);
    expect(text(const Duration(minutes: 5)), contains(' 5 min'));
    expect(text(const Duration(seconds: 61)), contains(' 2 min'));
    expect(text(const Duration(seconds: 3)), contains(' 1 min'));
  });
}
