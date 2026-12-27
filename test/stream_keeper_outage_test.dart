import 'dart:async';

import 'package:flutter_test/flutter_test.dart';

import 'support/live_provider.dart';

// The keeper while nothing comes from the provider. Apart from the other tests
// because these take their time.

void main() {
  final bench = KeeperBench();

  test('a segment that stops coming is asked for again', () async {
    bench.provider.hangOnce.add(bench.provider.last - 2);
    final v = bench.open();
    final began = Stopwatch()..start();
    await v.watch(until: 6);
    expect(v.seen, inARow(v.seen.first, 6));
    expect(began.elapsed.inSeconds, inInclusiveRange(4, 5));
  });

  test('while the provider is away the player just waits', () async {
    final v = bench.open();
    await v.watch(until: 6);
    bench.provider.down = true;
    // As long as the playlist: whatever was missed can still be fetched.
    final back = Timer(const Duration(milliseconds: 4500), () {
      bench.provider.down = false;
    });
    addTearDown(back.cancel);
    await v.watch(until: 14); // expects a 200 every time
    expect(v.seen, inARow(v.seen.first, 14));
    expect(v.lastText.split('#EXTM3U').length, 2);
    expect(bench.trouble, [true, false]);
  });

  test('for long as well, and it hears that somebody is there', () async {
    final v = bench.open();
    await v.watch(until: 6);
    bench.provider.down = true;
    final back = Timer(const Duration(seconds: 13), () {
      bench.provider.down = false;
    });
    addTearDown(back.cancel);
    await v.watch(until: 10);
    // The player takes 8 s without a byte for a dead connection.
    expect(v.longestSilence.inMilliseconds, lessThan(5000));
    expect(v.breaks.length, 1); // what was aired meanwhile is lost
  });
}
