import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:open_tv/backend/media_portal.dart';
import 'package:open_tv/backend/restore_service.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/backend/subscriber.dart';

/// Keeps the film library key in step with the subscriber's account.
///
/// Our server hands out two keys per subscriber: the playlist, and (if the
/// subscriber has one) the media portal. The second travels in the first line
/// of the playlist:
///
///     #EXTM3U x-media-portal="portal::[key:KEY]http://host/api/v1/"
///
/// No such attribute, or an empty one, means there is no library: nothing is
/// shown. Players that don't know the attribute skip it, and it says nothing
/// about the channels — so whatever is wrong with it, the playlist is imported
/// as usual. Nothing in here ever throws.
class PortalSync {
  /// Whether there is a library to show.
  static final ValueNotifier<bool> available = ValueNotifier(false);

  /// How our server says that it knows no such subscriber.
  static const denied = 'Access denied';

  // Replaced in tests.
  static http.Client Function() client = http.Client.new;

  static const _timeout = Duration(seconds: 15);
  // The header is one line; a server that sends something else entirely must
  // not be read to the end in search of it.
  static const _headBytes = 16 * 1024;

  static final _attribute = RegExp(
    r'^\s*#EXTM3U\b[^\r\n]*?\sx-media-portal="([^"\r\n]*)"',
    caseSensitive: false,
    multiLine: true,
  );

  /// The portal line from the playlist's header; null when there is none or it
  /// makes no sense.
  static String? fromPlaylist(String text) {
    final head = text.split(RegExp('#EXTINF', caseSensitive: false)).first;
    final line = _attribute.firstMatch(head)?.group(1)?.trim();
    return MediaPortal.parse(line) == null ? null : line;
  }

  static bool isOurs(String? url) =>
      url != null && RestoreService.endpoints.any(url.startsWith);

  /// Shows what is already known, without the network.
  static Future<void> load() async {
    try {
      available.value = await MediaPortal.saved() != null;
    } catch (_) {}
  }

  /// Takes the key (or its absence) from a playlist our server returned.
  static Future<void> remember(String playlist) async {
    try {
      final line = fromPlaylist(playlist);
      await Sql.setSetting(MediaPortal.settingKey, line);
      available.value = line != null;
    } catch (_) {}
  }

  /// Our server returned [playlist]: this is a subscriber, and here is the key.
  static Future<void> accepted(String playlist) async {
    await Subscriber.confirmed();
    await remember(playlist);
  }

  /// Asks our server for the current key. Only the beginning of the playlist is
  /// read, so it is cheap enough to do on every start. When the server cannot
  /// be reached or answers with something else, the known key stays.
  static Future<void> refresh() async {
    try {
      final urls = [
        for (final s in await Sql.getSources())
          if (isOurs(s.url)) s.url!,
      ];
      if (urls.isEmpty) {
        // Not our subscriber (any more).
        await remember('');
        return;
      }
      final head = await fetchHead(urls.first);
      if (head != null) await accepted(head);
    } catch (_) {}
  }

  /// The playlist up to its first channel; null unless it really is one.
  @visibleForTesting
  static Future<String?> fetchHead(String url, {http.Client? client}) async {
    final c = client ?? PortalSync.client();
    try {
      final resp = await c
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(_timeout);
      if (resp.statusCode != 200) return null;
      final bytes = <int>[];
      await for (final chunk in resp.stream.timeout(_timeout)) {
        bytes.addAll(chunk);
        final text = utf8.decode(bytes, allowMalformed: true);
        if (text.contains('#EXTINF') || bytes.length >= _headBytes) break;
      }
      final text = utf8.decode(bytes, allowMalformed: true);
      return text.contains('#EXTM3U') ? text : null;
    } finally {
      c.close();
    }
  }
}
