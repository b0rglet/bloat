import 'dart:async';

/// Subscribes before the first pipe write. A single-subscription controller's
/// close future otherwise waits forever if shutdown beats the first moveNext.
final class WorkerReplyIterator<T> {
  WorkerReplyIterator(Stream<T> replies) : _iterator = StreamIterator(replies) {
    final first = _iterator.moveNext();
    // A read error can arrive before the caller has flushed its request.
    first.ignore();
    _first = first;
  }

  final StreamIterator<T> _iterator;
  Future<bool>? _first;
  T get current => _iterator.current;

  Future<bool> moveNext() {
    final first = _first;
    _first = null;
    return first ?? _iterator.moveNext();
  }

  Future<void> cancel() {
    _first = null;
    return _iterator.cancel();
  }
}
