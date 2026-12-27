import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/media_portal.dart';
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
  };
  switch (r['cmd']) {
    case null:
      return {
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
    case 'flick':
      return {
        'items': [film(501), film(502)],
      };
    case 'search':
      return {'items': r['query'] == 'seven' ? [film(7)] : []};
  }
  return {'type': 'error', 'description': 'what?'};
}

void main() {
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
        return http.Response(jsonEncode(by(q)), 200);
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

  testWidgets('a refused key says so and offers to enter another', (t) async {
    await open(
      t,
      by: (_) => {'type': 'error', 'description': 'subscription required'},
    );
    expect(find.textContaining('did not accept the key'), findsOneWidget);
    expect(find.text('Enter the library key'), findsOneWidget);
  });
}
