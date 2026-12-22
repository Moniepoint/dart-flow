import 'dart:async';

import 'package:flowx/flowx.dart';
import 'package:flowx/src/extensions.dart';
import 'package:test/test.dart';

main() {
  group('ExponentialBackOff', () {
    test('test that exponential backoff policy delays for the right amount of time', () {
      int emission = 0;
      final completer = Completer();
      final stopWatch = Stopwatch();

      final fl = flow((collector) {
        emission++;
        collector.emit('A');
        if (emission < 3) throw Exception('hello');
        collector.emit('B');
      }).onStart((_) => stopWatch.start()).retryWith((cause) {
        return RetryPolicy.exponentialBackOff(
          baseDelay: 1000.milliseconds,
          maxAttempts: 6,
        );
      }).onCompletion((p0, p1) {
        stopWatch.stop();
        completer.complete(stopWatch.elapsedMilliseconds);
      });

      expect(fl.asStream(), emitsInOrder([
        'A', 'A', 'A', 'B', emitsDone
      ]));

      expectLater(completer.future, completion(anyOf([
        inInclusiveRange(3000, 3200)
      ])));
    });
  });

  group('exponential delays', () {
    test('each delay is the last one times the multiplier', () async {
      expect(
        await _delays(RetryPolicy.exponentialBackOff(
          baseDelay: 1000.milliseconds,
          maxAttempts: 6,
          maxDelay: const Duration(minutes: 5),
        )),
        [1000, 2000, 4000, 8000, 16000, 32000],
      );
      expect(
        await _delays(RetryPolicy.exponentialBackOff(
          baseDelay: 100.milliseconds,
          multiplier: 3,
          maxAttempts: 4,
        )),
        [100, 300, 900, 2700],
      );
    });

    test('by default: five retries, a minute in all', () async {
      expect(await _delays(RetryPolicy.exponentialBackOff()),
          [2000, 4000, 8000, 16000, 30000]);
    });

    test('no delay passes maxDelay, however many attempts', () async {
      final List<int> delays = await _delays(RetryPolicy.exponentialBackOff(
        maxAttempts: 200,
        maxDelay: const Duration(seconds: 10),
      ));

      expect(delays, hasLength(200));
      expect(delays.take(3), [2000, 4000, 8000]);
      expect(delays.skip(3), everyElement(10000));
    });

    test('decorrelated jitter adds up to jitterFactor to those delays',
        () async {
      final List<int> delays = await _delays(RetryPolicy.decorrelatedJitter(
        baseDelay: 1000.milliseconds,
        maxAttempts: 5,
        maxDelay: const Duration(minutes: 5),
      ));

      expect(delays, hasLength(5));
      for (int i = 0; i < delays.length; i++) {
        final int base = 1000 * (1 << i);
        expect(delays[i], inInclusiveRange(base, base * 3 ~/ 2));
      }
    });

    test('decorrelated jitter without jitter, by default', () async {
      expect(await _delays(RetryPolicy.decorrelatedJitter(jitterFactor: 0)),
          [2000, 4000, 8000, 16000, 30000]);
    });
  });

  group('CircuitBreaker', () {
    test('test that circuit breaker stays opened for the right amount of time', () {
      int emission = 0;
      final completer = Completer();
      final stopWatch = Stopwatch();

      final circuitBreaker = RetryPolicy.circuitBreaker(
          failureThreshold: 4,
          resetTimeout: 500.milliseconds,
          halfOpenThreshold: 2,
          coolDownTime: (start: 200.milliseconds, end: 400.milliseconds)
      );

      const totalNoOfEmission = 7;

      final fl = flow((collector) {
        emission++;
        collector.emit('A');
        if (emission < totalNoOfEmission) throw Exception('hello');
        collector.emit('B');
      }).onStart((_) => stopWatch.start())
          .retryWith((cause) => circuitBreaker)
          .onCompletion((p0, p1) {
            stopWatch.stop();
            completer.complete(stopWatch.elapsedMilliseconds);
          });

      expect(fl.asStream(), emitsInOrder(
          List.generate(totalNoOfEmission, (index) => 'A')
              ..add('B')
              ..add(emitsDone)
      ));

      expectLater(completer.future, completion(anyOf([
        //resetTimeOut + coolDownTime(start or end)
        inInclusiveRange(700, 900)
      ])));
    });

    test('Max attempts limit is respected', () async {
      const maxAttempts = 5;
      final policy = RetryPolicy.circuitBreaker(maxAttempts: maxAttempts);
      bool shouldRetry = true;
      int attempts = 0;

      while (shouldRetry) {
        attempts++;
        shouldRetry = await policy.retry(attempts);
      }

      expect(attempts, equals(maxAttempts));
    });
  });

  group('FixedIntervalRetryPolicy Tests', () {
    test('Retry respects fixed delay', () async {
      const maxAttempts = 5;
      final delay = 3000.milliseconds;
      final policy = RetryPolicy.fixedInterval(delay: delay, maxAttempts: maxAttempts); // Using shorter delays for tests
      final stopwatch = Stopwatch()..start();

      // Perform a retry, which should wait for the specified delay.
      await policy.retry(1);
      stopwatch.stop();

      // Check that the elapsed time is at least the specified delay.
      // In a real test, you might mock the delay or abstract time to avoid waiting.
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(delay.inMilliseconds));
    });

    test('Max attempts limit is respected', () async {
      const maxAttempts = 3;
      final policy = RetryPolicy.fixedInterval(maxAttempts: maxAttempts);
      int attempts = 0;
      bool shouldRetry = true;

      while (shouldRetry) {
        attempts++;
        shouldRetry = await policy.retry(attempts);
      }

      // Verify the number of attempts does not exceed maxAttempts.
      expect(attempts, equals(maxAttempts));
    });
  });

  group('DecorrelatedJitterRetryPolicy Tests', () {
    test('Initial retry delay is baseDelay', () async {

      final baseDelay = 2000.milliseconds;

      final policy = RetryPolicy.decorrelatedJitter(baseDelay: baseDelay);
      final stopwatch = Stopwatch()..start();

      // Assuming the first retry always happens (attempts = 1).
      await policy.retry(1);
      stopwatch.stop();

      // The first delay should be at least baseDelay.
      expect(stopwatch.elapsedMilliseconds, greaterThanOrEqualTo(baseDelay.inMilliseconds));
    });

    test('Max attempts limit is respected', () async {
      const maxAttempts = 3;
      final policy = RetryPolicy.decorrelatedJitter(maxAttempts: maxAttempts);
      bool shouldRetry = true;
      int attempts = 0;

      while (shouldRetry) {
        attempts++;
        shouldRetry = await policy.retry(attempts);
      }

      expect(attempts, equals(maxAttempts));
    });
  });

  group('Random Backoff Policy', () {
    test('Test that random backoff policy delay is within expected range', () async {

      int emission = 0;
      final completer = Completer();
      final stopWatch = Stopwatch();

      final fl = flow((collector) {
        emission++;
        collector.emit('A');
        if (emission < 2) throw Exception('hello');
        collector.emit('B');
      }).onStart((_) => stopWatch.start()).retryWith((cause) {
        return RetryPolicy.randomisedBackoff(
          baseDelay: 1000.milliseconds,
          maxAttempts: 6,
          maxDelay: 1500.milliseconds,
        );
      }).onCompletion((p0, p1) {
        stopWatch.stop();
        completer.complete(stopWatch.elapsedMilliseconds);
      });

      expect(fl.asStream(), emitsInOrder([
        'A', 'A', 'B', emitsDone
      ]));

      expectLater(completer.future, completion(inInclusiveRange(1000, 1500)));
    });

  });


  group('Linear Backoff Policy Tests', () {
    test('Test that linear backoff policy delays for the right amount of time', () async {

      int emission = 0;
      final completer = Completer();
      final stopWatch = Stopwatch();

      final fl = flow((collector) {
        emission++;
        collector.emit('A');
        if (emission < 4) throw Exception('hello');
        collector.emit('B');
      }).onStart((_) => stopWatch.start()).retryWith((cause) {
        return RetryPolicy.linearBackoff(
          baseDelay: 1000.milliseconds,
          maxDelay: 4000.milliseconds,
        );
      }).onCompletion((p0, p1) {
        stopWatch.stop();
        completer.complete(stopWatch.elapsedMilliseconds);
      });

      expect(fl.asStream(), emitsInOrder([
        'A', 'A', 'A', 'A', 'B', emitsDone
      ]));

      expectLater(completer.future, completion(inInclusiveRange(2900, 3100)));
    });

  });
}

/// The delays [policy] waits, in milliseconds, until it stops retrying. Its
/// timers fire at once, so nothing really waits.
Future<List<int>> _delays(RetryPolicy policy) async {
  final List<int> delays = [];
  await runZoned(
    () async {
      int attempts = 0;
      while (await policy.retry<void>(attempts)) {
        attempts++;
      }
    },
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        delays.add(duration.inMilliseconds);
        return parent.createTimer(zone, Duration.zero, callback);
      },
    ),
  );
  return delays;
}
