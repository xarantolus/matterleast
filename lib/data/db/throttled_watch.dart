import 'dart:async';

/// [fetch]'s result now, and again after [changes], but never more than once
/// per [interval]: changes inside the interval are answered together at its
/// end. A sync writes many times a second, and each answer is a query, a copy
/// across isolates and a rebuild of whatever shows it. With
/// [restWhenPaused] it fetches nothing while paused and answers the changes
/// from then together on resume.
Stream<T> throttledWatch<T>(
  Stream<Object?> changes,
  Future<T> Function() fetch, {
  required Duration interval,
  bool restWhenPaused = false,
}) {
  late final StreamController<T> out;
  StreamSubscription<Object?>? subscription;
  Timer? cooldown;
  var dirty = false;
  var running = false;
  var paused = false;
  var closed = false;

  late final Future<void> Function() run;

  void runIfDue() {
    if (dirty && cooldown == null && !running && !paused && !closed) {
      unawaited(run());
    }
  }

  run = () async {
    dirty = false;
    running = true;
    cooldown = Timer(interval, () {
      cooldown = null;
      runIfDue();
    });
    try {
      final value = await fetch();
      if (!closed) out.add(value);
    } on Object catch (error, stack) {
      if (!closed) out.addError(error, stack);
    }
    running = false;
    runIfDue();
  };

  out = StreamController<T>(
    onListen: () {
      subscription = changes.listen((_) {
        dirty = true;
        runIfDue();
      }, onError: out.addError);
      unawaited(run());
    },
    onPause: () => paused = restWhenPaused,
    onResume: () {
      paused = false;
      runIfDue();
    },
    onCancel: () async {
      closed = true;
      cooldown?.cancel();
      await subscription?.cancel();
      await out.close();
    },
  );
  return out.stream;
}
