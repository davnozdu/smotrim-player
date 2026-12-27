import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/film_place.dart';

// What is remembered about a film when the viewer leaves it.

void main() {
  const film = Duration(minutes: 90);
  int place(
    Duration at, {
    Duration length = film,
    bool ended = false,
    bool seen = false,
  }) => placeToKeep(at: at, length: length, ended: ended, seenBefore: seen);

  test('the second it was left at', () {
    expect(place(const Duration(minutes: 40, seconds: 7)), 2407);
  });

  test('to the end, or to the credits, is seen', () {
    expect(place(film, ended: true), seenToTheEnd);
    expect(place(const Duration(minutes: 87)), seenToTheEnd);
    expect(place(const Duration(minutes: 85)), 85 * 60);
  });

  test('a clip or a film of unknown length has no credits', () {
    const clip = Duration(minutes: 3);
    expect(place(const Duration(seconds: 178), length: clip), 178);
    expect(place(const Duration(minutes: 80), length: Duration.zero), 4800);
  });

  test('a look into a film already seen changes nothing', () {
    expect(place(const Duration(seconds: 12), seen: true), seenToTheEnd);
    expect(place(const Duration(minutes: 2), seen: true), 120);
  });
}
