import 'dart:convert';
import 'dart:io';

import 'package:open_tv/models/channel.dart';
import 'package:path_provider/path_provider.dart';

/// Whether a channel's archive played when it was last opened.
///
/// The playlist's `tvg-rec` is only a claim: channels tagged `tvg-rec="3"` were
/// measured answering 502 to every archive request. So the outcome of opening a
/// recording is remembered and shown in the programme sheet and the guide.
///
/// It is a mark, not a lock: the viewer can always try again. And the provider
/// is never asked just to find out — every such request counts as one more
/// stream against the subscriber's limit of two.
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

  /// Notes how opening a recording of [ch] went.
  static Future<void> remember(Channel ch, bool ok) async {
    final key = _keyFor(ch);
    if (key.isEmpty || cached(ch) == ok) return;
    _mem[key] = _Entry(ok, DateTime.now());
    await _save();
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
