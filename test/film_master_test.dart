import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/film_master.dart';

// A film in a chosen quality: the provider's playlist with the other qualities
// taken out, and every audio track and subtitle left in.

const master = '''
#EXTM3U

#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="Русский",LANGUAGE="ru",AUTOSELECT=YES,DEFAULT=YES,CHANNELS="6",URI="index-f1-a1.m3u8"
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio0",NAME="Английский",LANGUAGE="en",AUTOSELECT=NO,DEFAULT=NO,CHANNELS="6",URI="/other/a2.m3u8?x=1"

#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=1577030,RESOLUTION=854x480,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="audio0"
index-f1-v1-a1.m3u8
#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=2862892,RESOLUTION=1280x536,CODECS="avc1.4d401f,mp4a.40.2",AUDIO="audio0"
index-f2-v1-a1.m3u8
#EXT-X-STREAM-INF:PROGRAM-ID=1,BANDWIDTH=5415917,RESOLUTION=1920x804,CODECS="avc1.4d4028,mp4a.40.2",AUDIO="audio0"
index-f3-v1-a1.m3u8
''';
final address = Uri.parse('http://host/vod/7/master.m3u8?token=t');

void main() {
  test('names the qualities as people know them, wide films included', () {
    expect(FilmMaster.parse(master, address)!.qualities, [1080, 720, 480]);
    expect(linesOf(3840, 1600), 2160);
    expect(linesOf(1440, 1080), 1080);
    expect(linesOf(0, 0), 0);
  });

  test('keeps one quality and all of the audio, with full addresses', () {
    final text = FilmMaster.parse(master, address)!.only(720);
    expect(text, startsWith('#EXTM3U'));
    expect(
      LineSplitter.split(text).where((l) => l.isNotEmpty && l[0] != '#'),
      ['http://host/vod/7/index-f2-v1-a1.m3u8'],
    );
    expect('#EXT-X-STREAM-INF'.allMatches(text), hasLength(1));
    expect(text, contains('NAME="Русский"'));
    expect(text, contains('URI="http://host/vod/7/index-f1-a1.m3u8"'));
    expect(text, contains('URI="http://host/other/a2.m3u8?x=1"'));
    expect(text, contains('BANDWIDTH=2862892'));
  });

  test('a quality the film does not have becomes the next one down', () {
    final film = FilmMaster.parse(master, address)!;
    expect(film.nearest(2160), 1080);
    expect(film.nearest(720), 720);
    expect(film.nearest(600), 480);
    expect(film.nearest(360), 480);
  });

  test('is not made up from something else', () {
    expect(FilmMaster.parse('<html>', address), isNull);
    expect(
      FilmMaster.parse('#EXTM3U\n#EXTINF:10,\nchunk-1.ts\n', address),
      isNull,
    );
    // Variables would be lost on the way; such a playlist is left alone.
    expect(
      FilmMaster.parse('$master#EXT-X-DEFINE:NAME="a",VALUE="b"\n', address),
      isNull,
    );
  });

  test('hands the playlist out on this device only while it is wanted', () async {
    final host = MasterHost();
    final first = Uri.parse(await host.serve('#EXTM3U\none'));
    expect(first.host, '127.0.0.1');
    expect(first.path, endsWith('.m3u8'));
    Future<(int, String)> get(Uri u) async {
      final client = HttpClient();
      try {
        final r = await (await client.getUrl(u)).close();
        return (r.statusCode, await utf8.decodeStream(r));
      } finally {
        client.close(force: true);
      }
    }

    expect(await get(first), (200, '#EXTM3U\none'));
    expect((await get(first.replace(path: '/master.m3u8'))).$1, 404);
    final second = Uri.parse(await host.serve('#EXTM3U\ntwo'));
    expect(await get(second), (200, '#EXTM3U\ntwo'));
    expect((await get(first)).$1, 404);
    host.close();
    await expectLater(get(second), throwsA(isA<SocketException>()));
  });
}
