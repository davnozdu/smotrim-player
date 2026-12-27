import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/film_place.dart';

// What is remembered about a film when the viewer leaves it, and which episode
// comes next.

void main() {
  const film = Duration(minutes: 90);
  int? place(
    Duration at, {
    Duration length = film,
    bool ended = false,
    bool seen = false,
    bool movingOn = false,
  }) => placeToKeep(
    at: at,
    length: length,
    ended: ended,
    seenBefore: seen,
    movingOn: movingOn,
  );

  test('the second it was left at', () {
    expect(place(const Duration(minutes: 40, seconds: 7)), 2407);
  });

  test('to the end, or to the credits, is seen', () {
    expect(place(film, ended: true), seenToTheEnd);
    expect(place(const Duration(minutes: 87)), seenToTheEnd);
    expect(place(const Duration(minutes: 85)), 85 * 60);
  });

  test('the credits of a short episode are two minutes', () {
    const episode = Duration(minutes: 23);
    expect(
      place(const Duration(minutes: 21, seconds: 10), length: episode),
      seenToTheEnd,
    );
    expect(place(const Duration(minutes: 20), length: episode), 1200);
  });

  test('going on to the next one during the credits is seen too', () {
    const episode = Duration(minutes: 23);
    const at = Duration(minutes: 20, seconds: 30);
    expect(place(at, length: episode), 1230);
    expect(place(at, length: episode, movingOn: true), seenToTheEnd);
    // Skipped, not watched.
    const early = Duration(minutes: 5);
    expect(place(early, length: episode, movingOn: true), 300);
  });

  test('a clip or a film of unknown length has no credits', () {
    const clip = Duration(minutes: 3);
    expect(place(const Duration(seconds: 178), length: clip), 178);
    expect(place(const Duration(minutes: 80), length: Duration.zero), 4800);
  });

  test('a look into a film already seen changes nothing', () {
    expect(place(const Duration(seconds: 12), seen: true), isNull);
    expect(place(const Duration(minutes: 2), seen: true), 120);
  });

  group('the episode to go on with', () {
    FilmPlace half(int at) => FilmPlace(seconds: 600, length: 1200, at: at);
    FilmPlace seen(int at) =>
        FilmPlace(seconds: seenToTheEnd, length: 1200, at: at);

    test('nothing watched: the first', () {
      expect(episodeToGoOn([null, null]), 0);
      expect(episodeToGoOn([]), isNull);
    });

    test('left halfway: that one', () {
      expect(episodeToGoOn([seen(1), half(2), null]), 1);
    });

    test('seen: the one after it', () {
      expect(episodeToGoOn([seen(1), seen(2), null]), 2);
    });

    test('the last one watched counts, not the furthest', () {
      expect(episodeToGoOn([null, half(9), null, seen(3), null]), 1);
      expect(episodeToGoOn([seen(9), null, null, half(3)]), 1);
    });

    test('a glance is not watching', () {
      const glance = FilmPlace(seconds: 8, length: 1200, at: 9);
      expect(episodeToGoOn([seen(1), null, null, glance]), 1);
    });

    test('the last one seen: what was left out, else nothing', () {
      expect(episodeToGoOn([seen(1), null, seen(3)]), 1);
      expect(episodeToGoOn([seen(1), seen(2)]), isNull);
    });
  });

  test('the part seen', () {
    expect(const FilmPlace(seconds: 300, length: 1200, at: 1).part, 0.25);
    expect(const FilmPlace(seconds: -1, length: 1200, at: 1).part, 1);
    expect(const FilmPlace(seconds: 300, length: 0, at: 1).part, isNull);
    expect(const FilmPlace(seconds: 8, length: 1200, at: 1).part, isNull);
  });
}
