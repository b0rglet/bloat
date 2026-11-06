import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'read_coordinator_test.dart' show ReadTestBackend;
import 'support/glass_finders.dart';

const _room = ChatRoom(id: '!fresh:test', name: 'Fresh conversation');
const _draft = 'Keep this unsent draft';

class _DelayedUnreadController extends ChatController {
  _DelayedUnreadController(super.backend);

  final result = Completer<void>();
  final requestedRooms = <String>[];

  @override
  Future<void> markUnread(ChatRoom room) {
    requestedRooms.add(room.id);
    return result.future;
  }
}

Future<void> _showConversation(
  WidgetTester tester,
  ReadTestBackend backend,
  ChatController controller,
) async {
  tester.view.physicalSize = const Size(1320, 820);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await controller.dispose();
      await backend.roomStream.close();
    });
  });
  controller.start();
  backend.roomStream.add(
    RoomListUpdate(
      rooms: [
        // Joined-room reconciliation must retain the queued fixture progress.
        for (final id in backend.initialWorkspace.readProgress.keys)
          ChatRoom(id: id, name: 'Pending room'),
        _room,
      ],
      status: ConnectionStatus.online,
    ),
  );
  await controller.selectRoom(_room);
  backend.timelines[controller.timelineGeneration]!.add(
    TimelineBatch(
      subscriptionId: controller.timelineGeneration,
      sequence: 0,
      messages: [
        ChatMessage(
          id: r'$visible',
          eventId: r'$visible',
          senderId: '@peer:test',
          senderName: 'Peer',
          body: 'Keep this conversation open',
          timestamp: DateTime(2026),
        ),
      ],
      readStartKnown: true,
    ),
  );
  await tester.pumpWidget(
    BloatApplication(
      home: DesktopShell(
        controller: controller,
        onLogout: () async {},
        onToggleTheme: () {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _markUnreadFromMenu(
  WidgetTester tester,
  ChatController controller,
) async {
  await tester.tap(findGlassTooltip('Read status'));
  await tester.pumpAndSettle();
  expect(controller.conversationObscured.value, isTrue);
  await tester.tap(find.text('Mark unread for later'));
  await tester.pumpAndSettle();
  expect(controller.conversationObscured.value, isFalse);
}

void main() {
  testWidgets(
    'full read cache rejects the menu action safely and retry succeeds after sync',
    (tester) async {
      final pending = {
        for (var i = 0; i < maxReadProgressRooms; i++)
          '!pending$i:test': i.isEven
              ? RoomReadProgress(seen: '\$saved$i', pending: true)
              : const RoomReadProgress(reminder: true, reminderPending: true),
      };
      final backend = ReadTestBackend(
        initialWorkspace: WorkspaceSnapshot(
          readProgress: pending,
          drafts: {_room.id: _draft},
        ),
      )..current = _room;
      final controller = ChatController(backend);
      await _showConversation(tester, backend, controller);
      final generation = controller.timelineGeneration;
      final capacityWarning = controller.reads.capacityWarning!;
      expect(find.text(capacityWarning), findsOneWidget);

      await _markUnreadFromMenu(tester, controller);

      expect(tester.takeException(), isNull);
      expect(controller.readWarning.value, capacityWarning);
      expect(find.text(capacityWarning), findsOneWidget);
      expect(
        find.text(
          'Local read tracking is full. Sync pending progress before marking another room unread.',
        ),
        findsOneWidget,
      );
      expect(controller.reads.progress, pending);
      expect(controller.reads.forRoom(_room.id), isNull);
      expect(controller.selection.value?.id, _room.id);
      expect(controller.timelineGeneration, generation);
      expect(find.text('Keep this conversation open'), findsOneWidget);
      expect(controller.draftFor(_room.id), _draft);
      expect(backend.calls, isEmpty);
      await controller.flushLocalStateChecked();
      expect(backend.saved!.readProgress, pending);
      expect(backend.saved!.drafts[_room.id], _draft);
      expect(backend.saved!.selectedRoomId, _room.id);

      // A successful sync makes exactly one queued receipt evictable. The UI
      // retries through the same menu, without replacing the controller/cache.
      controller.reads.acknowledge(
        '!pending0:test',
        pending['!pending0:test']!,
      );
      await tester.pumpAndSettle();
      await _markUnreadFromMenu(tester, controller);
      await controller.flushLocalStateChecked();

      final reminder = controller.reads.forRoom(_room.id)!;
      expect(reminder.reminder, isTrue);
      expect(reminder.reminderPending, isTrue);
      expect(controller.reads.progress.length, maxReadProgressRooms);
      expect(controller.reads.progress.containsKey('!pending0:test'), isFalse);
      for (final entry in pending.entries.skip(1)) {
        expect(controller.reads.forRoom(entry.key), same(entry.value));
      }
      expect(controller.selection.value, isNull);
      expect(controller.readWarning.value, isNull);
      expect(find.text(capacityWarning), findsNothing);
      expect(backend.saved!.readProgress[_room.id], same(reminder));
      expect(backend.saved!.selectedRoomId, isNull);
      expect(backend.saved!.drafts[_room.id], _draft);
      expect(backend.calls, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('unexpected mark-unread failure shows a room-specific notice', (
    tester,
  ) async {
    final backend = ReadTestBackend()..current = _room;
    final controller = _DelayedUnreadController(backend);
    await _showConversation(tester, backend, controller);
    await _markUnreadFromMenu(tester, controller);
    expect(controller.requestedRooms, [_room.id]);

    controller.result.completeError(StateError('Synthetic internal details'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
      find.text('Could not mark this room unread. Try again.'),
      findsOneWidget,
    );
    expect(find.textContaining('Synthetic internal details'), findsNothing);
    expect(controller.selection.value?.id, _room.id);
  });

  testWidgets('late mark-unread failure is handled after the view unmounts', (
    tester,
  ) async {
    final backend = ReadTestBackend()..current = _room;
    final controller = _DelayedUnreadController(backend);
    await _showConversation(tester, backend, controller);
    await _markUnreadFromMenu(tester, controller);
    expect(controller.requestedRooms, [_room.id]);

    await tester.pumpWidget(const BloatApplication(home: SizedBox.shrink()));
    controller.result.completeError(StateError('Synthetic late failure'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.textContaining('Synthetic late failure'), findsNothing);
    expect(find.textContaining('Could not mark'), findsNothing);
  });
}
