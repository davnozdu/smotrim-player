@Timeout(Duration(seconds: 20))
library;

import 'dart:async';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/db_factory.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/portal_sync.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/backend/subscriber.dart';
import 'package:open_tv/main.dart';
import 'package:open_tv/media_library.dart';
import 'package:open_tv/models/settings.dart';
import 'package:open_tv/offer.dart';
import 'package:open_tv/restore_login.dart';
import 'package:open_tv/tv_home.dart';
import 'package:qr_flutter/qr_flutter.dart';

import 'support/fake_exo.dart';

// Our own service, offered to those who watch somebody else's playlist. A
// subscriber never sees any of it.

const ours = 'https://tv.smotrim.cz/playlist.php?id=12345678&pin=123456';
const backup = 'https://api.smotrim.cz/sub.php?id=12345678&pin=123456';
const foreign = 'http://iptv.example/list.m3u8';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;

  setUpAll(() async {
    HttpOverrides.global = NoHttp();
    dir = await Directory.systemTemp.createTemp('smotrim-test');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => dir.path,
        );
    await DbFactory.db;
  });
  tearDownAll(() async {
    unawaited(DbFactory.db.then((db) => db.close()));
    await dir.delete(recursive: true);
  });

  Future<void> playlists(List<String?> urls, {bool enabled = true}) async {
    final db = await DbFactory.db;
    await db.execute('DELETE FROM sources');
    await db.execute('DELETE FROM settings');
    for (final (i, url) in urls.indexed) {
      await db.execute(
        'INSERT INTO sources (name, source_type, url, enabled) '
        'VALUES (?, 1, ?, ?)',
        ['List $i', url, enabled ? 1 : 0],
      );
    }
  }

  const denied = 'Access denied';
  final asked = <String>[];
  // What our servers say to whoever asks, by host.
  void servers(http.Response Function(Uri) answer) {
    asked.clear();
    PortalSync.client = () => MockClient((r) async {
      asked.add(r.url.host);
      return answer(r.url);
    });
  }

  http.Response yes(Uri _) => http.Response('#EXTM3U\n#EXTINF:-1,x\n', 200);
  http.Response no(Uri _) => http.Response(denied, 403);
  http.Response dead(Uri _) => throw const SocketException('no line');

  final day = DateTime(2026, 12, 27, 20);
  Future<T> after<T>(int days, Future<T> Function() f) =>
      withClock(Clock.fixed(day.add(Duration(days: days))), f);

  group('who sees the offer', () {
    test('nobody on the first start', () async {
      await playlists([]);
      expect(await Subscriber.status(), Subscription.unknown);
      expect(await Subscriber.seesOffers(), isFalse);
    });

    test('whoever brought only their own playlist', () async {
      for (final urls in [
        [foreign],
        [null], // from a file
        ['/storage/list.m3u', foreign],
        ['http://smotrim.cz.example/playlist.php?id=1&pin=2'],
        ['https://tv.smotrim.cz.example/playlist.php?id=1&pin=2'],
        ['http://example/?next=https://tv.smotrim.cz/playlist.php'],
        ['not an address at all %%'],
      ]) {
        await playlists(urls);
        expect(await Subscriber.status(), Subscription.none, reason: '$urls');
        expect(await Subscriber.seesOffers(), isTrue, reason: '$urls');
      }
    });

    test('never a subscriber', () async {
      for (final urls in [
        [ours],
        [backup],
        [foreign, ours], // with a playlist of their own besides
        [ours, null, foreign],
      ]) {
        for (final enabled in [true, false]) {
          await playlists(urls, enabled: enabled);
          expect(await Subscriber.status(), Subscription.active);
          expect(await Subscriber.seesOffers(), isFalse, reason: '$urls');
        }
      }
    });

    test('nobody when it cannot be told', () async {
      final db = await DbFactory.db;
      await db.execute('ALTER TABLE sources RENAME TO gone');
      expect(await Subscriber.seesOffers(), isFalse);
      expect(await Subscriber.status(), Subscription.active);
      await db.execute('ALTER TABLE gone RENAME TO sources');
    });
  });

  group('the pass', () {
    tearDown(() => PortalSync.client = http.Client.new);

    test('lasts thirty days without a word from our server', () async {
      await playlists([ours]);
      servers(yes);
      await after(0, PortalSync.refresh);
      servers(dead);
      await after(29, PortalSync.refresh);
      expect(await after(29, Subscriber.status), Subscription.active);
      await after(31, PortalSync.refresh);
      expect(await after(31, Subscriber.status), Subscription.lapsed);
      expect(await after(31, Subscriber.seesOffers), isTrue);
    });

    test('is renewed by every answer', () async {
      await playlists([ours]);
      servers(yes);
      for (final d in [0, 25, 50, 75]) {
        await after(d, PortalSync.refresh);
      }
      expect(await after(100, Subscriber.status), Subscription.active);
    });

    test('is taken away the moment our server says no', () async {
      await playlists([ours, foreign]);
      servers(yes);
      await after(0, PortalSync.refresh);
      await Sql.setSetting(
        MediaPortal.settingKey,
        'portal::[key:abc]http://p.example/',
      );
      servers(no);
      await after(1, PortalSync.refresh);
      expect(await after(1, Subscriber.status), Subscription.lapsed);
      expect(await after(1, Subscriber.seesOffers), isTrue);
      expect(await MediaPortal.saved(), isNull); // the library goes with it
      expect(asked, hasLength(1)); // a no is a no, the mirror isn't asked
      // Paid for again.
      servers(yes);
      await after(2, PortalSync.refresh);
      expect(await after(2, Subscriber.status), Subscription.active);
    });

    test('a dead server is not a no: the mirror answers for it', () async {
      await playlists([ours]);
      servers((u) => u.host.startsWith('tv.') ? dead(u) : yes(u));
      await after(0, PortalSync.refresh);
      expect(asked, ['tv.smotrim.cz', 'api.smotrim.cz']);
      expect(await after(29, Subscriber.status), Subscription.active);
    });

    test(
      'those who logged in before this version get time to prove it',
      () async {
        await playlists([ours]);
        expect(await after(0, Subscriber.status), Subscription.active);
        expect(await after(29, Subscriber.status), Subscription.active);
        expect(await after(31, Subscriber.status), Subscription.lapsed);
      },
    );

    test('a made-up ID does not last', () async {
      await playlists(['https://tv.smotrim.cz/playlist.php?id=1&pin=1']);
      servers((_) => http.Response('Invalid id or pin', 400));
      await PortalSync.refresh();
      expect(await Subscriber.status(), Subscription.lapsed);
    });

    test('of two logins one is enough', () async {
      await playlists([ours, backup.replaceAll('12345678', '87654321')]);
      servers((u) => u.query.contains('87654321') ? yes(u) : no(u));
      await PortalSync.refresh();
      expect(await Subscriber.status(), Subscription.active);
    });

    test('at the start a lapsed one is asked about first', () async {
      await playlists([ours]);
      servers(no);
      await PortalSync.refresh();
      servers(yes); // paid meanwhile: no offer after that
      expect(await PortalSync.offerAtStart(), isFalse);
      servers(no);
      await PortalSync.refresh();
      expect(await PortalSync.offerAtStart(), isTrue);
      // A valid pass doesn't hold up the start.
      servers(yes);
      await PortalSync.refresh();
      asked.clear();
      expect(await PortalSync.offerAtStart(), isFalse);
      expect(asked, isEmpty);
    });
  });

  group('put off', () {
    Future<bool> seesAfter(Duration time) =>
        withClock(Clock.fixed(day.add(time)), Subscriber.seesOffers);

    test('for three days, and again after that', () async {
      await playlists([foreign]);
      await withClock(Clock.fixed(day), Subscriber.remindLater);
      expect(await seesAfter(const Duration(minutes: 5)), isFalse);
      expect(await seesAfter(const Duration(days: 2, hours: 23)), isFalse);
      expect(await seesAfter(const Duration(days: 3, minutes: 1)), isTrue);
      await withClock(
        Clock.fixed(day.add(const Duration(days: 4))),
        Subscriber.remindLater,
      );
      expect(await seesAfter(const Duration(days: 6)), isFalse);
      expect(await seesAfter(const Duration(days: 8)), isTrue);
    });
  });

  void screen(WidgetTester t, [Size size = const Size(1920, 1080)]) {
    t.view.physicalSize = size;
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
  }

  Widget app({required bool offer, bool skipSetup = true}) => MyApp(
    skipSetup: skipSetup,
    offer: offer,
    settings: Settings(),
    hasTouchScreen: false,
    isTV: true,
  );

  group('at the start', () {
    testWidgets('three seconds, whatever is pressed', (t) async {
      screen(t);
      await t.pumpWidget(app(offer: true));
      expect(find.byType(OfferPanel), findsOneWidget);
      expect(find.textContaining('smotrim.cz'), findsWidgets);
      expect(find.byType(TvHome), findsNothing);
      for (var i = 0; i < 14; i++) {
        await t.pump(const Duration(milliseconds: 200));
        for (final k in [
          LogicalKeyboardKey.escape,
          LogicalKeyboardKey.arrowDown,
        ]) {
          await t.sendKeyEvent(k);
        }
        await t.binding.handlePopRoute();
        await t.tapAt(const Offset(400, 300));
        await t.pump();
        expect(find.byType(OfferPanel), findsOneWidget, reason: '$i');
      }
      await t.pump(const Duration(milliseconds: 300));
      await t.pump();
      expect(find.byType(OfferPanel), findsNothing);
      expect(find.byType(TvHome), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 30));
    });

    testWidgets('OK puts it off for three days', (t) async {
      screen(t);
      await t.runAsync(() => playlists([foreign]));
      expect(await t.runAsync(Subscriber.seesOffers), isTrue);
      await t.pumpWidget(app(offer: true));
      await t.pump(const Duration(milliseconds: 500));
      expect(find.text("I'll subscribe, remind me in 3 days"), findsOneWidget);
      // The focus is there already.
      await t.sendKeyEvent(LogicalKeyboardKey.select);
      await t.pump();
      expect(find.text('Fine, see you in 3 days'), findsOneWidget);
      // It stays its three seconds.
      await t.pump(const Duration(seconds: 2));
      expect(find.byType(OfferPanel), findsOneWidget);
      await t.pump(const Duration(milliseconds: 700));
      await t.pump();
      expect(find.byType(TvHome), findsOneWidget);
      for (var i = 0; i < 10; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 5)));
        await t.pump();
      }
      expect(await t.runAsync(Subscriber.seesOffers), isFalse);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 30));
    });

    testWidgets('a subscriber goes straight to the menu', (t) async {
      screen(t);
      await t.pumpWidget(app(offer: false));
      expect(find.byType(OfferPanel), findsNothing);
      expect(find.byType(TvHome), findsOneWidget);
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 30));
    });

    testWidgets('fits a phone, upright and on its side', (t) async {
      for (final size in [const Size(720, 1280), const Size(1280, 720)]) {
        screen(t, size);
        await t.pumpWidget(
          const MaterialApp(home: Scaffold(body: OfferPanel())),
        );
        await t.pump();
        expect(t.takeException(), isNull, reason: '$size');
        // In three seconds nobody scrolls: the address is there at once.
        final visible = Offset.zero & (size / 2);
        final address = t.getRect(find.text('smotrim.cz'));
        expect(visible.contains(address.topLeft), isTrue, reason: '$address');
        expect(visible.contains(address.bottomRight), isTrue);
        // A phone cannot scan its own screen.
        expect(
          find.byType(QrImageView),
          size.width > size.height ? findsOneWidget : findsNothing,
        );
      }
    });
  });

  group('the library without a key', () {
    Future<void> open(WidgetTester t, List<String?> urls) async {
      screen(t);
      await t.runAsync(() => playlists(urls));
      await t.pumpWidget(const MaterialApp(home: MediaLibrary()));
      for (var i = 0; i < 30; i++) {
        await t.runAsync(() => Future.delayed(const Duration(milliseconds: 5)));
        await t.pump(const Duration(milliseconds: 250));
      }
    }

    testWidgets('tells a stranger where to subscribe', (t) async {
      await open(t, [foreign]);
      expect(find.byType(OfferPanel), findsOneWidget);
      expect(find.textContaining('smotrim.cz'), findsWidgets);
      expect(find.textContaining('dealer'), findsNothing);
      // It stays, and leads on: to the payment, or to the login.
      await t.pump(const Duration(seconds: 10));
      expect(find.byType(OfferPanel), findsOneWidget);
      await t.tap(find.text('I have an ID and PIN'));
      await t.pump();
      await t.pump(const Duration(seconds: 1));
      expect(find.byType(RestoreLoginPage), findsOneWidget);
    });

    testWidgets('offers renewal when the subscription is over', (t) async {
      PortalSync.client = () => MockClient((_) async => no(Uri()));
      addTearDown(() => PortalSync.client = http.Client.new);
      await open(t, [ours]);
      expect(find.byType(OfferPanel), findsOneWidget);
      expect(
        find.text('Your Smotrim.cz subscription is not active'),
        findsOneWidget,
      );
      expect(find.text('Renew subscription'), findsOneWidget);
      expect(find.text('Become a subscriber'), findsNothing);
    });

    testWidgets('sends a subscriber to the dealer', (t) async {
      PortalSync.client = () => MockClient((_) async => yes(Uri()));
      addTearDown(() => PortalSync.client = http.Client.new);
      await open(t, [ours, foreign]);
      expect(find.byType(OfferPanel), findsNothing);
      expect(find.textContaining('dealer'), findsOneWidget);
    });
  });
}
