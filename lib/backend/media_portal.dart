import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:open_tv/backend/sql.dart';

/// The provider's film library ("videoportal" in OTT-player terms).
///
/// One address answers everything: a POST with the subscriber's key and a
/// request copied from an earlier answer. The menu, the lists and the seasons
/// all come back as a list of items, each carrying the request that opens it.
///
/// The key belongs to the subscriber. It comes from our server together with
/// the playlist (see PortalSync) and is kept on the device; it must never end up
/// in the source code, which is public.
class MediaPortal {
  final Uri address;
  final String key;
  final http.Client _client;

  MediaPortal(this.address, this.key, {http.Client? client})
    : _client = client ?? http.Client();

  static const settingKey = 'mediaPortal';
  // Typed in on this device. Our server knows nothing of it, so what the server
  // says does not touch it; a key from the server goes first.
  static const manualKey = 'mediaPortalManual';
  static const _timeout = Duration(seconds: 12);

  /// Reads the line the provider hands out: `portal::[key:KEY]http://host/path`.
  /// Null when it is something else.
  static MediaPortal? parse(String? text, {http.Client? client}) {
    final m = RegExp(
      r'^(?:portal::)?\s*\[\s*key\s*:\s*([^\]\s]+)\s*\]\s*(https?://\S+)$',
      caseSensitive: false,
    ).firstMatch((text ?? '').trim());
    if (m == null) return null;
    final address = Uri.tryParse(m.group(2)!);
    if (address == null || address.host.isEmpty) return null;
    return MediaPortal(address, m.group(1)!, client: client);
  }

  static Future<MediaPortal?> saved() async =>
      parse(await Sql.getSetting(settingKey)) ??
      parse(await Sql.getSetting(manualKey));

  void close() => _client.close();

  /// The top level: films, series, cartoons…
  Future<PortalPage> menu() => open(const {});

  Future<PortalPage> search(String text) =>
      open({'cmd': 'search', 'query': text});

  Future<PortalPage> open(Map<String, dynamic> request) async {
    final body = jsonEncode({'key': key, ...request});
    for (var attempt = 0; ; attempt++) {
      try {
        final resp = await _client
            .post(
              address,
              headers: const {'Content-Type': 'application/json'},
              body: body,
            )
            .timeout(_timeout);
        if (resp.statusCode != 200) {
          throw PortalException('HTTP ${resp.statusCode}');
        }
        final data = jsonDecode(utf8.decode(resp.bodyBytes));
        if (data is! Map<String, dynamic>) {
          throw const PortalException('unexpected answer');
        }
        if (data['type'] == 'error') {
          throw PortalException(
            '${data['description'] ?? ''}',
            refused: true,
          );
        }
        return PortalPage._(data, request);
      } on PortalException catch (e) {
        if (e.refused || attempt >= 1) rethrow;
      } catch (_) {
        // A dropped connection deserves one more try before the viewer is
        // bothered with it.
        if (attempt >= 1) rethrow;
      }
      await Future<void>.delayed(const Duration(milliseconds: 700));
    }
  }
}

class PortalException implements Exception {
  final String message;

  /// The portal itself said no (wrong key, subscription over): trying again
  /// won't help.
  final bool refused;
  const PortalException(this.message, {this.refused = false});
  @override
  String toString() => message;
}

enum PortalKind { category, film, series }

class PortalItem {
  final PortalKind kind;
  final String title;
  final Map<String, dynamic> request;
  final int id;
  final String? poster;
  final String? url;
  final String description;
  final int year;
  final int minutes;
  final double rating;
  final bool uhd;

  const PortalItem({
    required this.kind,
    required this.title,
    this.request = const {},
    this.id = 0,
    this.poster,
    this.url,
    this.description = '',
    this.year = 0,
    this.minutes = 0,
    this.rating = 0,
    this.uhd = false,
  });

  static PortalItem? _from(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final kind = switch (json['type']) {
      'category' => PortalKind.category,
      'stream' => PortalKind.film,
      'multistream' => PortalKind.series,
      _ => null,
    };
    if (kind == null) return null;
    final url = _text(json['url']);
    final request = _map(json['request']);
    // Nothing to play and nothing to open: a dead card.
    if (kind == PortalKind.film ? url == null : request.isEmpty) return null;
    return PortalItem(
      kind: kind,
      title: _text(json['title']) ?? '',
      request: request,
      id: _number(json['fid']).toInt(),
      poster: _text(json['img']) ?? _text(json['imglr']),
      url: url,
      description: _text(json['description']) ?? '',
      year: _number(json['year']).toInt(),
      minutes: _number(json['duration']).toInt(),
      rating: _number(json['rating_kp']).toDouble(),
      uhd: json['4k'] == true,
    );
  }
}

class PortalPage {
  final List<PortalItem> items;

  /// Opens the following page; null on the last one.
  final Map<String, dynamic>? next;

  /// Genres, with the request part that selects each.
  final List<PortalItem> genres;

  PortalPage._(Map<String, dynamic> json, Map<String, dynamic> request)
    : items = [
        for (final i in _list(json['items'])) ?PortalItem._from(i),
      ],
      next = _nextOf(json, request),
      genres = _genresOf(json);

  static Map<String, dynamic>? _nextOf(
    Map<String, dynamic> json,
    Map<String, dynamic> request,
  ) {
    for (final i in _list(json['items'])) {
      // Only what changes is sent (the offset); the rest is the same request.
      if (i is Map && i['type'] == 'next') {
        return {...request, ..._map(i['request'])};
      }
    }
    return null;
  }

  static List<PortalItem> _genresOf(Map<String, dynamic> json) {
    for (final f in _list(_map(json['controls'])['filters'])) {
      final items = _list(_map(f)['items']);
      final genres = [
        for (final i in items)
          if (_map(_map(i)['request']).containsKey('genre'))
            PortalItem(
              kind: PortalKind.category,
              title: _text(_map(i)['title']) ?? '',
              request: _map(_map(i)['request']),
            ),
      ];
      if (genres.isNotEmpty) return genres;
    }
    return const [];
  }
}

// The answers are written by hand on the other side: a field may be missing, a
// number may come as text. None of that is a reason to lose the whole list.
String? _text(Object? v) {
  final s = v?.toString().trim() ?? '';
  return s.isEmpty ? null : s;
}

num _number(Object? v) => v is num ? v : num.tryParse('${v ?? ''}') ?? 0;

List<Object?> _list(Object? v) => v is List ? v : const [];

Map<String, dynamic> _map(Object? v) =>
    v is Map ? v.map((k, x) => MapEntry('$k', x)) : const {};
