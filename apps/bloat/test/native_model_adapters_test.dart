import 'dart:async';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_model_adapters.dart';
import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final synchronous in [false, true]) {
    test(
      'native calls map ${synchronous ? 'synchronous' : 'asynchronous'} core errors with their stack',
      () async {
        const error = matrix.CoreError(
          kind: matrix.CoreErrorKind.network,
          message: 'Retry this operation.',
          retryable: true,
        );
        final stack = StackTrace.fromString('native-operation-stack');
        final result = coreCall<int>(() {
          if (synchronous) Error.throwWithStackTrace(error, stack);
          return Future.error(error, stack);
        });
        await result.then<void>(
          (_) => fail('The native failure must reach the caller.'),
          onError: (Object received, StackTrace receivedStack) {
            expect(received, isA<ChatFailure>());
            final failure = received as ChatFailure;
            expect(failure.message, error.message);
            expect(failure.kind, ChatFailureKind.network);
            expect(failure.retryable, isTrue);
            expect(receivedStack, same(stack));
          },
        );
      },
    );
  }

  test('native calls preserve non-core failures and their stack', () async {
    final error = StateError('Fixture failure');
    final stack = StackTrace.fromString('non-core-stack');
    await coreCall<void>(() => Future.error(error, stack)).then<void>(
      (_) => fail('The original failure must reach the caller.'),
      onError: (Object received, StackTrace receivedStack) {
        expect(received, same(error));
        expect(receivedStack, same(stack));
      },
    );
  });

  test(
    'timeline adaptation stays lazy and forwards pause and idle cancellation',
    () async {
      var listens = 0, pauses = 0, resumes = 0;
      final cancelled = Completer<void>();
      final source = StreamController<matrix.TimelineUpdate>(
        onListen: () => listens++,
        onPause: () => pauses++,
        onResume: () => resumes++,
        onCancel: () => cancelled.complete(),
      );
      const update = matrix.TimelineUpdate(
        subscriptionId: 1,
        sequence: 0,
        messages: [],
      );
      final adapted = mapTimelineUpdates(source.stream, userId: '@self:test');
      expect(listens, 0);
      final received = Completer<void>();
      final subscription = adapted.listen((_) => received.complete());
      expect(listens, 1);
      subscription.pause();
      expect(pauses, 1);
      source.add(update);
      await Future<void>.delayed(Duration.zero);
      expect(received.isCompleted, isFalse);
      subscription.resume();
      await received.future;
      await Future<void>.delayed(Duration.zero);
      expect(resumes, 1);
      final stopping = subscription.cancel();
      try {
        await stopping.timeout(const Duration(seconds: 1));
        expect(cancelled.isCompleted, isTrue);
      } finally {
        // Also release a regressed adapter awaiting another source event.
        source.add(update);
        await stopping;
        await source.close();
      }
    },
  );

  for (final coreError in [false, true]) {
    test(
      'timeline errors retain their stack and ${coreError ? 'native category' : 'safe fallback message'}',
      () async {
        final Object error = coreError
            ? const matrix.CoreError(
                kind: matrix.CoreErrorKind.roomUnavailable,
                message: 'Room unavailable.',
                retryable: false,
              )
            : StateError('Internal fixture detail');
        final stack = StackTrace.fromString('timeline-source-stack');
        await mapTimelineUpdates(
          Stream.error(error, stack),
          userId: '@self:test',
        ).first.then<void>(
          (_) => fail('The timeline failure must reach the caller.'),
          onError: (Object received, StackTrace receivedStack) {
            expect(received, isA<ChatFailure>());
            final failure = received as ChatFailure;
            expect(
              failure.message,
              coreError
                  ? 'Room unavailable.'
                  : 'Could not load this conversation.',
            );
            if (coreError) {
              expect(failure.kind, ChatFailureKind.roomUnavailable);
              expect(failure.retryable, isFalse);
            }
            expect(receivedStack, same(stack));
          },
        );
      },
    );
  }
}
