import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:open_tv/backend/epg.dart';

void main() {
  test('a gentle download keeps to its speed and loses nothing', () {
    fakeAsync((async) {
      final got = <int>[];
      var done = false;
      throttled(
        Stream.fromIterable([
          for (var i = 0; i < 10; i++) List.filled(100 * 1024, i),
        ]),
        200 * 1024,
      ).listen(got.addAll, onDone: () => done = true);
      async.elapse(const Duration(seconds: 2));
      expect(got.length, inInclusiveRange(400 * 1024, 500 * 1024));
      expect(done, isFalse);
      async.elapse(const Duration(seconds: 4));
      expect(got.length, 1000 * 1024);
      expect(done, isTrue);
    });
  });
}
