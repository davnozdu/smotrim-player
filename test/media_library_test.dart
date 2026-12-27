import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/media_recent.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/media_library.dart';

import 'support/fake_exo.dart';

/// 70 films in pages of 30, one series, and a search.
Object answer(Map<String, dynamic> r) {
  Map<String, Object> film(int n) => {
    'type': 'stream',
    'title': 'Film $n',
    'fid': n,
    'url': 'http://v/$n/master.m3u8',
    'description': 'About film $n',
    'year': 2024,
    'request': {'cmd': 'flick', 'fid': n},
    'fhd': true,
    'rating_kp': 7.1,
    'rating_imdb': '6.8',
    'agelimit': 16,
  };
  // The provider ignores a filter inside a section's request: it has to come
  // alone, and then it covers the whole library.
  if (r['cmd'] == null && r['filter'] == 'on') {
    final from = r['offset'] as int? ?? 0;
    return {
      'items': [
        if (r['years'] != null) film(int.parse(r['years'] as String)),
        for (var n = 0; n < 30; n++)
          film(1000 + (r['genre'] as int? ?? 0) * 100 + from + n),
        if (from == 0)
          {
            'type': 'next',
            'request': {'offset': 30, 'limit': 0},
          },
      ],
    };
  }
  switch (r['cmd']) {
    case null:
      return {
        'controls': {
          'filters': [
            {
              'title': 'Год',
              'items': [
                for (final y in ['2025', '2024'])
                  {
                    'title': y,
                    'request': {'filter': 'on', 'years': y},
                  },
              ],
            },
            {
              'title': 'Жанр',
              'items': [
                for (final (i, g) in ['comedy', 'drama'].indexed)
                  {
                    'title': g,
                    'request': {'filter': 'on', 'genre': i + 1},
                  },
              ],
            },
          ],
        },
        'items': [
          for (final (i, t) in ['films', 'series'].indexed)
            {
              'type': 'category',
              'title': t,
              'request': {'cmd': 'flicks', 'fid': i + 1, 'offset': 0},
            },
        ],
      };
    case 'flicks' when r['fid'] == 1:
      final from = r['offset'] as int;
      return {
        'items': [
          for (var n = from; n < from + 30 && n < 70; n++) film(n),
          if (from + 30 < 70)
            {
              'type': 'next',
              'request': {'offset': from + 30},
            },
        ],
      };
    case 'flicks':
      return {
        'items': [
          {
            'type': 'multistream',
            'title': 'Season 1',
            'fid': 500,
            'request': {'cmd': 'flick', 'fid': 500},
          },
        ],
      };
    case 'flick' when r['fid'] != 500:
      return {
        ...film(r['fid'] as int),
        'url': 'http://v/fresh/master.m3u8',
        'variants': {'480': 'http://v/1', '1080': 'http://v/2', 'auto': ''},
        'audio': [
          for (final (i, a) in ['Russian', 'English'].indexed)
            {'index': i + 1, 'lang': 'x', 'name': a, 'url': 'http://v/$i'},
        ],
      };
    case 'flick':
      return {
        'items': [film(501), film(502)],
      };
    case 'search':
      return {'items': r['query'] == 'seven' ? [film(7)] : []};
  }
  return {'type': 'error', 'description': 'what?'};
}

void recents() {
  PortalItem item(int id) => PortalItem.fromJson({
    'type': id.isEven ? 'stream' : 'multistream',
    'title': 'T$id',
    'fid': id,
    'url': 'http://v/$id',
    'request': {'cmd': 'flick', 'fid': id},
    'year': 2020,
    'rating_imdb': 6.5,
    '4k': true,
  })!;

  test('what was watched comes first, once, and survives being stored', () {
    var list = <RecentItem>[];
    for (final id in [1, 2, 3, 1]) {
      list = MediaRecent.withNewest(
        list,
        RecentItem(item(id), at: 7, episode: id * 10, episodeTitle: 'E$id'),
      );
    }
    expect([for (final r in list) r.item.id], [1, 3, 2]);
    final back = MediaRecent.parse(
      jsonEncode([for (final r in list) r.toJson()]),
    );
    expect([for (final r in back) r.item.id], [1, 3, 2]);
    expect(back.first.item.kind, PortalKind.series);
    expect(back.first.item.request, {'cmd': 'flick', 'fid': 1});
    expect((back.first.at, back.first.episode), (7, 10));
    expect(back.first.episodeTitle, 'E1');
    expect(back.last.item.url, 'http://v/2');
    expect(back.last.item.imdb, 6.5);
    expect(back.last.item.uhd, isTrue);
  });

  test('a list of the version before is still read', () {
    final back = MediaRecent.parse(jsonEncode([item(4).toJson()]));
    expect(back.single.item.id, 4);
    expect(back.single.episode, isNull);
    expect(back.single.at, closeTo(epochNow(), 5));
  });
}

void main() {
  recents();
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = NoHttp(); // posters
  final asked = <Map<String, dynamic>>[];

  setUp(() {
    asked.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => throw PlatformException(code: 'no storage'),
        );
  });

  Future<void> open(
    WidgetTester t, {
    Object Function(Map<String, dynamic>) by = answer,
  }) async {
    t.view.physicalSize = const Size(1920, 1080);
    t.view.devicePixelRatio = 2;
    addTearDown(t.view.reset);
    final portal = MediaPortal.parse(
      'portal::[key:k]http://portal.example/',
      client: MockClient((r) async {
        final q = jsonDecode(r.body) as Map<String, dynamic>;
        asked.add(q);
        return http.Response.bytes(utf8.encode(jsonEncode(by(q))), 200);
      }),
    );
    await t.pumpWidget(MaterialApp(home: MediaLibrary(portal: portal)));
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 100));
  }

  testWidgets('shows the first category and loads further pages', (t) async {
    await open(t);
    expect(find.text('Films'), findsNWidgets(2)); // the screen and the chip
    expect(find.text('Film 0'), findsOneWidget);
    for (var i = 0; i < 12; i++) {
      await t.drag(find.byType(GridView), const Offset(0, -900));
      await t.pump(const Duration(milliseconds: 300));
      await t.pump(const Duration(milliseconds: 300));
    }
    expect(find.text('Film 69'), findsOneWidget);
    expect(
      [for (final q in asked.where((q) => q['cmd'] == 'flicks')) q['offset']],
      [0, 30, 60],
    );
  });

  testWidgets('the remote walks from the categories into the films', (t) async {
    await open(t);
    await t.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await t.pump(const Duration(milliseconds: 300));
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    expect(find.byType(MediaDetails), findsOneWidget);
    expect(find.text('Watch'), findsOneWidget);
    expect(find.textContaining('About film'), findsOneWidget);
  });

  testWidgets('a series lists its episodes', (t) async {
    await open(t);
    await t.tap(find.text('Series'));
    await t.pump(const Duration(milliseconds: 100));
    await t.pump(const Duration(milliseconds: 100));
    await t.tap(find.text('Season 1'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 500));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('Film 501'), findsOneWidget);
    expect(find.text('Film 502'), findsOneWidget);
  });

  Future<void> choose(WidgetTester t, String chip, String option) async {
    await t.tap(find.text(chip));
    await t.pump(const Duration(milliseconds: 300));
    await t.tap(find.text(option));
    for (var i = 0; i < 5; i++) {
      await t.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('a genre really narrows the list, page after page', (t) async {
    await open(t);
    await choose(t, 'Genre', 'Drama');
    expect(find.text('Film 1200'), findsOneWidget);
    expect(find.text('Film 0'), findsNothing);
    for (var i = 0; i < 8; i++) {
      await t.drag(find.byType(GridView), const Offset(0, -900));
      await t.pump(const Duration(milliseconds: 300));
      await t.pump(const Duration(milliseconds: 300));
    }
    expect(find.text('Film 1259'), findsOneWidget);
    for (final q in asked.where((q) => q['genre'] != null)) {
      expect(q, isNot(contains('cmd')));
      expect(q, isNot(contains('fid')));
    }
    // It covers the whole library, so no section is the current one; choosing
    // one ends the filter.
    await t.tap(find.text('Series'));
    await t.pump(const Duration(milliseconds: 200));
    await t.pump(const Duration(milliseconds: 200));
    expect(find.text('Season 1'), findsOneWidget);
    expect(find.text('Genre'), findsOneWidget);
  });

  testWidgets('a year goes together with a genre', (t) async {
    await open(t);
    await choose(t, 'Genre', 'Comedy');
    await choose(t, 'Year', '2025');
    expect(find.text('Film 2025'), findsOneWidget);
    expect(asked.last, containsPair('genre', 1));
    expect(asked.last, containsPair('years', '2025'));
    await choose(t, 'comedy', 'All');
    expect(asked.last, isNot(contains('genre')));
    expect(asked.last, containsPair('years', '2025'));
  });

  testWidgets('the film page tells what the provider knows', (t) async {
    await open(t);
    await t.tap(find.text('Film 0'));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
    final facts = t.widget<Text>(find.textContaining('IMDb')).data!;
    expect(facts, contains('2024'));
    expect(facts, contains('7.1'));
    expect(facts, contains('IMDb 6.8'));
    expect(facts, contains('16+'));
    expect(facts, contains('1080p'));
    expect(find.textContaining('Russian, English'), findsOneWidget);
  });

  testWidgets('the film page opens without that knowledge too', (t) async {
    await open(
      t,
      by: (r) => r['cmd'] == 'flick'
          ? {'type': 'error', 'description': 'no'}
          : answer(r),
    );
    await t.tap(find.text('Film 0'));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
    expect(find.text('Watch'), findsOneWidget);
    expect(find.textContaining('Audio'), findsNothing);
  });

  testWidgets('search', (t) async {
    await open(t);
    await t.tap(find.text('Search'));
    await t.pump(const Duration(milliseconds: 300));
    await t.enterText(find.byType(TextField), 'seven');
    await t.testTextInput.receiveAction(TextInputAction.search);
    await t.pump(const Duration(milliseconds: 500));
    await t.pump(const Duration(milliseconds: 100));
    expect(find.text('Film 7'), findsOneWidget);
    expect(find.text('Film 0'), findsNothing);
  });

  testWidgets('a refused key says so', (t) async {
    await open(
      t,
      by: (_) => {'type': 'error', 'description': 'subscription required'},
    );
    expect(find.textContaining('not available for your'), findsOneWidget);
    expect(find.text('Try again'), findsOneWidget);
  });
}
