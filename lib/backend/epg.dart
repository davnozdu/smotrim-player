import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:open_tv/backend/epg_timezone.dart';
import 'package:open_tv/backend/sql.dart';
import 'package:open_tv/memory.dart';
import 'package:path_provider/path_provider.dart';

/// Full EPG with a week of past programmes (gzipped) — used for the archive
/// list. Logos stay on epg.one (better name coverage); this one is only pulled
/// on demand when the archive menu is opened.
///
/// epg.one publishes two feeds under the same name: the bare `.xml` is the
/// "current day" file (63 k programmes, ~15 h back, ~10 h forward), while the
/// gzipped one is the full week (690 k programmes, 7–8 days back, 4 days
/// forward). The archive list is only as deep as this file, so the week feed is
/// what the extended-archive setting must point at — iptvx.one's public
/// `epg_lite.xml.gz` is the free EPGX tier and carries no past at all.
const archiveEpgUrl = 'http://epg.one/epg.xml.gz';

/// Programme times are shown in the viewer's timezone (by default the one the
/// device is set to), so the guide and the archive match the clock on the wall.
///
/// XMLTV timestamps carry an explicit UTC offset (both epg.one and iptvx.one
/// emit `+0300`), so the absolute instant is already exact after parsing — only
/// the presentation is converted here. Everything the player sends upstream
/// (the Flussonic `utc=` archive anchor) stays in real UTC seconds.
///
/// Note this applies no clock correction: a programme's start is already an
/// exact instant, and the device's timezone is a separate setting from its
/// (possibly wrong) clock. Only "now" needs correcting — see [epgNow].
DateTime epgLocal(DateTime utc) => epgToDisplay(utc);

// Offset between the EPG server's clock and this device's clock. TV boxes are
// the classic offender here: no RTC battery, no NTP until the network is up, so
// they can boot minutes (or hours) off. A wrong clock picks the wrong "now"
// programme and anchors the archive at the wrong moment, so the skew measured
// from the EPG response is folded into every "now" decision.
Duration _clockSkew = Duration.zero;

/// How far the device clock is off, as last measured against the EPG server.
Duration get epgClockSkew => _clockSkew;

/// "Now" in UTC, corrected for a wrong device clock. Everything that decides
/// which programme is on air — and where the archive's live edge is — uses
/// this instead of `DateTime.now()`.
DateTime epgNow() => DateTime.now().toUtc().add(_clockSkew);

// Anything under a minute is request latency and whole-second HTTP dates, not
// a clock problem worth correcting.
const _skewThreshold = Duration(minutes: 1);
bool _skewProbed = false;

// Measures the clock error from a HEAD request's Date header. Only used when
// the guide came from disk and no download happened to measure it. Runs once
// per app start.
Future<void> _probeClockSkew(String url) async {
  if (_skewProbed) return;
  _skewProbed = true;
  try {
    final resp = await http
        .head(Uri.parse(url))
        .timeout(const Duration(seconds: 8));
    final date = resp.headers['date'];
    if (date == null) return;
    final skew =
        HttpDate.parse(date).toUtc().difference(DateTime.now().toUtc());
    if (skew.abs() > _skewThreshold) _clockSkew = skew;
  } catch (_) {}
}

final _channelBlockRegex = RegExp(
  r'<channel\b[^>]*>(.*?)</channel>',
  dotAll: true,
);
final _displayNameRegex = RegExp(
  r'<display-name[^>]*>(.*?)</display-name>',
  dotAll: true,
);
final _iconRegex = RegExp(r'<icon[^>]*\bsrc="([^"]*)"');
final _tagRegex = RegExp(r'<[^>]+>');
final _nonAlphaNumRegex = RegExp(r'[^0-9a-zа-яё]');

/// Normalizes a channel name so playlist names and EPG display-names can be
/// matched regardless of case, quality markers and punctuation.
/// Keeps only latin/cyrillic letters and digits.
String normalizeChannelName(String name) {
  final lower = name.toLowerCase().replaceAll('&amp;', '&');
  return lower.replaceAll(_nonAlphaNumRegex, '');
}

const _qualTokens = {
  'hd', 'uhd', 'fhd', '4k', '2k', 'sd', 'hevc', 'h265', 'h264',
  'fps', 'orig', 'original', 'backup', 'raw', '50', '60',
};
const _countryTokens = {
  'uk', 'us', 'usa', 'fr', 'de', 'nl', 'pl', 'ua', 'ru', 'it', 'es', 'tr',
  'ge', 'az', 'by', 'kz', 'am', 'il', 'uz', 'tj', 'md', 'ro', 'pt', 'gb',
  'at', 'ch', 'be', 'se', 'no', 'fi', 'dk', 'cz', 'sk', 'hu', 'gr', 'rs',
  'hr', 'bg', 'ee', 'lv', 'lt',
};
final _parensRegex = RegExp(r'\([^)]*\)');
final _splitRegex = RegExp(r'[^0-9a-zа-яё]+');

// A timezone-shifted feed: "Первый канал +2", "НТВ (+4)", "Россия 1 (-1)".
// The sign must not be glued to a digit on either side, so channel names that
// merely contain a plus ("1+1", "1+2") are not mistaken for a shift.
final _shiftTokenRegex = RegExp(r'(^|[^0-9a-zа-яё])([+-]\d{1,2})(?![0-9])');

/// The timezone shift a channel name declares, in hours (0 when none).
int channelShiftHours(String name) {
  final m = _shiftTokenRegex.firstMatch(name.toLowerCase());
  if (m == null) return 0;
  return int.tryParse(m.group(2)!) ?? 0;
}

/// Looser normalization for matching against EPGs that lack quality/region
/// display-name variants: strips HD/UHD/4K/(region)/country tokens.
///
/// The `+N` shift is deliberately NOT stripped — it is kept as a suffix on the
/// key. A shifted feed broadcasts a different schedule from the base channel,
/// so merging them (as this used to) attaches the wrong programme list: picking
/// a show from the guide then opens the archive at a moment when something else
/// was on. Regions in brackets ("+0 (Липецк)") still collapse into the base
/// key — those run the base schedule on the same clock.
String normalizeChannelNameLoose(String name) =>
    _looseKey(name, keepCountry: false);

String _looseKey(String name, {required bool keepCountry}) {
  var s = name.toLowerCase().replaceAll('&amp;', '&');
  final shift = channelShiftHours(s);
  s = s.replaceAll(_parensRegex, '');
  // Drop only a genuine shift token, keeping the separator that preceded it.
  // A blanket `[+-]\d+` strip would also eat the second half of "1+1" / "1+2"
  // and collapse those two channels onto the same key.
  s = s.replaceAllMapped(_shiftTokenRegex, (m) => m.group(1)!);
  final out = <String>[];
  for (final t in s.split(_splitRegex)) {
    if (t.isEmpty || _qualTokens.contains(t)) continue;
    if (!keepCountry && _countryTokens.contains(t)) continue;
    out.add(t);
  }
  final base = out.join();
  if (base.isEmpty || shift == 0) return base;
  return '$base@$shift';
}

// The whole name — quality, country and region included — with only case and
// punctuation ignored. The shift stays a separate "@N" suffix, so "ТНТ4" and
// "ТНТ +4" remain two different channels.
String _exactKey(String name) {
  final s = name.toLowerCase().replaceAll('&amp;', '&');
  final shift = channelShiftHours(s);
  final base = s
      .replaceAllMapped(_shiftTokenRegex, (m) => m.group(1)!)
      .replaceAll(_nonAlphaNumRegex, '');
  if (base.isEmpty) return '';
  return shift == 0 ? '=$base' : '=$base@$shift';
}

// Quality markers dropped, country kept: "Animal Planet HD" -> "animalplanet",
// "Animal Planet HD DE" -> "animalplanetde".
String _regionalKey(String name) {
  final k = _looseKey(name, keepCountry: true);
  return k.isEmpty ? '' : '~$k';
}

/// Keys an EPG display-name is filed under, one per matching tier.
List<String> _displayNameKeys(String displayName) => [
  _exactKey(displayName),
  _regionalKey(displayName),
  normalizeChannelNameLoose(displayName),
];

/// Keys to look a playlist channel up by, most specific first.
///
/// The loose key alone collapses different feeds onto one entry: with the
/// country dropped, "Animal Planet" and "Animal Planet HD DE" are the same key,
/// and "RU.TV" becomes plain "tv" — which a dozen channels share. Whichever of
/// those had the most programmes used to win, so a channel regularly showed
/// another country's schedule (RU.TV showed Armenia TV). An exact or
/// same-country match now always beats the loose one; the loose key and the
/// HD->base fallback only apply when nothing closer exists.
List<String> _channelKeys(String channelName) {
  final keys = <String>[];
  void add(String k) {
    if (k.isNotEmpty && !keys.contains(k)) keys.add(k);
  }

  add(_exactKey(channelName));
  add(_regionalKey(channelName));
  add(normalizeChannelNameLoose(channelName));
  add(normalizeChannelNameLoose(channelName.replaceAll(_qualityStripRegex, ' ')));
  return keys;
}

// Simple in-memory cache so refreshing several sources in a row doesn't
// re-download the (large) EPG every time.
Map<String, String>? _cachedLogos;
String? _cachedUrl;
DateTime? _cachedAt;
const _cacheTtl = Duration(minutes: 10);

/// Downloads an XMLTV EPG and builds a map of normalized channel name -> logo url.
/// Only the `<channel>` section is read; downloading stops once `<programme>`
/// entries begin, so we never pull the (much larger) program data.
Future<Map<String, String>> fetchEpgLogos(String epgUrl) async {
  if (_cachedLogos != null &&
      _cachedUrl == epgUrl &&
      _cachedAt != null &&
      DateTime.now().difference(_cachedAt!) < _cacheTtl) {
    return _cachedLogos!;
  }
  final client = http.Client();
  try {
    final request = http.Request('GET', Uri.parse(epgUrl));
    // Logos are optional: on a stalled line give up rather than hold the whole
    // playlist import hostage.
    final response = await client.send(request).timeout(_connectTimeout);
    if (response.statusCode != 200) {
      throw Exception('Failed to download EPG: ${response.statusCode}');
    }
    final buffer = StringBuffer();
    await for (final line in unzipped(response.stream.timeout(_idleTimeout))
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())) {
      buffer.writeln(line);
      // All <channel> entries come before any <programme>; stop reading there.
      if (line.contains('<programme')) break;
    }
    final logos = _parseLogos(buffer.toString());
    _cachedLogos = logos;
    _cachedUrl = epgUrl;
    _cachedAt = DateTime.now();
    return logos;
  } finally {
    client.close();
  }
}

// The parsed guide per source, held in memory and mirrored to disk, so that
// neither re-opening the guide nor a cold start downloads and parses it again.
// All heavy work (download, gzip, parsing, the disk copy) happens in a
// background isolate, which hands the finished guide over without copying it.
// Two sources at most: the ordinary EPG and the archive one.
class _Guide {
  final Map<String, List<EpgProgram>> programs;

  /// When it was downloaded, not when it was read from disk.
  final DateTime at;
  const _Guide(this.programs, this.at);
  Duration get age => DateTime.now().difference(at);
}

final Map<String, _Guide> _guides = {};
const _guideMaxUrls = 2;
// Under way, so that screens asking at the same time share one download.
final Map<String, Future<Map<String, List<EpgProgram>>>> _inflight = {};
final Map<String, _Download> _downloads = {};
// Sources somebody is waiting for, also before their download has begun.
final Set<String> _awaited = {};
final Map<String, DateTime> _failedAt = {};

/// Goes up whenever a guide was downloaded, so that an open screen showing an
/// older copy can take the new one.
final ValueNotifier<int> epgRevision = ValueNotifier(0);

// Older than this, a guide is still shown while a new one is fetched.
const _guideTtl = Duration(hours: 6);
// Older than this there is nothing in it about today.
const _guideStaleTtl = Duration(days: 4);
// After a failed download nobody waits for, leave the server alone.
const _retryAfter = Duration(minutes: 5);
// A stalled socket on a bad line would otherwise hang the download (and every
// screen waiting on it) until the OS gives up, which can take hours.
const _connectTimeout = Duration(seconds: 20);
const _idleTimeout = Duration(seconds: 30);
// The week guide is close to 40 MB. Pulled at full speed it takes the line away
// from the channel being watched; at 1.6 Mbit/s it is there in about 3 minutes
// and a stream on an ordinary connection doesn't notice.
const _gentleBytesPerSec = 200 * 1024;

/// Passes [source] through no faster than [bytesPerSec] — until [hurry] says
/// that somebody is waiting for it. While it waits, the source is paused, so
/// the sender is slowed down as well.
Stream<List<int>> throttled(
  Stream<List<int>> source,
  int bytesPerSec, {
  bool Function()? hurry,
}) async* {
  await for (final chunk in source) {
    yield chunk;
    // In short rests: a piece can be a megabyte, and whoever comes for the
    // guide meanwhile must not wait out all of it.
    var rest = chunk.length * 1000 ~/ bytesPerSec;
    while (rest > 0 && !(hurry?.call() ?? false)) {
      final nap = rest < 200 ? rest : 200;
      await Future<void>.delayed(Duration(milliseconds: nap));
      rest -= nap;
    }
  }
}

/// Unpacks [source] when it is gzip, going by its first bytes: the address may
/// lack the ".gz" or carry a query after it, and a server may have unpacked the
/// file on the way.
Stream<List<int>> unzipped(Stream<List<int>> source) async* {
  final chunks = StreamIterator(source);
  final head = <int>[];
  while (head.length < 2 && await chunks.moveNext()) {
    head.addAll(chunks.current);
  }
  Stream<List<int>> all() async* {
    yield head;
    while (await chunks.moveNext()) {
      yield chunks.current;
    }
  }

  final packed = head.length > 1 && head[0] == 0x1f && head[1] == 0x8b;
  try {
    yield* packed ? all().transform(gzip.decoder) : all();
  } finally {
    await chunks.cancel();
  }
}

// The user's channels, and how many hours of past programmes each one needs.
//
// The feed carries ~3000 channels and 570 000 programmes. Whatever the playlist
// doesn't have is dropped, and only channels with an archive keep a past beyond
// what the grid shows: two thirds of a real playlist have none, and a week of
// programmes nobody can play filled the memory of a TV box.
Map<String, int>? _scope;
String _scopeKey = '';
const _gridPastHours = 8; // the grid starts 6 h back

/// Drops the parsed guide from RAM. The on-disk copy stays, so reopening the
/// guide is still fast — this only hands memory back to the system when
/// Android says it is short, typically mid-way through a long viewing session.
void clearEpgMemoryCache() => _guides.clear();

/// Call after a playlist is imported or refreshed. A guide made for the same
/// channels stays in use; for a changed list it is downloaded again.
void invalidateEpgScope() => _scope = null;

Future<Map<String, int>> _epgScope() async {
  final cached = _scope;
  if (cached != null) return cached;
  try {
    return _setScope(await Sql.getArchiveDaysByName());
  } catch (_) {
    return const {}; // not kept: the next call asks the database again
  }
}

/// [archiveDays]: channel name -> days of archive (null = unknown).
@visibleForTesting
void setEpgScopeForTest(Map<String, int?> archiveDays) =>
    _setScope(archiveDays);

@visibleForTesting
void forgetEpgForTest() {
  _guides.clear();
  _failedAt.clear();
  _scope = null;
}

Map<String, int> _setScope(Map<String, int?> archiveDays) {
  final scope = <String, int>{};
  archiveDays.forEach((name, days) {
    final past = _gridPastHours + (days ?? 7) * 24;
    // Every key the lookup may try, including the HD->base fallback, so an
    // HD channel still matches an EPG that only lists the SD schedule.
    for (final k in _channelKeys(name)) {
      scope[k] = max(scope[k] ?? 0, past);
    }
  });
  var sum = 0;
  scope.forEach((k, past) => sum ^= (k.hashCode * 31 + past) & 0x3fffffff);
  _scopeKey = '${scope.length}.$sum';
  return _scope = scope;
}

String _keyFor(String url) => '$url|$_scopeKey';

// Keeps [guide] in memory, dropping the oldest beyond [_guideMaxUrls].
void _storeGuide(String key, _Guide guide) {
  _guides[key] = guide;
  if (_guides.length > _guideMaxUrls) {
    _guides.remove(
      _guides.entries
          .where((e) => e.key != key)
          .reduce((a, b) => a.value.at.isBefore(b.value.at) ? a : b)
          .key,
    );
  }
}

// One file per source, whatever the channel list: a changed list makes a new
// guide in its place, not another 30 MB next to it.
//
// Application support, not the temp dir: Android clears caches whenever it
// feels short on space, and re-downloading 40 MB of EPG because of that is
// exactly the wait this cache exists to prevent.
Future<String> _guidePath(String url) async {
  Directory dir;
  try {
    dir = await getApplicationSupportDirectory();
  } catch (_) {
    dir = await getTemporaryDirectory();
  }
  return '${dir.path}/epg_guide_v3_${url.hashCode}.jsonl';
}

/// Returns programmes for every channel (normalized name -> programmes in a
/// window around now), for the TV guide grid, the catalog "now playing" and the
/// player's archive list. Memory -> disk -> background download.
///
/// What is held is returned at once, whatever its age: a guide from this
/// morning is right about tonight. An old one is replaced behind the scenes,
/// see [epgRevision].
///
/// Pass [cachedOnly] when the caller cannot afford the heavy path — during
/// playback a download+parse competes with the video for RAM on a 2 GB box.
/// It then serves whatever is already in memory and never starts a download.
///
/// [gentle] caps the download speed, for callers with a stream playing. A later
/// call without it speeds the same download up: somebody is waiting now.
Future<Map<String, List<EpgProgram>>> fetchAllPrograms(
  String epgUrl, {
  bool cachedOnly = false,
  bool gentle = false,
}) async {
  final url = epgUrl.trim();
  if (url.isEmpty) return {};
  final scope = await _epgScope();
  // No livestreams yet (fresh install, or a movies-only playlist): there is
  // nothing to show a guide for, and parsing the whole feed unfiltered is
  // exactly the work this scope exists to avoid.
  if (scope.isEmpty) return {};
  // The scope is part of the key: after the playlist changes, a guide parsed
  // for the old channel set must not be served.
  final key = _keyFor(url);
  final held = _guides[key];
  if (held != null) {
    if (!cachedOnly && held.age > _guideTtl) {
      unawaited(_refreshGuide(url, key, scope));
    }
    return held.programs;
  }
  if (cachedOnly) return {};
  if (!gentle) {
    _awaited.add(url);
    _downloads[url]?.hurry();
  }
  final running = _inflight[key];
  if (running != null) return running;
  final loading = _loadGuide(url, key, scope, gentle);
  _inflight[key] = loading;
  try {
    return await loading;
  } finally {
    if (identical(_inflight[key], loading)) _inflight.remove(key);
    _awaited.remove(url);
  }
}

Future<Map<String, List<EpgProgram>>> _loadGuide(
  String url,
  String key,
  Map<String, int> scope,
  bool gentle,
) async {
  // The copy a previous run left on disk, so nobody waits for a 40 MB download
  // just to look at the grid.
  final path = await _guidePath(url);
  final disk = await compute(_readGuideFile, path);
  if (disk != null && disk.guide.age < _guideStaleTtl) {
    _storeGuide(key, disk.guide);
    // Serving from disk skips the download that normally measures the clock —
    // and a box that just booted with a wrong clock is exactly the case where
    // the cache is freshest. Probe separately, without blocking the guide.
    unawaited(_probeClockSkew(url));
    final sameChannels = disk.scope == _scopeKey;
    if (sameChannels) _awaited.remove(url);
    if (!sameChannels || disk.guide.age > _guideTtl) {
      // The channels are new ones: whoever opened the guide waits for them.
      unawaited(
        _refreshGuide(url, key, scope, gentle: sameChannels || gentle),
      );
    }
    return disk.guide.programs;
  }
  if (gentle && _failedRecently(url)) throw Exception('EPG unavailable');
  final fresh = await _downloadGuide(url, key, scope, gentle: gentle);
  if (fresh == null) throw Exception('EPG unavailable');
  return fresh;
}

bool _failedRecently(String url) {
  final at = _failedAt[url];
  return at != null && DateTime.now().difference(at) < _retryAfter;
}

// A download under way in its isolate.
class _Download {
  bool _fast;
  SendPort? _control;
  _Download({required bool gentle}) : _fast = !gentle;

  void hurry() {
    _fast = true;
    _control?.send(null);
  }

  void connect(SendPort control) {
    _control = control;
    if (_fast) hurry();
  }
}

// Downloads and parses the guide in an isolate and takes it into use. Null when
// the network (or the feed) failed.
Future<Map<String, List<EpgProgram>>?> _downloadGuide(
  String url,
  String key,
  Map<String, int> scope, {
  required bool gentle,
}) async {
  final download = _downloads[url] = _Download(
    gentle: gentle && !_awaited.contains(url),
  );
  final control = ReceivePort()
    ..listen((port) => download.connect(port as SendPort));
  try {
    final data = await compute(_parseAllPrograms, (
      url: url,
      path: await _guidePath(url),
      scope: scope,
      scopeKey: _scopeKey,
      control: control.sendPort,
    ));
    // Only a fresh response carries a server clock to compare against; a guide
    // restored from disk leaves the last measured skew alone.
    final skew = Duration(milliseconds: data.skewMs);
    _clockSkew = skew.abs() > _skewThreshold ? skew : Duration.zero;
    _skewProbed = true;
    _failedAt.remove(url);
    // The channel list may have changed meanwhile.
    if (key == _keyFor(url)) {
      _storeGuide(key, _Guide(data.programs, DateTime.now()));
      epgRevision.value++;
    }
    return data.programs;
  } catch (_) {
    _failedAt[url] = DateTime.now();
    return null;
  } finally {
    control.close();
    if (identical(_downloads[url], download)) _downloads.remove(url);
  }
}

// Replaces a guide that is on screen already — so nobody is waiting, and it can
// take its time. Never throws.
Future<void> _refreshGuide(
  String url,
  String key,
  Map<String, int> scope, {
  bool gentle = true,
}) async {
  if (_downloads.containsKey(url)) {
    if (!gentle) _downloads[url]!.hurry();
    return;
  }
  if (gentle && _failedRecently(url)) return;
  try {
    await _downloadGuide(url, key, scope, gentle: gentle);
  } catch (_) {}
}

// Files [programs] (ordered, without overlaps) under each of the channel's
// names.
void _addToGuide(
  Map<String, List<EpgProgram>> guide,
  Iterable<String> names,
  List<EpgProgram> programs,
  int nowMs,
) {
  // Several channels of the feed can share a name. Better the one that says
  // what is on now (a source may have stopped updating the other), then the
  // one that has more to say.
  bool current(List<EpgProgram> l) => l.isNotEmpty && l.last.stopMs > nowMs;
  for (final name in names) {
    final existing = guide[name];
    if (existing == null ||
        (current(programs) == current(existing)
            ? programs.length > existing.length
            : current(programs))) {
      guide[name] = programs;
    }
  }
}

/// Builds a guide the way a download does, from display-names and programmes
/// per EPG channel id. Only for tests: the real input comes from the parser.
@visibleForTesting
Map<String, List<EpgProgram>> buildGuideForTest(
  Map<String, List<String>> displayNamesById,
  Map<String, List<EpgProgram>> programsById, {
  DateTime? now,
}) {
  final guide = <String, List<EpgProgram>>{};
  programsById.forEach((id, programs) {
    _addToGuide(
      guide,
      {for (final n in displayNamesById[id]!) ..._displayNameKeys(n)}
        ..remove(''),
      _withoutOverlaps(
        [...programs]..sort((a, b) => a.startMs.compareTo(b.startMs)),
      ),
      (now ?? DateTime.now()).millisecondsSinceEpoch,
    );
  });
  return guide;
}

/// Trims each programme so it ends no later than the next one starts, and
/// drops exact duplicates. Feeds are not always consistent — iptvx.one has
/// overlaps on about one channel in twelve (a show running a few minutes past
/// the next one's start, or a short news slot nested inside a film). Left as
/// is, those draw as blocks stacked on top of each other in the grid, and "what
/// is on now" depends on which of the two happens to come first. [sorted] must
/// be ordered by start.
List<EpgProgram> _withoutOverlaps(List<EpgProgram> sorted) {
  final out = <EpgProgram>[];
  for (final p in sorted) {
    if (out.isNotEmpty) {
      final prev = out.last;
      if (p.startMs == prev.startMs) {
        // Same slot listed twice: a title beats none, then the longer wins.
        final better = prev.title.isEmpty != p.title.isEmpty
            ? p.title.isNotEmpty
            : p.stopMs > prev.stopMs;
        if (better) out[out.length - 1] = p;
        continue;
      }
      if (p.startMs < prev.stopMs) {
        out[out.length - 1] = EpgProgram.at(
          prev.startMs,
          p.startMs,
          prev.title,
        );
      }
    }
    out.add(p);
  }
  return out;
}

// Matches quality markers even when glued to the name (e.g. "ТВ HD", "ТВHD").
final _qualityStripRegex = RegExp(
  r'(uhd|fhd|hd|4k|2k|sd)',
  caseSensitive: false,
);

/// Programmes for a channel, with an HD->base fallback: if the exact (loose)
/// name has no programmes, retry with quality markers stripped, so HD channels
/// reuse the non-HD schedule when only that exists.
List<EpgProgram> epgProgramsFor(
  Map<String, List<EpgProgram>> guide,
  String channelName,
) {
  for (final k in _channelKeys(channelName)) {
    final p = guide[k];
    if (p != null && p.isNotEmpty) return p;
  }
  return const [];
}

/// Current "now playing" title for a channel, matched the same way as
/// [epgProgramsFor] so the catalog, the guide and the player agree.
String? epgNowTitleFor(Map<String, String> nowMap, String channelName) {
  for (final k in _channelKeys(channelName)) {
    final t = nowMap[k];
    if (t != null && t.isNotEmpty) return t;
  }
  return null;
}

// The copy on disk: a line saying which channels it was made for, then one line
// per channel — [names, [start, stop, title, start, stop, title, …]], times in
// seconds. Written and read line by line: as one piece of JSON the week took
// several hundred megabytes for a moment.
Future<({_Guide guide, String scope})?> _readGuideFile(String path) async {
  try {
    final file = File(path);
    if (!file.existsSync()) return null;
    final at = file.lastModifiedSync();
    final now = DateTime.now().millisecondsSinceEpoch;
    final guide = <String, List<EpgProgram>>{};
    String? scope;
    await for (final line in file
        .openRead()
        .transform(utf8.decoder)
        .transform(const LineSplitter())) {
      final data = jsonDecode(line);
      if (scope == null) {
        scope = data['scope'] as String;
        continue;
      }
      final flat = data[1] as List;
      _addToGuide(guide, (data[0] as List).cast<String>(), [
        for (var i = 0; i < flat.length; i += 3)
          EpgProgram.at(
            (flat[i] as int) * 1000,
            (flat[i + 1] as int) * 1000,
            flat[i + 2] as String,
          ),
      ], now);
    }
    if (scope == null || guide.isEmpty) return null;
    return (guide: _Guide(guide, at), scope: scope);
  } catch (_) {
    return null;
  }
}

void _writeGuideFile(
  String path,
  String scopeKey,
  Map<String, List<String>> names,
  Map<String, List<EpgProgram>> programs,
) {
  try {
    final tmp = File('$path.tmp')..parent.createSync(recursive: true);
    final out = tmp.openSync(mode: FileMode.write);
    try {
      out.writeStringSync('${jsonEncode({'scope': scopeKey})}\n');
      programs.forEach((id, list) {
        final line = jsonEncode([
          names[id],
          [
            for (final p in list) ...[
              p.startMs ~/ 1000,
              p.stopMs ~/ 1000,
              p.title,
            ],
          ],
        ]);
        out.writeStringSync('$line\n');
      });
      out.flushSync();
    } finally {
      out.closeSync();
    }
    // Rename is atomic: a box killed mid-write must not leave a truncated
    // cache that decodes to nothing and costs another 40 MB download.
    tmp.renameSync(path);
    // Up to 1.8.10 every change of the playlist left a file of 30 MB behind.
    for (final f in tmp.parent.listSync()) {
      final name = f.path.substring(f.path.lastIndexOf('/') + 1);
      if (f is File && name.startsWith('epg_guide_v2_')) f.deleteSync();
    }
  } catch (_) {}
}

typedef _ParseArgs = ({
  String url,
  String path,
  Map<String, int> scope,
  String scopeKey,
  SendPort control,
});

// Isolate: download and parse the programmes of the user's channels, from as
// far back as each of them needs to now+36h, and leave a copy on disk.
Future<({Map<String, List<EpgProgram>> programs, int skewMs})>
_parseAllPrograms(_ParseArgs args) async {
  // Whoever starts to wait for the guide says so here.
  var fast = false;
  final control = ReceivePort()..listen((_) => fast = true);
  args.control.send(control.sendPort);
  final client = http.Client();
  try {
    final response = await client
        .send(http.Request('GET', Uri.parse(args.url)))
        .timeout(_connectTimeout);
    if (response.statusCode != 200) {
      throw Exception('Failed to download EPG: ${response.statusCode}');
    }
    // How far this device's clock is off, measured against the server's. Used
    // to pick the right "now" programme even on a box with a bad clock.
    var skewMs = 0;
    final serverDate = response.headers['date'];
    if (serverDate != null) {
      try {
        skewMs = HttpDate.parse(serverDate)
            .toUtc()
            .difference(DateTime.now().toUtc())
            .inMilliseconds;
      } catch (_) {}
    }
    // A slow line is fine; a line that stops delivering altogether fails the
    // download (and leaves the disk copy in use) instead of hanging it.
    final bytes = unzipped(
      throttled(
        response.stream.timeout(_idleTimeout),
        _gentleBytesPerSec,
        hurry: () => fast,
      ),
    );
    // The window is centred on corrected "now", so a wrong clock can't shift
    // the retained programmes out from under the guide.
    final nowMs = DateTime.now().millisecondsSinceEpoch + skewMs;
    final upper = nowMs + 36 * 3600 * 1000;
    final names = <String, List<String>>{};
    final lower = <String, int>{};
    final programs = <String, List<EpgProgram>>{};
    // News and serials repeat all week: one copy of each title will do.
    final titles = <String, String>{};
    final current = StringBuffer();
    var complete = false;
    await for (final line in bytes
        // One broken letter must not cost the whole guide.
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())) {
      current.writeln(line);
      if (line.contains('</channel>')) {
        final block = current.toString();
        current.clear();
        final id = _channelIdRegex.firstMatch(block)?.group(1);
        if (id == null) continue;
        final keys = <String>{};
        var past = 0;
        for (final dn in _displayNameRegex.allMatches(block)) {
          final name = (dn.group(1) ?? '').replaceAll(_tagRegex, '');
          for (final k in _displayNameKeys(name)) {
            final hours = args.scope[k];
            if (hours == null) continue;
            keys.add(k);
            past = max(past, hours);
          }
        }
        if (keys.isEmpty) continue;
        names[id] = keys.toList();
        lower[id] = nowMs - past * 3600 * 1000;
      } else if (line.contains('</programme>')) {
        final block = current.toString();
        current.clear();
        final ch = _progChannelRegex.firstMatch(block)?.group(1);
        // Not one of the user's channels — skip before any further regex work.
        final from = lower[ch];
        if (ch == null || from == null) continue;
        final sm = _progStartRegex.firstMatch(block);
        final em = _progStopRegex.firstMatch(block);
        if (sm == null || em == null) continue;
        final start = _parseXmltvTime(sm.group(1)!, sm.group(2));
        final stop = _parseXmltvTime(em.group(1)!, em.group(2));
        final sMs = start.millisecondsSinceEpoch;
        final eMs = stop.millisecondsSinceEpoch;
        if (eMs <= from || sMs >= upper || eMs <= sMs) continue;
        final title = unescapeXml(
          (_titleRegex.firstMatch(block)?.group(1) ?? '').replaceAll(
            _tagRegex,
            '',
          ),
        ).trim();
        (programs[ch] ??= []).add(
          EpgProgram.at(sMs, eMs, titles[title] ??= title),
        );
      } else if (line.contains('</tv>')) {
        complete = true;
      }
    }
    // A connection cut half-way can look like the end of the file. Half a guide
    // must not replace the whole one.
    if (!complete) throw Exception('EPG cut short');
    final guide = <String, List<EpgProgram>>{};
    for (final id in programs.keys.toList()) {
      final list = _withoutOverlaps(
        programs[id]!..sort((a, b) => a.startMs.compareTo(b.startMs)),
      );
      programs[id] = list;
      _addToGuide(guide, names[id]!, list, nowMs);
    }
    if (guide.isEmpty) throw Exception('EPG has none of the channels');
    _writeGuideFile(args.path, args.scopeKey, names, programs);
    return (programs: guide, skewMs: skewMs);
  } finally {
    client.close();
    control.close();
  }
}

/// Refreshes the global "now playing" map (normalized name -> current title).
/// Derived from the shared guide cache — no separate download/parse. The derive
/// always runs (it's cheap: just scanning the in-memory guide) so the catalog
/// marquee reflects the *current* programme, not a stale snapshot. Gentle: a
/// channel may be opened long before the first download is through.
Future<void> refreshNowPlaying(String epgUrl) async {
  final url = epgUrl.trim();
  if (url.isEmpty) return;
  try {
    final guide = await fetchAllPrograms(url, gentle: true);
    nowPlaying.value = _deriveNowPlaying(guide);
    nowPlayingAt = DateTime.now();
  } catch (_) {}
}

// Picks the currently-airing title per channel from the parsed guide.
Map<String, String> _deriveNowPlaying(Map<String, List<EpgProgram>> guide) {
  final now = epgNow();
  final out = <String, String>{};
  guide.forEach((name, programs) {
    final title = epgProgramAt(programs, now)?.title ?? '';
    if (title.isNotEmpty) out[name] = title;
  });
  return out;
}

/// A single EPG programme (times in UTC). Kept as plain numbers: there are
/// hundreds of thousands of them.
class EpgProgram {
  final int startMs;
  final int stopMs;
  final String title;
  EpgProgram(DateTime start, DateTime stop, this.title)
    : startMs = start.millisecondsSinceEpoch,
      stopMs = stop.millisecondsSinceEpoch;
  const EpgProgram.at(this.startMs, this.stopMs, this.title);

  DateTime get start =>
      DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true);
  DateTime get stop => DateTime.fromMillisecondsSinceEpoch(stopMs, isUtc: true);
}

// Index of the first programme that ends after [ms]; [programs] are ordered and
// don't overlap.
int _firstEndingAfter(List<EpgProgram> programs, int ms) {
  var lo = 0, hi = programs.length;
  while (lo < hi) {
    final mid = (lo + hi) >> 1;
    programs[mid].stopMs > ms ? hi = mid : lo = mid + 1;
  }
  return lo;
}

/// What is on at [t], or null.
EpgProgram? epgProgramAt(List<EpgProgram> programs, DateTime t) {
  final ms = t.millisecondsSinceEpoch;
  final i = _firstEndingAfter(programs, ms);
  return i < programs.length && programs[i].startMs <= ms ? programs[i] : null;
}

/// The programmes that are on at some moment between [from] and [to].
List<EpgProgram> epgProgramsBetween(
  List<EpgProgram> programs,
  DateTime from,
  DateTime to,
) {
  final end = to.millisecondsSinceEpoch;
  final first = _firstEndingAfter(programs, from.millisecondsSinceEpoch);
  var last = first;
  while (last < programs.length && programs[last].startMs < end) {
    last++;
  }
  return programs.sublist(first, last);
}

final _channelIdRegex = RegExp(r'<channel id="([^"]+)"');
final _progChannelRegex = RegExp(r'channel="([^"]+)"');
final _progStartRegex = RegExp(r'start="(\d{14})\s*([+\-]\d{4})?"');
final _progStopRegex = RegExp(r'stop="(\d{14})\s*([+\-]\d{4})?"');
final _titleRegex = RegExp(r'<title[^>]*>(.*?)</title>', dotAll: true);

/// Programmes for one channel, taken from the shared guide cache.
///
/// The guide is downloaded and parsed once per source (see [fetchAllPrograms]),
/// so opening the archive on a second channel costs a map lookup instead of
/// another EPG download — that used to be a full re-download and re-parse of
/// the feed for every channel the user opened.
Future<List<EpgProgram>> fetchPrograms(
  String epgUrl,
  String channelName,
) async {
  final guide = await fetchAllPrograms(epgUrl);
  return epgProgramsFor(guide, channelName);
}

DateTime _parseXmltvTime(String digits, String? tz) {
  var dt = DateTime.utc(
    int.parse(digits.substring(0, 4)),
    int.parse(digits.substring(4, 6)),
    int.parse(digits.substring(6, 8)),
    int.parse(digits.substring(8, 10)),
    int.parse(digits.substring(10, 12)),
    int.parse(digits.substring(12, 14)),
  );
  if (tz != null && tz.length == 5) {
    final sign = tz[0] == '-' ? -1 : 1;
    final offMinutes =
        int.parse(tz.substring(1, 3)) * 60 + int.parse(tz.substring(3, 5));
    dt = dt.subtract(Duration(minutes: sign * offMinutes));
  }
  return dt;
}

final _entityRegex = RegExp(r'&(#[xX][0-9a-fA-F]{1,6}|#\d{1,7}|\w{2,6});');
const _entities = {
  'amp': '&', 'lt': '<', 'gt': '>', 'quot': '"', 'apos': "'", 'nbsp': ' ',
  'laquo': '«', 'raquo': '»', 'ndash': '–', 'mdash': '—', 'hellip': '…',
};

/// Twice, because some titles come escaped twice ("&amp;#039;").
String unescapeXml(String s) {
  for (var pass = 0; pass < 2 && s.contains('&'); pass++) {
    s = s.replaceAllMapped(_entityRegex, (m) {
      final e = m.group(1)!;
      if (e[0] != '#') return _entities[e] ?? m.group(0)!;
      final hex = e[1] == 'x' || e[1] == 'X';
      final code = int.parse(e.substring(hex ? 2 : 1), radix: hex ? 16 : 10);
      final valid = code > 31 && code < 0x110000 && (code & 0xfff800) != 0xd800;
      return valid ? String.fromCharCode(code) : ' ';
    });
  }
  return s;
}

Map<String, String> _parseLogos(String xml) {
  final map = <String, String>{};
  for (final block in _channelBlockRegex.allMatches(xml)) {
    final content = block.group(1)!;
    final icon = _iconRegex.firstMatch(content)?.group(1);
    if (icon == null || icon.isEmpty) continue;
    for (final dn in _displayNameRegex.allMatches(content)) {
      final raw = (dn.group(1) ?? '').replaceAll(_tagRegex, '');
      final key = normalizeChannelName(raw);
      if (key.isNotEmpty) map.putIfAbsent(key, () => icon);
    }
  }
  return map;
}
