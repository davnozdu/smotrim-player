import 'dart:math';

import 'package:open_tv/models/channel.dart';

/// Another stream of a channel. [exact]: the names differ in quality marks
/// only ("НТВ" / "НТВ HD orig"), so it is certainly the same channel.
/// [quality] grows with the weight of the stream, see [StreamName].
typedef SameStream = ({Channel channel, bool exact, int quality});

/// A channel name taken apart. "Россия 1 +4 (Томск) HD 50" is the core
/// "россия1", number "1", shift 4, region "томск", quality 3.
class StreamName {
  final String core;
  final String numbers;
  final int shift;
  final String region;
  final int quality;
  const StreamName._(
    this.core,
    this.numbers,
    this.shift,
    this.region,
    this.quality,
  );

  // From the lightest stream to the heaviest.
  static const _marks = {
    'sd': 0, 'hd': 2, 'hevc': 2, 'h264': 2, 'h265': 2, 'fps': 3, '25fps': 2, //
    '50fps': 3, '60fps': 3, 'fhd': 4, 'orig': 5, 'original': 5, 'hdr': 6,
    'hdr10': 6, 'uhd': 6, '4k': 6, '8k': 7,
  };
  static const _unmarked = 1;
  static const _rates = {'25', '50', '60'};
  static final _brackets = RegExp(r'\(([^)]*)\)');
  // Not glued to a digit or a letter, so "1+1" is a name and not a shift.
  static final _shift = RegExp(r'(?:^|\s)([+-]\d{1,2})(?!\d)');
  static final _word = RegExp(r'[\p{L}\p{M}\p{N}+&]+', unicode: true);
  static final _digits = RegExp(r'\d+');

  factory StreamName.of(String name) {
    var s = name.toLowerCase().replaceAll('&amp;', '&');
    var region = '';
    if (s.contains('(')) {
      region = _brackets.allMatches(s).map((m) => m[1]!.trim()).join(' ');
      s = s.replaceAll(_brackets, ' ');
    }
    var shift = 0;
    final m = _shift.firstMatch(s);
    if (m != null) {
      shift = int.parse(m[1]!);
      s = s.replaceRange(m.start, m.end, ' ');
    }
    final core = StringBuffer();
    int? quality;
    var first = true;
    var afterMark = false;
    for (final w in _word.allMatches(s)) {
      final word = w[0]!;
      // A name may well begin with one: "HD Media".
      final mark = first ? null : _marks[word];
      first = false;
      if (mark != null) {
        quality = max(quality ?? 0, mark);
        afterMark = true;
      } else if (afterMark && _rates.contains(word)) {
        quality = max(quality!, word == '25' ? 0 : 3);
      } else {
        core.write(word);
        afterMark = false;
      }
    }
    final c = core.toString();
    return StreamName._(
      c,
      _digits.allMatches(c).map((d) => d[0]).join(','),
      shift,
      region,
      quality ?? _unmarked,
    );
  }

  /// How much of the two names is the same, 0…1, counted in letters.
  ///
  /// Numbers and the time shift have to be equal: "Матч! Футбол 1" and
  /// "Матч! Футбол 2" differ in one character, and are different channels.
  double likeness(StreamName o) {
    if (numbers != o.numbers || shift != o.shift) return 0;
    if (core == o.core) return core.isEmpty ? 0 : 1;
    final longest = max(core.length, o.core.length);
    final apart = (core.length - o.core.length).abs();
    if (1 - apart / longest < enough) return 0;
    return 1 - _distance(core, o.core) / longest;
  }

  /// Measured on the provider's playlist: below this, other channels creep in
  /// ("Первый канал" / "Пятый канал" is 0.73).
  static const enough = 0.85;

  static int _distance(String a, String b) {
    var prev = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final row = List<int>.filled(b.length + 1, i);
      for (var j = 1; j <= b.length; j++) {
        final same = a.codeUnitAt(i - 1) == b.codeUnitAt(j - 1);
        row[j] = min(
          min(row[j - 1], prev[j]) + 1,
          prev[j - 1] + (same ? 0 : 1),
        );
      }
      prev = row;
    }
    return prev[b.length];
  }
}

final _adult = RegExp(r'18\+|adult|xxx|porn|взросл|эротик|дорослих');

/// The other streams of [ch] among [all], best first: the same name, then the
/// same channel for another region, then names that are almost the same. Within
/// each, the lightest comes first — it is the likeliest to get through.
///
/// Works in slices: thousands of names must not make a slow box drop frames.
Future<List<SameStream>> sameChannelStreams(
  Channel ch,
  List<Channel> all, {
  bool Function(Channel c)? allowed,
  int limit = 6,
}) async {
  final me = StreamName.of(ch.name);
  final adult = _adult.hasMatch((ch.group ?? '').toLowerCase());
  final seen = {ch.url};
  final found = <({Channel channel, double score, int quality})>[];
  for (var i = 0; i < all.length; i++) {
    if (i % 300 == 299) await Future<void>.delayed(Duration.zero);
    final c = all[i];
    if (c.url == null || c.name.length < me.core.length * StreamName.enough) {
      continue;
    }
    final name = StreamName.of(c.name);
    var score = me.likeness(name);
    if (score < StreamName.enough) continue;
    if (score == 1 && me.region == name.region) score = 2;
    if (!adult && _adult.hasMatch((c.group ?? '').toLowerCase())) continue;
    if (allowed != null && !allowed(c)) continue;
    if (!seen.add(c.url)) continue;
    found.add((channel: c, score: score, quality: name.quality));
  }
  found.sort((a, b) {
    final byScore = b.score.compareTo(a.score);
    return byScore != 0 ? byScore : a.quality.compareTo(b.quality);
  });
  return [
    for (final f in found.take(limit)) 
      (channel: f.channel, exact: f.score == 2, quality: f.quality),
  ];
}
