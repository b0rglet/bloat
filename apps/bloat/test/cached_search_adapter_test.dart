import 'dart:async';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_model_adapters.dart'
    show mapCachedSearchSnapshots;

const batch = matrix.CachedSearchBatch(
  results: [],
  scannedEvents: 500,
  scannedRooms: 1,
  complete: true,
  limited: false,
);

void main() {
  test('idle cached-search cancellation promptly releases the source', () async {
    final cancelled = Completer<void>();
    final source = StreamController<matrix.CachedSearchBatch>(
      onCancel: () => cancelled.complete(),
    );
    final received = Completer<void>();
    final subscription = mapCachedSearchSnapshots(source.stream)
        .listen((value) {
          expect(value.complete, isTrue);
          expect(value.scannedEvents, 500);
          if (!received.isCompleted) received.complete();
        });
    source.add(batch);
    await received.future;
    await Future<void>.delayed(Duration.zero); // Source is now genuinely idle.
    final stopping = subscription.cancel();
    try {
      await stopping.timeout(const Duration(seconds: 1));
      expect(cancelled.isCompleted, isTrue);
    } finally {
      // Release the original broken async* adapter after the failing assertion.
      source.add(batch);
      await stopping;
      await source.close();
    }
  });

  test('cached-search mapping preserves failure type and stack', () async {
    final source = StreamController<matrix.CachedSearchBatch>();
    final errors = <Object>[];
    StackTrace? receivedStack;
    final originalStack = StackTrace.current;
    final received = Completer<void>();
    final subscription = mapCachedSearchSnapshots(source.stream).listen(
      (_) {},
      onError: (Object error, StackTrace stack) {
        errors.add(error);
        receivedStack = stack;
        received.complete();
      },
    );
    source.addError(
      const matrix.CoreError(
        kind: matrix.CoreErrorKind.storage,
        message: 'Search fixture failure',
        retryable: true,
      ),
      originalStack,
    );
    await received.future;
    expect(
      errors.single,
      isA<ChatFailure>().having(
        (error) => error.message,
        'message',
        'Search fixture failure',
      ),
    );
    expect(identical(receivedStack, originalStack), isTrue);
    await source.close();
    await subscription.cancel();
  });
}
