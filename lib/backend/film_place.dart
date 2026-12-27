/// Kept in place of a position for a film seen to its end.
const seenToTheEnd = -1;

/// What to remember about a film that is being left at [at]: the second, or
/// [seenToTheEnd].
int placeToKeep({
  required Duration at,
  required Duration length,
  required bool ended,
  required bool seenBefore,
}) {
  // With only the credits left it has been seen.
  final credits = length > const Duration(minutes: 5) && at > length * 0.96;
  if (ended || credits) return seenToTheEnd;
  if (seenBefore && at < const Duration(seconds: 30)) return seenToTheEnd;
  return at.inSeconds;
}
