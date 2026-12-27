import 'dart:math';

/// Kept in place of a position for a film seen to its end.
const seenToTheEnd = -1;

/// Less than this is a glance, not watching.
const _glance = 30;

/// What to remember about a film that is being left at [at]: the second,
/// [seenToTheEnd], or null for "leave what is there".
int? placeToKeep({
  required Duration at,
  required Duration length,
  required bool ended,
  required bool seenBefore,
  bool movingOn = false,
}) {
  // With only the credits left it has been seen.
  final left = (length - at).inSeconds;
  final credits =
      length > const Duration(minutes: 5) &&
      (left < length.inSeconds * 0.04 ||
          (length > const Duration(minutes: 10) && left < 120) ||
          // Called off by the viewer, on to the next episode.
          (movingOn && left < length.inSeconds * 0.15));
  if (ended || credits) return seenToTheEnd;
  if (seenBefore && at.inSeconds < _glance) return null;
  return at.inSeconds;
}

/// How far a film was watched.
class FilmPlace {
  /// The second, or [seenToTheEnd].
  final int seconds;

  /// Of the whole film; 0 = not known.
  final int length;

  /// When, in seconds since 1970.
  final int at;

  const FilmPlace({required this.seconds, required this.length, required this.at});

  bool get seen => seconds == seenToTheEnd;
  bool get halfway => seconds >= _glance;

  /// From 0 to 1; null when there is nothing to show.
  double? get part => seen
      ? 1
      : halfway && length > 0
      ? min(1, seconds / length)
      : null;
}

/// Which episode the viewer goes on with: the one watched last, or the one
/// after it. Null when the season is over.
int? episodeToGoOn(List<FilmPlace?> places) {
  int? last;
  for (final (i, p) in places.indexed) {
    if (p == null || !(p.seen || p.halfway)) continue;
    if (last == null || p.at >= places[last]!.at) last = i;
  }
  if (last == null) return places.isEmpty ? null : 0;
  if (!places[last]!.seen) return last;
  if (last + 1 < places.length) return last + 1;
  final leftOut = places.indexWhere((p) => p == null || !p.seen);
  return leftOut < 0 ? null : leftOut;
}
