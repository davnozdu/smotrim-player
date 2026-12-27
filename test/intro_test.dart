import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/intro.dart';

// The opening titles: what the viewer winds past in one episode is offered to
// be skipped in the next. Nothing is loaded or analysed for it.

void main() {
  late IntroWatch w;
  late List<Intro?> kept;
  const length = 1400;

  setUp(() {
    kept = [];
    w = IntroWatch(null, kept.add);
  });

  void play(int from, int to) {
    for (var s = from; s <= to; s++) {
      w.tick(s, length);
    }
  }

  void learn() {
    play(0, 65);
    w.jumped(65, 125);
    play(125, 145);
    w.opened();
  }

  test('a jump over the titles is remembered', () {
    learn();
    expect(kept.single!.from, 65);
    expect(kept.single!.to, 125);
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
      w.opened();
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

  test('the next episode offers to skip them, for a short while', () {
    learn();
    final offered = [
      for (var s = 0; s < 300; s++)
        if (w.tick(s, length)) s,
    ];
    expect(offered.first, 57);
    expect(offered.last, 77);
  });

  test('taken once, it is not offered again in this episode', () {
    learn();
    play(0, 60);
    expect(w.take(), 125);
    expect(w.tick(61, length), isFalse);
    w.opened();
    play(0, 59);
    expect(w.tick(60, length), isTrue);
  });

  test('ignored in two episodes, it is forgotten', () {
    learn();
    play(0, 300);
    expect(kept.last, isNotNull);
    w.opened();
    play(0, 300);
    expect(kept.last, isNull);
    w.opened();
    play(0, 59);
    expect(w.tick(60, length), isFalse);
  });

  test('wound past by hand elsewhere, the new place replaces the old', () {
    learn();
    play(0, 200);
    w.jumped(200, 260);
    play(260, 290);
    expect((kept.last!.from, kept.last!.to), (200, 260));
  });

  test('an episode opened in the middle leaves it alone', () {
    learn();
    final before = kept.length;
    play(700, 900);
    expect(kept.length, before);
  });

  test('is stored and read back', () {
    learn();
    final back = Intro.fromJson(kept.single!.toJson())!;
    expect((back.from, back.to), (65, 125));
    for (final broken in [null, 5, <int>[], [1], ['a', 'b', 'c']]) {
      expect(Intro.fromJson(broken), isNull);
    }
  });
}
