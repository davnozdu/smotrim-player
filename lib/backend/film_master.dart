import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// The quality people call "1080": wide films are cut in height (1920×804), so
/// the width counts as well.
int linesOf(int width, int height) => max(height, (width * 9 / 16).round());

String qualityName(int lines) => lines >= 2000 ? '4K' : '${lines}p';

/// The playlist a film starts with: its qualities, audio tracks and subtitles.
///
/// ExoPlayer picks the quality by itself, and the plugin can only limit it from
/// above. To hold one quality, the player is given the same playlist with the
/// others taken out (see [MasterHost]); everything it leads to still comes
/// straight from the provider.
class FilmMaster {
  final List<String> _common;
  final List<({int lines, String tag, String url})> _variants;

  FilmMaster._(this._common, this._variants);

  static FilmMaster? parse(String text, Uri address) {
    final lines = [
      for (final l in const LineSplitter().convert(text))
        if (l.trim().isNotEmpty) l.trim(),
    ];
    if (lines.isEmpty || !lines.first.startsWith('#EXTM3U')) return null;
    String full(String url) => address.resolve(url).toString();
    final common = <String>[];
    final variants = <({int lines, String tag, String url})>[];
    String? tag;
    for (final l in lines.skip(1)) {
      if (l.startsWith('#EXT-X-DEFINE')) return null;
      if (l.startsWith('#EXT-X-STREAM-INF')) {
        tag = l;
      } else if (!l.startsWith('#')) {
        if (tag == null) return null; // a playlist of segments
        final size = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(tag);
        if (size != null) {
          variants.add((
            lines: linesOf(int.parse(size[1]!), int.parse(size[2]!)),
            tag: tag,
            url: full(l),
          ));
        }
        tag = null;
      } else if (!l.startsWith('#EXT-X-I-FRAME-STREAM-INF')) {
        common.add(
          l.replaceFirstMapped(
            RegExp(r'([:,])URI="([^"]*)"'),
            (m) => '${m[1]}URI="${full(m[2]!)}"',
          ),
        );
      }
    }
    return variants.isEmpty ? null : FilmMaster._(common, variants);
  }

  static Future<FilmMaster?> fetch(
    String url,
    Map<String, String> headers,
  ) async {
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 5);
    try {
      var address = Uri.parse(url);
      final request = await client.getUrl(address);
      headers.forEach((k, v) => request.headers.set(k, v));
      final response = await request.close();
      if (response.statusCode != 200) return null;
      for (final r in response.redirects) {
        address = address.resolveUri(r.location);
      }
      return parse(await utf8.decodeStream(response), address);
    } finally {
      client.close(force: true);
    }
  }

  /// Best first.
  List<int> get qualities =>
      {for (final v in _variants) v.lines}.toList()
        ..sort((a, b) => b.compareTo(a));

  /// [lines], or the next lower one there is; the lowest if none is.
  int nearest(int lines) => qualities.firstWhere(
    (q) => q <= lines,
    orElse: () => qualities.last,
  );

  String only(int lines) => [
    '#EXTM3U',
    ..._common,
    for (final v in _variants)
      if (v.lines == lines) ...[v.tag, v.url],
    '',
  ].join('\n');
}

/// Gives the player a playlist of ours: a few kilobytes, asked for once per
/// load, reachable from this device alone.
class MasterHost {
  static MasterHost instance = MasterHost();

  HttpServer? _server;
  String _path = '';
  String _text = '';
  static final _random = Random.secure();

  /// The address of [text]. It replaces the one handed out before.
  Future<String> serve(String text) async {
    final server = _server ??= await _open();
    if (text != _text) {
      final secret = List.generate(16, (_) => _random.nextInt(36).toRadixString(36));
      _path = '/${secret.join()}/master.m3u8';
      _text = text;
    }
    return 'http://127.0.0.1:${server.port}$_path';
  }

  Future<HttpServer> _open() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(_answer, onError: (_) {});
    return server;
  }

  Future<void> _answer(HttpRequest request) async {
    final response = request.response;
    try {
      if (request.uri.path == _path) {
        response.headers.set(
          'Content-Type',
          'application/vnd.apple.mpegurl; charset=utf-8',
        );
        response.write(_text);
      } else {
        response.statusCode = HttpStatus.notFound;
      }
      await response.close();
    } catch (_) {
      // The player hung up.
    }
  }

  void close() {
    _server?.close(force: true);
    _server = null;
    _path = _text = '';
  }
}
