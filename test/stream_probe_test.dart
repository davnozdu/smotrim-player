import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:open_tv/backend/stream_probe.dart';

const master = '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\ntracks/mono.m3u8?t=1\n';
const media =
    '#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\na.ts\n#EXTINF:10,\nb.ts\n';

void main() {
  final asked = <String>[];
  setUp(asked.clear);

  http.Client server(Map<String, http.StreamedResponse Function()> pages) =>
      MockClient.streaming((req, _) async {
        asked.add(req.url.path);
        return pages[req.url.path]?.call() ??
            http.StreamedResponse(const Stream.empty(), 404);
      });
  http.StreamedResponse Function() text(String s, [int status = 200]) =>
      () => http.StreamedResponse(Stream.value(utf8.encode(s)), status);
  http.StreamedResponse video() =>
      http.StreamedResponse(Stream.value(List.filled(1316, 0x47)), 200);

  Future<bool> check(Map<String, http.StreamedResponse Function()> pages) =>
      streamAlive(
        'http://h/ch/index.m3u8',
        client: server(pages),
        limit: const Duration(milliseconds: 300),
      );

  test('follows the playlists to the newest segment', () async {
    expect(
      await check({
        '/ch/index.m3u8': text(master),
        '/ch/tracks/mono.m3u8': text(media),
        '/ch/tracks/b.ts': video,
      }),
      isTrue,
    );
    expect(asked, ['/ch/index.m3u8', '/ch/tracks/mono.m3u8', '/ch/tracks/b.ts']);
  });

  test('a segment is not downloaded to the end', () async {
    var sent = 0;
    Stream<List<int>> long() async* {
      for (var i = 0; i < 1000; i++) {
        sent++;
        yield List.filled(1316, 0x47);
      }
    }

    expect(
      await check({
        '/ch/index.m3u8': text(media),
        '/ch/b.ts': () => http.StreamedResponse(long(), 200),
      }),
      isTrue,
    );
    expect(sent, lessThan(5));
  });

  test('a playlist without video is not a live stream', () async {
    final silent = StreamController<List<int>>();
    addTearDown(silent.close);
    final cases = {
      'no such channel': {'/ch/index.m3u8': text('', 404)},
      'off the air': {'/ch/index.m3u8': text('#EXTM3U\n#EXT-X-ENDLIST\n')},
      'segment missing': {'/ch/index.m3u8': text(media)},
      'segment empty': {'/ch/index.m3u8': text(media), '/ch/b.ts': text('')},
      'segment never comes': {
        '/ch/index.m3u8': text(media),
        '/ch/b.ts': () => http.StreamedResponse(silent.stream, 200),
      },
      'a page instead': {
        '/ch/index.m3u8': () => http.StreamedResponse(
          Stream.value(utf8.encode('<html>subscription expired</html>')),
          200,
          headers: {'content-type': 'text/html'},
        ),
      },
      'goes round in circles': {'/ch/index.m3u8': text('#EXTM3U\nindex.m3u8\n')},
    };
    for (final MapEntry(key: name, value: pages) in cases.entries) {
      expect(await check(pages), isFalse, reason: name);
    }
    expect(await streamAlive('not an address'), isFalse);
  });
}
