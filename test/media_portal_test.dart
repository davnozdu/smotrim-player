import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/media_portal.dart';

const line = 'portal::[key:abc-123]http://portal.example/api/v1/';

MediaPortal portal(Object? Function(Map<String, dynamic> request) answer) =>
    MediaPortal.parse(
      line,
      client: MockClient((r) async {
        final a = answer(jsonDecode(r.body) as Map<String, dynamic>);
        if (a is int) return http.Response('', a);
        return http.Response.bytes(utf8.encode(jsonEncode(a)), 200);
      }),
    )!;

void main() {
  group('the line from the provider', () {
    test('is understood', () {
      final p = MediaPortal.parse('  $line \n')!;
      expect(p.key, 'abc-123');
      expect(p.address.toString(), 'http://portal.example/api/v1/');
    });
    test('works without the prefix', () {
      expect(MediaPortal.parse(line.substring(8))?.key, 'abc-123');
    });
    test('anything else is refused', () {
      for (final bad in [
        null,
        '',
        'abc-123',
        'http://portal.example/list.m3u8',
        'portal::[key:]http://portal.example/',
        'portal::[key:abc]ftp://portal.example/',
      ]) {
        expect(MediaPortal.parse(bad), isNull, reason: '$bad');
      }
    });
  });

  test('films and series are read, the rest is skipped', () async {
    final page = await portal(
      (_) => {
        'type': 'category',
        'items': [
          {
            'type': 'stream',
            'title': 'Фильм',
            'fid': 7,
            'url': 'http://v/master.m3u8',
            'img': 'http://p/7.jpg',
            'year': '2024',
            'duration': 90,
            'rating_kp': 7.5,
            '4k': true,
          },
          {
            'type': 'multistream',
            'title': 'Сериал',
            'request': {'cmd': 'flick', 'fid': 8},
          },
          {'type': 'stream', 'title': 'без адреса'},
          {'type': 'banner'},
          'мусор',
        ],
      },
    ).open(const {'cmd': 'flicks'});
    expect([for (final i in page.items) i.title], ['Фильм', 'Сериал']);
    final film = page.items.first;
    expect(film.kind, PortalKind.film);
    expect((film.year, film.minutes, film.rating), (2024, 90, 7.5));
    expect(film.uhd, isTrue);
    expect(page.items.last.kind, PortalKind.series);
    expect(page.next, isNull);
  });

  test('the next page is the same request, further on', () async {
    final asked = <Map<String, dynamic>>[];
    final p = portal((r) {
      asked.add(r);
      return {
        'items': [
          {
            'type': 'next',
            'request': {'offset': 30, 'limit': 0},
          },
        ],
      };
    });
    final first = await p.open({'cmd': 'flicks', 'fid': 1, 'offset': 0});
    expect(first.items, isEmpty);
    await p.open(first.next!);
    expect(asked.last, {
      'key': 'abc-123',
      'cmd': 'flicks',
      'fid': 1,
      'offset': 30,
      'limit': 0,
    });
  });

  test('genres come with the menu', () async {
    final page = await portal(
      (_) => {
        'items': [],
        'controls': {
          'filters': [
            {
              'title': 'Год',
              'items': [
                {
                  'title': '2024',
                  'request': {'filter': 'on', 'years': '2024'},
                },
              ],
            },
            {
              'title': 'Жанр',
              'items': [
                {
                  'title': 'драмы',
                  'request': {'filter': 'on', 'genre': 4},
                },
              ],
            },
          ],
        },
      },
    ).menu();
    expect(page.genres.single.title, 'драмы');
    expect(page.genres.single.request, {'filter': 'on', 'genre': 4});
  });

  test('a refused key is reported at once, a hiccup is retried', () async {
    var calls = 0;
    await expectLater(
      portal((_) {
        calls++;
        return {'type': 'error', 'description': 'subscription required'};
      }).menu(),
      throwsA(
        isA<PortalException>().having((e) => e.refused, 'refused', isTrue),
      ),
    );
    expect(calls, 1);

    calls = 0;
    final page = await portal((_) => ++calls == 1 ? 502 : {'items': []}).menu();
    expect(page.items, isEmpty);
    expect(calls, 2);
  });
}
