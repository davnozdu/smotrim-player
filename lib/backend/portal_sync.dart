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

  static const _domain = 'smotrim.cz';

  static bool isOurs(String? url) {
    final host = Uri.tryParse(url ?? '')?.host.toLowerCase() ?? '';
    return host == _domain || host.endsWith('.$_domain');
  }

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

  static Timer? _timer;

  /// Shows what is known, and asks after the start, so as not to hold up a
  /// channel that opens by itself; and now and then, because a box may keep the
  /// app running for weeks. This is also how those who logged in with a version
  /// that had no library get their key.
  static void start() {
    load();
    _timer?.cancel();
    _timer = Timer(const Duration(seconds: 8), () {
      refresh();
      _timer = Timer.periodic(const Duration(hours: 6), (_) => refresh());
    });
  }

  @visibleForTesting
  static void stop() => _timer?.cancel();

  /// Asks our server for the current key. Only the beginning of the playlist is
  /// read, so it is cheap enough to do on every start. When the server cannot
  /// be reached or answers with something else, the known key stays.
  static Future<void> refresh() async {
    try {
      final sources = [
        for (final s in await Sql.getSources())
          if (isOurs(s.url)) s,
      ];
      if (sources.isEmpty) {
        // Not our subscriber (any more).
        await remember('');
        return;
      }
      for (final source in sources) {
        for (final address in addresses(source.url!)) {
          final answer = await ask(address, client: client());
          if (answer.refused) break;
          if (answer.head case final head?) {
            if (!RestoreService.endpoints.any(source.url!.startsWith)) {
              source.url = address;
              await Sql.updateSource(source);
            }
            return await accepted(head);
          }
        }
      }
    } catch (_) {}
  }

  /// Where to ask for the subscriber in [url]: the address itself, then our
  /// other server. Versions before 1.7.45 stored one that is closed to players
  /// now, so only the ID and the PIN are taken from such.
  @visibleForTesting
  static List<String> addresses(String url) {
    final query = Uri.parse(url).queryParameters;
    final (id, pin) = (query['id'], query['pin']);
    if (id == null || pin == null) return const [];
    final all = [
      for (final e in RestoreService.endpoints)
        RestoreService.address(e, id, pin),
    ];
    return [...all.where((a) => a == url), ...all.where((a) => a != url)];
  }

  /// The playlist up to its first channel, if there is one. Refused only when
  /// our own script says so: the hosting in front of it has errors of its own.
  @visibleForTesting
  static Future<({String? head, bool refused})> ask(
    String url, {
    required http.Client client,
  }) async {
    const nothing = (head: null, refused: false);
    try {
      final resp = await client
          .send(http.Request('GET', Uri.parse(url)))
          .timeout(_timeout);
      final bytes = <int>[];
      var text = '';
      await for (final chunk in resp.stream.timeout(_timeout)) {
        bytes.addAll(chunk);
        text = utf8.decode(bytes, allowMalformed: true);
        if (text.contains('#EXTINF') || bytes.length >= _headBytes) break;
      }
      return switch ((resp.statusCode, text.trim())) {
        (200, _) when text.contains('#EXTM3U') => (head: text, refused: false),
        (403, denied) ||
        (400, 'Invalid id or pin') => (head: null, refused: true),
        _ => nothing,
      };
    } catch (_) {
      return nothing;
    } finally {
      client.close();
    }
  }
}
