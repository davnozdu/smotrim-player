import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:open_tv/models/channel.dart';
import 'package:path_provider/path_provider.dart';

/// Whether the provider really keeps an archive for a channel.
///
/// The playlist's `tvg-rec` is only a claim. Channels tagged `tvg-rec="3"` were
/// measured answering 502 to every archive request, and older playlists carry no
/// tag at all — so the player asks the provider once per channel (a single ~1 KB
/// playlist request, the same one playback does anyway) and remembers the
/// answer. The programme sheet and the guide then show "no archive" instead of
/// letting the user pick a show that cannot play.
///
/// Answers are cached in memory and in a small JSON file, keyed by the stream
/// URL (the only stable per-channel identity a playlist gives us).
class ArchiveStatus {
  /// How long a positive answer is trusted.
  static const Duration ttl = Duration(days: 7);

  /// A negative answer is re-checked sooner: archives appear and disappear, and
  /// a single failed request must not brand a channel for a week.
  static const Duration negativeTtl = Duration(hours: 6);

  static final Map<String, _Entry> _mem = {};
  static bool _loaded = false;
  static File? _cacheFile;

  /// Synchronous peek at what is already known (null = never checked).
  static bool? cached(Channel ch) {
    final e = _mem[_keyFor(ch)];
    if (e == null) return null;
    return e.fresh ? e.hasArchive : null;
  }

  /// True only when the provider was asked and said no.
  static bool isKnownNoArchive(Channel ch) => cached(ch) == false;

  /// Loads the on-disk answers once. Safe to call from anywhere, cheap after the
  /// first call.
  static Future<void> ensureLoaded() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final dir = await getApplicationSupportDirectory();
      final f = File('${dir.path}/archive_status.json');
      _cacheFile = f;
      if (!await f.exists()) return;
      final raw = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      for (final e in raw.entries) {
        final m = e.value as Map;
        _mem[e.key] = _Entry(
          m['ok'] == true,
          DateTime.fromMillisecondsSinceEpoch((m['at'] as int?) ?? 0),
        );
      }
    } catch (_) {
      // A missing or corrupt cache only costs one request per channel.
    }
  }

  /// Asks the provider whether the channel's archive plays. Returns null when it
  /// could not be determined (no network, panel overloaded) — the caller then
  /// says nothing rather than marking a working channel as archivable-or-not.
  static Future<bool?> probe(Channel ch) async {
    final key = _keyFor(ch);
    if (key.isEmpty) return null;
    final known = cached(ch);
    if (known != null) return known;
    final ok = await _ask(ch);
    if (ok == null) return null;
    _mem[key] = _Entry(ok, DateTime.now());
    await _save();
    return ok;
  }

  /// Forget everything — call after a playlist import, since a channel URL may
  /// now point at a different stream.
  static void invalidate() {
    _mem.clear();
    final f = _cacheFile;
    if (f != null) {
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  // One archive request an hour back: if the provider keeps anything at all, it
  // keeps it there too. Depth is not asked for — every channel that answered had
  // the same 7 days.
  static Future<bool?> _ask(Channel ch) async {
    final base = (ch.url ?? '').trim();
    if (!base.startsWith('http')) return null;
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final sep = base.contains('?') ? '&' : '?';
    final url = '$base${sep}utc=${now - 3600}&lutc=$now';
    // Two attempts: a 502 also happens when the panel is briefly overloaded, and
    // a false "no archive" is worse than one extra kilobyte.
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        final resp = await http
            .get(Uri.parse(url))
            .timeout(const Duration(seconds: 8));
        if (resp.statusCode == 200) return resp.body.contains('#EXTINF');
        if (resp.statusCode != 502 && resp.statusCode != 504) return false;
      } catch (_) {
        // fall through to the retry
      }
      if (attempt == 0) {
        await Future<void>.delayed(const Duration(milliseconds: 1500));
      }
    }
    return null; // unknown — keep whatever was known before
  }

  static Future<void> _save() async {
    final f = _cacheFile;
    if (f == null) return;
    try {
      final out = <String, dynamic>{
        for (final e in _mem.entries)
          e.key: {
            'ok': e.value.hasArchive,
            'at': e.value.checkedAt.millisecondsSinceEpoch,
          },
      };
      final tmp = File('${f.path}.tmp');
      tmp.parent.createSync(recursive: true);
      tmp.writeAsStringSync(jsonEncode(out), flush: true);
      tmp.renameSync(f.path);
    } catch (_) {}
  }

  static String _keyFor(Channel ch) => (ch.url ?? '').trim();

  static bool fresh(DateTime at, bool positive) {
    final age = DateTime.now().difference(at);
    return age < (positive ? ttl : negativeTtl);
  }
}

class _Entry {
  final bool hasArchive;
  final DateTime checkedAt;
  const _Entry(this.hasArchive, this.checkedAt);
  bool get fresh => ArchiveStatus.fresh(checkedAt, hasArchive);
}
