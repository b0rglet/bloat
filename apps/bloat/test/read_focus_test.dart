import 'dart:async';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'read_state_test.dart' show ids, message;
import 'thread_read_coordinator_test.dart' show ConcurrentReadFixture;
import 'support/generic_platform.dart';

class _FocusDesktop extends TestDesktop {
  Completer<void>? bootstrap;
  bool failFocus = false;
  int focusQueries = 0;

  @override
  Future<bool> windowFocused() async {
    focusQueries++;
    await bootstrap?.future;
    if (failFocus) throw PlatformException(code: 'failed');
    return current.focused;
  }

  @override
  Future<DesktopStatus> status() async {
    await bootstrap?.future;
    if (failFocus) throw PlatformException(code: 'failed');
    return super.status();
  }
}

void main() {
  useGenericPlatform();
  test('notification settings failure cannot prevent read exposure', () async {
    final desktop = _FocusDesktop()
      ..failStatus = true
      ..current = const DesktopStatus(focused: true);
    final backend = ReadTestBackend();
    final controller = ChatController(backend)..start();
    final reads = ReadCoordinator(controller, desktop: desktop);
    try {
      await _prepare(controller, backend);
      await reads.start();
      _report(controller, backend.current.id, r'$y');
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(controller.reads.locallyViewed(backend.current.id, r'$y'), isTrue);
      expect(desktop.focusQueries, 1);
    } finally {
      await reads.dispose();
      await controller.dispose();
      await backend.roomStream.close();
      await desktop.eventStream.close();
    }
  });

  for (final transition in ['focused', 'unfocused', 'error']) {
    for (final failure in [false, true]) {
      test(
        '$transition event supersedes ${failure ? 'failed' : 'stale'} focus bootstrap',
        () async {
          final focused = transition == 'focused';
          final desktop = _FocusDesktop()
            ..bootstrap = Completer<void>()
            ..failFocus = failure
            ..current = DesktopStatus(focused: !focused);
          final backend = ReadTestBackend();
          final controller = ChatController(backend)..start();
          final reads = ReadCoordinator(controller, desktop: desktop);
          try {
            await _prepare(controller, backend);
            final starting = reads.start();
            if (transition == 'error') {
              desktop.eventStream.addError(StateError('Focus unavailable'));
            } else {
              desktop.eventStream.add(DesktopFocusChanged(focused));
            }
            desktop.bootstrap!.complete();
            await starting;
            _report(controller, backend.current.id, r'$y');
            await Future<void>.delayed(const Duration(milliseconds: 300));
            expect(
              controller.reads.locallyViewed(backend.current.id, r'$y'),
              focused,
            );
          } finally {
            await reads.dispose();
            await controller.dispose();
            await backend.roomStream.close();
            await desktop.eventStream.close();
          }
        },
      );
    }
  }

  test(
    'a new thread pane reads while focused with notifications unavailable',
    () async {
      final desktop = _FocusDesktop()
        ..failStatus = true
        ..current = const DesktopStatus(focused: true);
      final backend = ConcurrentReadFixture()..offline = false;
      final controller = ChatController(backend)..start();
      final reads = ReadCoordinator(controller, desktop: desktop);
      try {
        await _prepare(controller, backend);
        await reads.start();
        desktop.eventStream.add(const DesktopFocusChanged(true));
        await controller.openThread(backend.current, r'$y');
        final pane = controller.threadPanel.value!;
        backend.view.timelines[pane.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: pane.timelineGeneration,
            sequence: 0,
            messages: [message(r'$y'), message(r'$thread')],
          ),
        );
        await Future<void>.delayed(Duration.zero);
        _report(pane, backend.current.id, r'$thread');
        await Future<void>.delayed(const Duration(milliseconds: 300));
        expect(
          controller.reads.locallyViewed(backend.current.id, r'$thread'),
          isTrue,
        );
        expect(desktop.focusQueries, 2);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(backend.threadCalls, [
          (backend.current.id, r'$y', r'$thread', false),
        ]);
        expect(backend.calls, isEmpty);
      } finally {
        await reads.dispose();
        await controller.dispose();
        await backend.roomStream.close();
        await backend.view.roomStream.close();
        await desktop.eventStream.close();
      }
    },
  );
}

Future<void> _prepare(
  ChatController controller,
  ReadTestBackend backend,
) async {
  backend.roomStream.add(
    RoomListUpdate(rooms: [backend.current], status: ConnectionStatus.online),
  );
  await controller.selectRoom(backend.current);
  backend.timelines[controller.timelineGeneration]!.add(
    TimelineBatch(
      subscriptionId: controller.timelineGeneration,
      sequence: 0,
      messages: ids.map(message).toList(),
      readEventId: r'$z',
      fullyReadEventId: r'$z',
      readStartKnown: true,
    ),
  );
  await Future<void>.delayed(Duration.zero);
}

void _report(ChatController controller, String room, String event) {
  controller.visibility.value = ConversationVisibility(
    roomId: room,
    generation: controller.timelineGeneration,
    messages: [MessageVisibility(event, 0, 1, 1)],
  );
}
