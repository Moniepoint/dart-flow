
/// Thrown by an awaited `collect` when the [CancellationSignal] it runs
/// under is cancelled, before or during the collection, as Kotlin's
/// `CancellationException`: the collection didn't complete, so the code after
/// the `await` must not run as if it had. `catchError` and `retryWhen` pass
/// it through rather than handling it, so an error handler doesn't run for
/// a collection that was cancelled (a ViewModel that is gone, say).
class CancellationException implements Exception {
  /// What cancelled the collection, if known: usually the signal.
  final dynamic cause;
  CancellationException([this.cause]);

  @override
  String toString() => 'CancellationException: the collection was cancelled';
}

class FlowException implements Exception {
  final Object? cause;
  FlowException(this.cause);

  @override
  String toString() => "FlowException($cause)";
}

class CombinedFlowException implements Exception {
  final List<dynamic> errors;
  CombinedFlowException(this.errors);

  void add(dynamic exception) {
    errors.add(exception);
  }

  /// Safely retrieves an exception of type T from the errors list.
  /// If `T` is not found, returns `null`.
  T? get<T>() {
    for (var error in errors) {
      if (error is T) {
        return error;
      }
    }
    return null;
  }

  @override
  String toString() {
    return 'CombinedFlowException(${errors.join(',')})';
  }
}

class TimeoutCancellationException implements Exception {
  final Duration duration;

  TimeoutCancellationException(this.duration);

  @override
  String toString() => "Flow execution timed out after $duration";
}

extension ErrorX on Object? {
  Exception toException() {
    if (this is Exception) {
      return this as Exception;
    }
    return FlowException(this);
  }

  bool isIdenticalWith(dynamic exception) {
    return this == exception ||
        (runtimeType == exception.runtimeType &&
            toString() == exception.toString());
  }
}
