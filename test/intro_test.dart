import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/intro.dart';

// The opening titles. One jump may be anything: only the same stretch, wound
// past in two different episodes, is taken for the titles. In doubt nothing is
// offered. Nothing is loaded or analysed for it.

void main() {
  late IntroWatch w;
  late List<Intro?> kept;
  const length = 1400;

  setUp(() {
    kept = [];
    w = IntroWatch(null, kept.add)..opened(1);
  });

  List<int> play(int from, int to) => [
    for (var s = from; s <= to; s++)
      if (w.tick(s, length)) s,
  ];

  // Episode [n], in which the viewer winds from one second to another.
  List<int> episode(int n, [int? from, int? to]) {
    w.opened(n);
    if (from == null) return play(0, 700);
    final before = play(0, from);
    w.jumped(from, to!);
    return [...before, ...play(to, 700)];
  }

  test('one jump proves nothing', () {
    episode(1, 65, 125);
    expect(kept.single!.sure, isFalse);
    expect(episode(2), isEmpty);
    expect(episode(3), isEmpty);
  });

  test('the same stretch in two episodes is the titles', () {
    expect(episode(1, 65, 125), isEmpty);
    expect(episode(2, 70, 128), isEmpty);
    expect(kept.last!.sure, isTrue);
    expect((kept.last!.from, kept.last!.to), (70, 128));
    final offered = episode(3);
    expect((offered.first, offered.last), (62, 82));
  });

  test('twice in one episode is not two episodes', () {
    episode(1, 65, 125);
    episode(1, 65, 125);
    expect(kept.last!.sure, isFalse);
    expect(episode(2), isEmpty);
  });

  test('both ends have to agree', () {
    for (final (from, to) in [(65, 145), (100, 125), (300, 360)]) {
      kept.clear();
      w = IntroWatch(null, kept.add);
      episode(1, 65, 125);
      episode(2, from, to);
      expect(kept.last!.sure, isFalse, reason: '$from-$to');
      expect(episode(3), isEmpty);
      // The newer one is what the next episode is compared with.
      episode(4, from, to);
      expect(kept.last!.sure, isTrue);
    }
  });

  test('titles at another time in every episode are never offered', () {
    final offered = [
      for (final (i, from) in [40, 190, 95, 260, 10, 130].indexed)
        ...episode(i + 1, from, from + 60),
    ];
    expect(offered, isEmpty);
    expect(kept.any((i) => i?.sure ?? false), isFalse);
  });

  test('looking for the place one had got to is not titles', () {
    // Seen before elsewhere: always from the start, to wherever it was.
    final offered = [
      for (final (i, to) in [120, 480, 65, 170, 900, 95].indexed)
        ...episode(i + 1, 5, to),
    ];
    expect(offered, isEmpty);
    expect(kept.any((i) => i?.sure ?? false), isFalse);
  });

  test('corrections belong to the same jump', () {
    play(0, 65);
    w.jumped(65, 145);
    play(145, 148);
    w.jumped(148, 138);
    play(138, 141);
    w.jumped(141, 131);
    play(131, 160);
    expect((kept.single!.from, kept.single!.to), (65, 131));
  });

  test('other jumps are not titles', () {
    for (final (from, to) in [(65, 75), (0, 600), (900, 960), (300, 200)]) {
      w.opened(from);
      w.jumped(from, to);
      play(to, to + 30);
    }
    expect(kept, isEmpty);
  });

  test('only the first jump of an episode counts', () {
    play(0, 65);
    w.jumped(65, 125);
    play(125, 300);
    w.jumped(300, 360);
    play(360, 400);
    expect(kept.single!.from, 65);
  });

  test('a clip has no titles', () {
    w.jumped(20, 60);
    for (var s = 60; s < 100; s++) {
      w.tick(s, 240);
    }
    expect(kept, isEmpty);
  });

  test('taken, it is offered in every episode, once', () {
    episode(1, 65, 125);
    episode(2, 65, 125);
    for (final n in [3, 4, 5]) {
      w.opened(n);
      play(0, 60);
      expect(w.take(), 125);
      expect(play(61, 90), isEmpty);
    }
    expect(kept.last!.sure, isTrue);
  });

  test('not wanted once, it is forgotten', () {
    episode(1, 65, 125);
    episode(2, 65, 125);
    expect(episode(3), isNotEmpty);
    expect(kept.last, isNull);
    expect(episode(4), isEmpty);
    expect(episode(5, 65, 125), isEmpty);
    expect(episode(6), isEmpty); // one jump proves nothing, again
  });

  test('an episode opened in the middle leaves it alone', () {
    episode(1, 65, 125);
    episode(2, 65, 125);
    final before = kept.length;
    w.opened(3);
    play(700, 900);
    expect(kept.length, before);
  });

  test('is stored and read back', () {
    episode(1, 65, 125);
    w = IntroWatch(Intro.fromJson(kept.last!.toJson()), kept.add);
    episode(1, 65, 125); // the same one, on another day
    expect(kept.last!.sure, isFalse);
    w = IntroWatch(Intro.fromJson(kept.last!.toJson()), kept.add);
    episode(2, 65, 125);
    w = IntroWatch(Intro.fromJson(kept.last!.toJson()), kept.add);
    expect(episode(3), isNotEmpty);
    for (final broken in [
      null,
      5,
      <int>[],
      [1],
      [65, 125],
      ['a', 'b', 'c', 'd'],
      [90, 20, 1, true],
    ]) {
      expect(Intro.fromJson(broken), isNull);
    }
  });
}
