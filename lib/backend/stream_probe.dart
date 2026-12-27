import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Whether a stream really gives video at the moment: its playlist opens, and
/// the newest segment in it starts to arrive. Costs a few kilobytes — the
/// segment is dropped after its first bytes. Never throws.
Future<bool> streamAlive(
  String url, {
  Map<String, String> headers = const {},
  http.Client? client,
  Duration limit = const Duration(seconds: 5),
}) async {
  final c = client ?? http.Client();
  try {
    return await _alive(c, Uri.parse(url), headers).timeout(limit);
  } catch (_) {
    return false;
  } finally {
    c.close(); // whatever is still on its way is cut off here
  }
}

const _playlistMax = 512 * 1024;

Future<bool> _alive(http.Client c, Uri uri, Map<String, String> headers) async {
  // Master playlist, media playlist, segment; one to spare.
  for (var step = 0; step < 4; step++) {
    final resp = await c.send(http.Request('GET', uri)..headers.addAll(headers));
    if (resp.statusCode != 200 && resp.statusCode != 206) return false;
    final body = <int>[];
    await for (final chunk in resp.stream) {
      body.addAll(chunk);
      if (body.length < 16) continue;
      if (!_isPlaylist(body)) return _isVideo(resp);
      if (body.length > _playlistMax) return false;
    }
    if (!_isPlaylist(body)) return body.isNotEmpty && _isVideo(resp);

    final text = utf8.decode(body, allowMalformed: true);
    final entries = [
      for (final l in const LineSplitter().convert(text))
        if (l.trim().isNotEmpty && !l.startsWith('#')) l.trim(),
    ];
    if (entries.isEmpty) return false; // a channel that is off the air
    final from = resp is http.BaseResponseWithUrl
        ? (resp as http.BaseResponseWithUrl).url
        : uri;
    uri = from.resolve(
      text.contains('#EXT-X-STREAM-INF') ? entries.first : entries.last,
    );
  }
  return false;
}

bool _isPlaylist(List<int> body) =>
    utf8.decode(body.take(16).toList(), allowMalformed: true).contains('#EXTM');

// "No such channel" pages come with a perfectly good status 200.
bool _isVideo(http.StreamedResponse r) {
  final type = (r.headers['content-type'] ?? '').toLowerCase();
  return !type.startsWith('text/') && !type.contains('json');
}
