import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:matterleast/data/db/throttled_watch.dart';

void main() {
  test('paused, it fetches nothing; resumed, it answers all changes once', () {
    fakeAsync((clock) {
      final changes = StreamController<void>();
      var fetched = 0;
      final seen = <int>[];
      final sub = throttledWatch(
        changes.stream,
        () async => ++fetched,
        interval: const Duration(milliseconds: 100),
        restWhenPaused: true,
      ).listen(seen.add);
      clock.elapse(const Duration(seconds: 1));
      expect(seen, [1]);

      sub.pause();
      for (var i = 0; i < 5; i++) {
        changes.add(null);
        clock.elapse(const Duration(seconds: 1));
      }
      expect(fetched, 1);

      sub.resume();
      clock.elapse(const Duration(seconds: 1));
      expect(seen, [1, 2]);

      sub.pause();
      clock.elapse(const Duration(seconds: 1));
      sub.resume();
      clock.elapse(const Duration(seconds: 1));
      expect(fetched, 2);
      unawaited(sub.cancel());
      unawaited(changes.close());
      clock.flushMicrotasks();
    });
  });
}
