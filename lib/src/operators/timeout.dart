
import 'dart:async';
import 'package:flowx/flowx.dart';

/// A flow wrapper that imposes a timeout on the collection process of an
/// upstream flow.
///
/// The [Timeout] class is used to ensure that the collection process of an
/// upstream flow completes within a specified duration. If the collection
/// process exceeds the duration, the [Timeout] class completes with a timeout
/// error.
///
/// Usage:
/// ```dart
/// final upstreamFlow = flow<int>((collector) async {
///   // Simulate a delay in emitting values
///   await Future.delayed(Duration(seconds: 2));
///   collector.emit(1);
///   collector.emit(2);
/// });
///
/// final timeoutFlow = Timeout(upstreamFlow, Duration(seconds: 1));
///
/// timeoutFlow.collect(print); // Will throw TimeoutCancellationException
/// ```
@ExperimentalFlowApi()
class Timeout<T> extends AbstractFlow<T> {
  /// The upstream flow to which the timeout is applied.
  final Flow<T> upstreamFlow;

  /// How long the upstream may go without emitting, from the start of the
  /// collection and after each value, before the collection times out.
  final Duration duration;

  final Zone _context = Zone.current.parent ?? Zone.root;

  /// Constructs a [Timeout] instance with the specified upstream flow and
  /// duration.
  ///
  /// The [upstreamFlow] parameter represents the flow whose collection process
  /// is subject to the timeout.
  ///
  /// The [duration] parameter specifies the maximum duration for the collection
  /// process.
  Timeout(this.upstreamFlow, this.duration) : super();

  /// Every collection has its own timer and outcome, so a cold flow can be
  /// collected again. The upstream runs under its own [CancellationSignal],
  /// cancelled on timeout (and with the collection's own signal), so it stops
  /// instead of running to its end. Whatever the outcome, the downstream is
  /// closed here: this collector replaces the upstream's default close.
  @override
  Future<void> invokeSafely(FlowCollector<T> collector) async {
    final Completer<void> outcome = Completer<void>();
    final CancellationSignal upstream = CancellationSignal();
    final void Function()? unregister =
        currentCancellationSignal()?.onCancel(upstream.cancel);
    Timer? timer;

    void arm() => _context.run(() {
          timer?.cancel();
          timer = Timer(duration, () {
            if (!outcome.isCompleted) {
              outcome.completeError(TimeoutCancellationException(duration));
            }
            upstream.cancel();
          });
        });

    arm();
    runWithCancellationSignal(upstream, () {
      upstreamFlow.collectSafely((value) {
        if (!outcome.isCompleted) {
          collector.emit(value);
          arm();
        }
      }).collectWith(collector).done(() {
        if (!outcome.isCompleted) outcome.complete();
      }).tryCatch((dynamic cause, [dynamic trace]) {
        if (!outcome.isCompleted) {
          outcome.completeError(cause as Object, trace as StackTrace?);
        }
      });
    });

    try {
      await outcome.future;
    } catch (e) {
      collector.addError(e);
    } finally {
      _context.run(() => timer?.cancel());
      unregister?.call();
      collector.close();
    }
  }
}
