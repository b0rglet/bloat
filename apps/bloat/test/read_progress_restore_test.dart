import 'dart:convert';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;
import 'thread_panes_test.dart' show settleController;

class _CountingController extends ChatController {
  _CountingController(super.backend);
  int flushes = 0;

  @override
  Future<void> flushLocalState() {
    flushes++;
    return super.flushLocalState();
  }
}

WorkspaceSnapshot _restore(WorkspaceSnapshot saved) =>
    WorkspaceSnapshot.fromJson(
      jsonDecode(jsonEncode(saved.toJson())) as Map<String, dynamic>,
    );

void main() {
  test('an echoed unread reminder still gates pending automatic receipts', () {
    const room = ChatRoom(id: '!room:test', name: 'Room', markedUnread: true);
    final tracker = ReadTracker({
      room.id: const RoomReadProgress(
        seen: r'$seen',
        pending: true,
        reminder: true,
      ),
    });
    addTearDown(tracker.dispose);
    tracker.roomUpdate(room);
    expect(tracker.forRoom(room.id)!.reminder, isNull);
    expect(tracker.reminderActive(room.id), isTrue);
    tracker.roomUpdate(const ChatRoom(id: '!room:test', name: 'Room'));
    expect(tracker.reminderActive(room.id), isFalse);
  });
  test('restore repairs only the receipt flag without a target', () {
    const saved = WorkspaceSnapshot(
      drafts: {'!draft:test': 'Keep this draft'},
      selectedRoomId: '!draft:test',
      sidebarWidth: 320,
      shareReadReceipts: true,
      readProgress: {
        '!broken:test': RoomReadProgress(
          fullyRead: r'$full',
          viewed: [r'$viewed'],
          olderUnread: 7,
          clearedLatest: r'$tail',
          pending: true,
          reminder: false,
          reminderPending: true,
        ),
        '!queued:test': RoomReadProgress(seen: r'$seen', pending: true),
        '!reminder:test': RoomReadProgress(
          reminder: true,
          reminderPending: true,
        ),
      },
    );
    final json = jsonDecode(jsonEncode(saved.toJson())) as Map<String, dynamic>;
    final restored = WorkspaceSnapshot.fromJson(json);
    json['reads']['!broken:test']['pending'] = false;
    expect(restored.toJson(), json);
  });

  for (final valid in [false, true]) {
    testWidgets(
      valid
          ? 'restored pending receipt sends once and is acknowledged'
          : 'restored targetless receipt does not wake the send loop',
      (tester) async {
        final backend = ReadTestBackend(
          initialWorkspace: _restore(
            WorkspaceSnapshot(
              shareReadReceipts: true,
              readProgress: {
                '!room:test': RoomReadProgress(
                  seen: valid ? r'$seen' : null,
                  fullyRead: r'$full',
                  pending: true,
                ),
              },
            ),
          ),
        );
        final controller = _CountingController(backend);
        controller.connection.value = ConnectionStatus.online;
        final desktop = TestDesktop();
        final coordinator = ReadCoordinator(controller, desktop: desktop);
        addTearDown(() async {
          await settleController(tester, coordinator.dispose());
          await settleController(tester, controller.dispose());
          await backend.roomStream.close();
          await desktop.eventStream.close();
        });
        await coordinator.start();
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 201));
        }
        if (!valid) expect(controller.flushes, 0);
        expect(
          backend.calls,
          valid ? [('!room:test', r'$seen', r'$full', true)] : isEmpty,
        );
        expect(controller.reads.forRoom('!room:test')!.pending, isFalse);
        if (!valid) expect(backend.saved, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
