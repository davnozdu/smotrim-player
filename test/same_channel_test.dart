import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/same_channel.dart';
import 'package:open_tv/models/channel.dart';
import 'package:open_tv/models/media_type.dart';

// Names as the provider writes them.
const _names = [
  'Первый канал UHD', 'Первый канал', 'Первый канал HD', 'Первый канал HD orig',
  'Первый канал +0 (Тамбов)', 'Первый канал +4', 'Первый канал +4 (Томск)',
  'Первый музыкальный', 'Первый музыкальный BY', 'Пятый канал', //
  'НТВ', 'НТВ HD', 'НТВ UHD', 'НТВ +4', 'НТВ Хит', 'НТВ Мир', 'ННТВ HD',
  'Россия 1', 'Россия 1 HD', 'Россия 1 HD 50', 'Россия 1 FHD', 'Россия 24',
  'ТНТ', 'ТНТ HD', 'ТНТ4', 'ТНТ4 HD', 'ТНТ +4', //
  'Матч! Футбол 1', 'Матч! Футбол 1 HD 50 orig', 'Матч! Футбол 2 HD',
  '1+1 Україна HD UA', '1+1 Україна FHD UA', '2+2 HD UA',
  'כאן 11 HD IL', 'כאן 11 IL', 'ערוץ 11 IL', //
];

Channel _channel(String name, {String? group, String? url}) => Channel(
  name: name,
  group: group,
  url: url ?? 'http://h/$name',
  mediaType: MediaType.livestream,
  sourceId: 1,
  favorite: false,
);

final _all = [for (final n in _names) _channel(n)];

Future<List<String>> same(String name) async =>
    (await sameChannelStreams(_channel(name), _all))
        .where((s) => s.exact)
        .map((s) => s.channel.name)
        .toList();

void main() {
  test('the same channel in another quality, the lightest first', () async {
    expect(await same('НТВ HD'), ['НТВ', 'НТВ UHD']);
    expect(await same('Россия 1'), [
      'Россия 1 HD',
      'Россия 1 HD 50',
      'Россия 1 FHD',
    ]);
    expect(await same('Матч! Футбол 1'), ['Матч! Футбол 1 HD 50 orig']);
    expect(await same('1+1 Україна HD UA'), ['1+1 Україна FHD UA']);
    expect(await same('כאן 11 HD IL'), ['כאן 11 IL']);
  });

  test('other regions come after, other channels not at all', () async {
    final found = await sameChannelStreams(_channel('Первый канал'), _all);
    expect(
      [for (final s in found) (s.channel.name, s.exact)],
      [
        ('Первый канал HD', true),
        ('Первый канал HD orig', true),
        ('Первый канал UHD', true),
        ('Первый канал +0 (Тамбов)', false),
      ],
    );
  });

  test('a name that is almost the same is offered as such', () async {
    final found = await sameChannelStreams(_channel('Первый музыкальный'), _all);
    expect(found.single.channel.name, 'Первый музыкальный BY');
    expect(found.single.exact, isFalse);
  });

  test('a time shift, a number or a word makes another channel', () async {
    expect(await sameChannelStreams(_channel('НТВ Хит'), _all), isEmpty);
    expect(await sameChannelStreams(_channel('Россия 24'), _all), isEmpty);
    expect(await same('ТНТ4'), ['ТНТ4 HD']);
    expect(await same('ТНТ'), ['ТНТ HD']);
    expect(await same('НТВ +4'), isEmpty);
  });

  test('the same address twice, locked and adult ones are left out', () async {
    final all = [
      _channel('Shot TV HD', url: 'http://h/1'),
      _channel('Shot TV FHD', url: 'http://h/1'),
      _channel('Shot TV orig', group: 'взрослые'),
      _channel('Shot TV UHD', group: 'locked'),
    ];
    final found = await sameChannelStreams(
      _channel('Shot TV', group: 'кино'),
      all,
      allowed: (c) => c.group != 'locked',
    );
    expect(found.map((s) => s.channel.name), ['Shot TV HD']);
  });

  test('names that are no names', () async {
    for (final n in ['', '!!!', 'HD', '(HD)', '+4']) {
      await sameChannelStreams(_channel(n), [..._all, _channel(''), _channel('?')]);
    }
    expect(await same('!!!'), isEmpty);
  });
}
