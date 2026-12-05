import 'dart:async';

import 'package:flowx/flowx.dart';
import 'package:test/test.dart';

class _Lifecycle implements FlowLifecycle {
  bool _disposed = false;
  final List<void Function()> _cleanups = [];

  @override
  bool get isDisposed => _disposed;

  @override
  void addCleanup(void Function() action) => _cleanups.add(action);

  void dispose() {
    _disposed = true;
    for (final c in _cleanups) {
      c();
    }
  }
}

/// How [future] settled within [limit]: 'completed', 'threw <Type>', or
/// 'never settled'.
Future<String> settle(FutureOr<void> Function() run,
        {Duration limit = const Duration(seconds: 1)}) =>
    Future.sync(run)
        .then((_) => 'completed')
        .catchError((Object e) => 'threw ${e.runtimeType}')
        .timeout(limit, onTimeout: () => 'never settled');

Flow<int> after(Duration delay, [List<int> values = const [1]]) =>
    flow<int>((c) async {
      await Future<void>.delayed(delay);
      values.forEach(c.emit);
    });

Duration ms(int n) => Duration(milliseconds: n);

class _Pending implements Exception {}

void main() {
  group('an awaited collect under a CancellationSignal', () {
    test(
        'C1: throws CancellationException when the signal is cancelled '
        'during the collection', () async {
      final signal = CancellationSignal();
      Timer(ms(50), signal.cancel);
      final watch = Stopwatch()..start();

      final result = await settle(() => runWithCancellationSignal(
          signal, () => after(ms(300)).collect((_) {})));

      expect(result, 'threw CancellationException');
      expect(watch.elapsedMilliseconds, lessThan(200));
    });

    test(
        'C2: throws at once, without starting the flow, when the signal is '
        'already cancelled', () async {
      final signal = CancellationSignal()..cancel();
      var started = false;

      final result = await settle(() => runWithCancellationSignal(
          signal,
          () => flow<int>((c) {
                started = true;
                c.emit(1);
              }).collect((_) {})));

      expect(result, 'threw CancellationException');
      expect(started, isFalse);
    });

    test('runs finally, and the code after the await does not run', () async {
      final signal = CancellationSignal();
      Timer(ms(20), signal.cancel);
      final steps = <String>[];

      await runWithCancellationSignal(signal, () async {
        try {
          await after(ms(300)).collect((_) {});
          steps.add('after await');
        } on CancellationException {
          steps.add('cancelled: ${signal.isCancelled}');
        } finally {
          steps.add('finally');
        }
      });

      expect(steps, ['cancelled: true', 'finally']);
    });

    test('catchError does not handle the cancellation', () async {
      final signal = CancellationSignal();
      Timer(ms(20), signal.cancel);
      final handled = <Object>[];

      final result = await settle(() => runWithCancellationSignal(
            signal,
            () => flow<int>((c) async {
              // A nested awaited collect, cancelled with the outer signal.
              await after(ms(300)).collect(c.emit);
            }).catchError((e, _) => handled.add(e)).collect((_) {}),
          ));

      expect(result, 'threw CancellationException');
      expect(handled, isEmpty);
    });

    test('catchError still handles an ordinary error', () async {
      final handled = <Object>[];
      final result = await settle(() => flow<int>((c) => throw StateError('x'))
          .catchError((e, _) => handled.add(e))
          .collect((_) {}));

      expect(result, 'completed');
      expect(handled.single, isA<StateError>());
    });

    test('retryWhen does not retry a cancelled collection', () async {
      final signal = CancellationSignal();
      Timer(ms(20), signal.cancel);
      var attempts = 0;

      final result = await settle(() => runWithCancellationSignal(
            signal,
            () => flow<int>((c) async {
              attempts++;
              await after(ms(300)).collect(c.emit);
            }).retryWhen((_, __) => true).collect((_) {}),
          ));

      expect(result, 'threw CancellationException');
      expect(attempts, 1);
    });

    test('launchIn: disposing the lifecycle mid-collection leaks no error',
        () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final lifecycle = _Lifecycle();
        after(ms(300)).launchIn(lifecycle);
        await Future<void>.delayed(ms(20));
        lifecycle.dispose();
        await Future<void>.delayed(ms(400));
      }, (e, _) => errors.add(e));

      expect(errors, isEmpty);
    });

    test('a finished collect leaves no listener on the signal', () async {
      final signal = CancellationSignal();
      var cancelledAfterward = false;
      await runWithCancellationSignal(signal, () async {
        await flow<int>((c) => c.emit(1)).collect((_) {});
      });
      // Cancelling later must not reach the finished collection: no throw,
      // no late error.
      await runZonedGuarded(() async {
        signal.cancel();
        cancelledAfterward = true;
        await Future<void>.delayed(ms(10));
      }, (e, _) => fail('late error: $e'));

      expect(cancelledAfterward, isTrue);
    });

    test('onCancel returns a function that unregisters the listener', () {
      final signal = CancellationSignal();
      var calls = 0;
      final unregister = signal.onCancel(() => calls++);
      signal.onCancel(() => calls += 10);

      unregister();
      signal.cancel();

      expect(calls, 10);
    });
  });

  group('timeout', () {
    test('T1: a slow upstream times out with TimeoutCancellationException',
        () async {
      final watch = Stopwatch()..start();
      final result =
          await settle(() => after(ms(400)).timeout(ms(100)).collect((_) {}));

      expect(result, 'threw TimeoutCancellationException');
      expect(watch.elapsedMilliseconds, inInclusiveRange(90, 250));
    });

    test(
        'T1b: on timeout the upstream is cancelled: its signal fires and '
        'what it emits afterwards is dropped', () async {
      CancellationSignal? upstreamSignal;
      final values = <int>[];
      final f = flow<int>((c) async {
        upstreamSignal = currentCancellationSignal();
        await Future<void>.delayed(ms(300));
        c.emit(1);
      }).timeout(ms(100));

      final result = await settle(() => f.collect(values.add));
      await Future<void>.delayed(ms(300));

      expect(result, 'threw TimeoutCancellationException');
      expect(upstreamSignal, isNotNull);
      expect(upstreamSignal!.isCancelled, isTrue);
      expect(values, isEmpty);
    });

    test(
        'T1b: a cooperative upstream (a nested collect) stops at the '
        'timeout', () async {
      var reachedEnd = false;
      final f = flow<int>((c) async {
        await after(ms(300)).collect(c.emit);
        reachedEnd = true;
      }).timeout(ms(100));

      final result = await settle(() => f.collect((_) {}));
      await Future<void>.delayed(ms(400));

      expect(result, 'threw TimeoutCancellationException');
      expect(reachedEnd, isFalse);
    });

    test('T2/B4: an upstream that ends in time completes, with no late error',
        () async {
      final errors = <Object>[];
      final values = <int>[];
      final result = await runZonedGuarded(
          () =>
              settle(() => after(ms(20)).timeout(ms(100)).collect(values.add)),
          (e, _) => errors.add(e));
      await Future<void>.delayed(ms(200));

      expect(result, 'completed');
      expect(values, [1]);
      expect(errors, isEmpty);
    });

    test('T3: the same flow can be collected again', () async {
      final f = after(ms(300)).timeout(ms(100));
      expect(await settle(() => f.collect((_) {})),
          'threw TimeoutCancellationException');

      final watch = Stopwatch()..start();
      expect(await settle(() => f.collect((_) {})),
          'threw TimeoutCancellationException');
      expect(watch.elapsedMilliseconds, greaterThanOrEqualTo(90));

      final fast = after(ms(10)).timeout(ms(100));
      expect(await settle(() => fast.collect((_) {})), 'completed');
      expect(await settle(() => fast.collect((_) {})), 'completed');
    });

    test(
        'T4: the timeout is per value: a steady emitter outlasting it '
        'completes', () async {
      final values = <int>[];
      final f = flow<int>((c) async {
        for (var i = 0; i < 8; i++) {
          await Future<void>.delayed(ms(60));
          c.emit(i);
        }
      }).timeout(ms(100));

      final result = await settle(() => f.collect(values.add),
          limit: const Duration(seconds: 2));

      expect(result, 'completed');
      expect(values, [0, 1, 2, 3, 4, 5, 6, 7]);
    });

    test('T5: catchError handles the timeout and the collection completes',
        () async {
      final caught = <Object>[];
      final result = await settle(() => after(ms(400))
          .timeout(ms(100))
          .catchError((e, _) => caught.add(e))
          .collect((_) {}));

      expect(result, 'completed');
      expect(caught.single, isA<TimeoutCancellationException>());
    });

    test('T6: disposing a launchIn before the timeout leaks no error',
        () async {
      final errors = <Object>[];
      final values = <int>[];
      await runZonedGuarded(() async {
        final lifecycle = _Lifecycle();
        after(ms(400))
            .timeout(ms(100))
            .onEach(values.add)
            .catchError((e, _) => errors.add(e))
            .launchIn(lifecycle);
        await Future<void>.delayed(ms(30));
        lifecycle.dispose();
        await Future<void>.delayed(ms(500));
      }, (e, _) => errors.add(e));

      expect(errors, isEmpty);
      expect(values, isEmpty);
    });

    test('B5: onCompletion runs after a timeout-wrapped flow ends', () async {
      Object? completion = 'not run';
      final result = await settle(() => after(ms(20))
          .timeout(ms(500))
          .onCompletion((e, _) => completion = e)
          .collect((_) {}));

      expect(result, 'completed');
      expect(completion, isNull);
    });

    test('B6: asStream ends after a timeout-wrapped flow ends', () async {
      final values = await after(ms(20), [1, 2])
          .timeout(ms(500))
          .asStream()
          .toList()
          .timeout(const Duration(seconds: 1));

      expect(values, [1, 2]);
    });
  });

  group('issue #33: retries stop at the timeout', () {
    test(
        'retryWith under a timeout: the timeout fires, retries stop, and '
        'catchError gets the TimeoutCancellationException', () async {
      var calls = 0;
      Object? caught;
      final watch = Stopwatch()..start();
      final f = flow<String>((c) {
        calls++;
        c.emit('pending');
      })
          .onEach((v) {
            if (v == 'pending') throw _Pending();
          })
          .retryWith(
              (_) => RetryPolicy.fixedInterval(delay: ms(100), maxAttempts: 30))
          .timeout(ms(350))
          .catchError((e, _) => caught = e);

      final result = await settle(() => f.collect((_) {}),
          limit: const Duration(seconds: 2));
      final settledAt = watch.elapsedMilliseconds;
      final callsAtTimeout = calls;
      await Future<void>.delayed(const Duration(seconds: 1));

      expect(result, 'completed');
      expect(caught, isA<TimeoutCancellationException>());
      expect(settledAt, lessThan(700));
      expect(callsAtTimeout, inInclusiveRange(2, 5));
      expect(calls, callsAtTimeout, reason: 'no upstream call after it');
    });

    test('a retry still deciding when the timeout fires never runs', () async {
      var calls = 0;
      var decided = false;
      final f = flow<String>((c) {
        calls++;
        throw _Pending();
      })
          .retryWhen((_, __) async {
            // Like a policy's delay: answers "retry" long after the timeout.
            await Future<void>.delayed(ms(600));
            decided = true;
            return true;
          })
          .timeout(ms(150))
          .catchError((e, _) {});

      expect(await settle(() => f.collect((_) {})), 'completed');
      await Future<void>.delayed(ms(900));

      expect(decided, isTrue, reason: 'the delay itself ran out');
      expect(calls, 1, reason: 'but no attempt followed it');
    });
  });

  group('0.3.2: timeout forwards every upstream error', () {
    Future<({String result, List<Object> caught, List<int> values})> run(
        Flow<int> upstream) async {
      final caught = <Object>[];
      final values = <int>[];
      final result = await settle(() => upstream
          .timeout(ms(200))
          .catchError((e, _) => caught.add(e))
          .collect(values.add));
      return (result: result, caught: caught, values: values);
    }

    test('an immediate throw reaches catchError', () async {
      final r = await run(flow<int>((c) => throw StateError('boom')));
      expect(r.result, 'completed');
      expect(r.caught.single, isA<StateError>());
    });

    test('an async throw reaches catchError', () async {
      final r = await run(flow<int>((c) async {
        throw StateError('boom');
      }));
      expect(r.caught.single, isA<StateError>());
    });

    test('a delayed throw reaches catchError', () async {
      final r = await run(flow<int>((c) async {
        await Future<void>.delayed(ms(5));
        throw StateError('boom');
      }));
      expect(r.caught.single, isA<StateError>());
    });

    test('a throw after a value: the value, then the error', () async {
      final r = await run(flow<int>((c) async {
        c.emit(1);
        await Future<void>.delayed(ms(5));
        throw StateError('boom');
      }));
      expect(r.values, [1]);
      expect(r.caught.single, isA<StateError>());
    });

    test('without catchError, the awaited collect throws it', () async {
      final result = await settle(() => flow<int>((c) => throw StateError('x'))
          .timeout(ms(200))
          .collect((_) {}));
      expect(result, 'threw StateError');
    });

    test(
        'a retryWith upstream retries until its attempts run out, then the '
        'error reaches catchError', () async {
      var calls = 0;
      final r = await run(flow<int>((c) {
        calls++;
        throw StateError('boom');
      }).retryWith(
          (_) => RetryPolicy.fixedInterval(delay: ms(10), maxAttempts: 3)));
      expect(calls, 4);
      expect(r.caught.single, isA<StateError>());
    });

    test('a retryWith upstream still retrying is stopped by the timeout',
        () async {
      var calls = 0;
      final r = await run(flow<int>((c) {
        calls++;
        throw StateError('boom');
      }).retryWith(
          (_) => RetryPolicy.fixedInterval(delay: ms(50), maxAttempts: 30)));
      final atTimeout = calls;
      await Future<void>.delayed(ms(300));
      expect(r.caught.single, isA<TimeoutCancellationException>());
      expect(atTimeout, greaterThan(1));
      expect(calls, atTimeout);
    });
  });

  group('SafeCollector error handlers', () {
    final Map<String, Function Function(void Function(Object))> shapes = {
      '(dynamic, dynamic)': (record) =>
          (dynamic e, dynamic s) => record(e as Object),
      '(Object, StackTrace?)': (record) =>
          (Object e, StackTrace? s) => record(e),
      '(Object, [StackTrace?])': (record) =>
          (Object e, [StackTrace? s]) => record(e),
      '(dynamic)': (record) => (dynamic e) => record(e as Object),
      '(Object)': (record) => (Object e) => record(e),
    };
    for (final MapEntry<String, Function Function(void Function(Object))> shape
        in shapes.entries) {
      test('a ${shape.key} handler is called with the error', () async {
        Object? seen;
        final done = Completer<void>();
        flow<int>((c) => throw StateError('x'))
            .collectSafely((_) {})
            .tryCatch(shape.value((e) {
          seen = e;
          if (!done.isCompleted) done.complete();
        }));
        await done.future.timeout(const Duration(seconds: 1));
        expect(seen, isA<StateError>());
      });
    }

    test('a handler of another shape: the error still reaches the flow',
        () async {
      // Three required parameters: no shape onError calls.
      final result = await settle(() => flow<int>((c) async {
            flow<int>((c2) => throw StateError('x'))
                .collectSafely((_) {})
                .collectWith(c)
                .tryCatch((dynamic a, dynamic b, dynamic d) {});
            await Future<void>.delayed(ms(20));
          }).collect((_) {}));
      expect(result, 'threw StateError');
    });
  });
}
