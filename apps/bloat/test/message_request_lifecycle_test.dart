import 'dart:async';

import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'concurrent_threads_test.dart' show PaneBackend;

class _RetryBackend extends PaneBackend {
  final retries = <(String, String)>[];
  Completer<void>? retryGate;

  @override
  Future<ChatBackend> createTimelineView() async {
    final view = _RetryBackend();
    views.add(view);
    return view;
  }

  @override
  Future<void> retryMessage(String room, String transaction) async {
    retries.add((room, transaction));
    await retryGate?.future;
  }
}

void main() {
  for (final closeParent in [false, true]) {
    for (final fail in [false, true]) {
      test(
        'retry ${fail ? 'failure' : 'success'} after ${closeParent ? 'parent' : 'pane'} disposal respects the guard owner',
        () async {
          final backend = _RetryBackend();
          final main = ChatController(backend)..start();
          addTearDown(main.dispose);
          await main.selectRoom(firstRoom);
          await main.openThread(firstRoom, r'$root');
          final pane = main.threadPanel.value!;
          final view = backend.views.single as _RetryBackend;
          final gate = view.retryGate = Completer<void>();
          const transaction = 'held-thread-send';
          final key = '${firstRoom.id}|$transaction';
          final request = pane.retryMessage(firstRoom.id, transaction);
          final outcome = expectLater(
            request,
            fail
                ? throwsA(
                    isA<ChatFailure>().having(
                      (error) => error.message,
                      'original retry error',
                      'Retry failed after pane closure.',
                    ),
                  )
                : completes,
          );
          expect(view.retries, [(firstRoom.id, transaction)]);
          expect(backend.retries, isEmpty);
          expect(main.messageRequests.value, {key});

          if (closeParent) {
            await main.dispose();
          } else {
            await main.closeThread();
            expect(main.threadPanel.value, isNull);
            // Closing the pane must not admit a duplicate while its operation
            // is still pending in the backend.
            await main.retryMessage(firstRoom.id, transaction);
            expect(backend.retries, isEmpty);
          }
          expect(view.shutdowns, 1);

          if (fail) {
            gate.completeError(
              const ChatFailure('Retry failed after pane closure.'),
            );
          } else {
            gate.complete();
          }
          // A disposed parent's notifier must not be touched here, and a
          // failed request must keep its original error instead of replacing it.
          await outcome;
          if (!closeParent) {
            expect(main.messageRequests.value, isEmpty);
            await main.retryMessage(firstRoom.id, transaction);
            expect(backend.retries, [(firstRoom.id, transaction)]);
            expect(main.messageRequests.value, isEmpty);
          }
        },
      );
    }
  }
}
