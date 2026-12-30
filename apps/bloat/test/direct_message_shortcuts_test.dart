import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/room_directory_backend.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/features/rooms/room_directory_dialog.dart';
import 'package:bloat/features/timeline/message_actions.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'support/generic_platform.dart';
import 'support/glass_finders.dart';
import 'support/room_backend.dart';
import 'thread_panes_test.dart' show settleController;

class _Backend extends RoomTestBackend
    implements RoomDirectoryBackend, ConcurrentTimelineBackend {
  @override
  Future<ChatBackend> createTimelineView() async => _Backend();

  @override
  Future<RoomDirectory> roomDirectory(
    String roomId, {
    String query = '',
  }) async => const RoomDirectory(
    name: 'Group',
    topic: '',
    encrypted: true,
    canInvite: false,
    canSetName: false,
    canSetTopic: false,
    total: 3,
    matched: 3,
    members: [
      RoomPerson(id: '@alice:test', name: 'Alice', membership: 'join'),
      RoomPerson(id: '@bob:test', name: 'Bob', membership: 'invite'),
    ],
  );
  @override
  Future<RoomChange> createPrivateRoom(String name, String topic) =>
      throw UnimplementedError();
  @override
  Future<void> inviteRoomMember(String roomId, String user) async {}
  @override
  Future<void> setRoomName(String roomId, String name) async {}
  @override
  Future<void> setRoomTopic(String roomId, String topic) async {}
}

ChatMessage _message({bool own = false}) => ChatMessage(
  id: 'row',
  eventId: r'$event',
  senderId: own ? '@tester:test' : '@alice:test',
  senderName: own ? 'Me' : 'Alice',
  body: 'Photos from today',
  timestamp: DateTime(2026),
  isOwn: own,
);

void main() {
  useGenericPlatform();

  Future<(_Backend, ChatController)> start(WidgetTester tester) async {
    final backend = _Backend();
    final controller = ChatController(backend)..start();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await settleController(tester, controller.dispose());
    });
    await tester.runAsync(() => controller.selectRoom(firstRoom));
    return (backend, controller);
  }

  Future<void> menu(
    WidgetTester tester,
    ChatController controller,
    ChatMessage message,
  ) async {
    await tester.pumpWidget(
      BloatApplication(
        home: Center(
          child: MessageActions(
            controller: controller,
            roomId: firstRoom.id,
            message: message,
            child: Text(message.body),
          ),
        ),
      ),
    );
    await tester.tap(find.text(message.body), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
  }

  genericTestWidgets('a message menu opens a conversation with its sender', (
    tester,
  ) async {
    final (backend, controller) = await start(tester);
    await menu(tester, controller, _message());
    await tester.tap(find.text('Message Alice'));
    await tester.pumpAndSettle();
    expect(backend.actions, ['dm:@alice:test']);
    expect(controller.selection.value?.id, directRoom.id);
  });

  genericTestWidgets('your own messages offer no conversation with yourself', (
    tester,
  ) async {
    final (_, controller) = await start(tester);
    await menu(tester, controller, _message(own: true));
    expect(find.textContaining('Message '), findsNothing);
  });

  genericTestWidgets('a joined member can be messaged from the member list', (
    tester,
  ) async {
    final (backend, controller) = await start(tester);
    await tester.pumpWidget(
      BloatApplication(
        home: Builder(
          builder: (context) => BloatTextButton(
            onPressed: () => showBloatDialog<void>(
              context: context,
              builder: (_) => RoomDirectoryDialog(
                backend: backend,
                room: firstRoom,
                controller: controller,
              ),
            ),
            child: const Text('People'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('People'));
    await tester.pumpAndSettle();
    // Only joined members; an invitation may still be declined.
    expect(find.byKey(const ValueKey('message-@bob:test')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('message-@alice:test')));
    await tester.pumpAndSettle();
    expect(backend.actions, ['dm:@alice:test']);
    expect(find.byType(RoomDirectoryDialog), findsNothing);
    expect(controller.selection.value?.id, directRoom.id);
  });

  genericTestWidgets(
    'messaging from the embedded member list keeps the shell open',
    (tester) async {
      tester.view.physicalSize = const Size(1320, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final (backend, controller) = await start(tester);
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
      await tester.tap(findGlassTooltip('Room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-info-members')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('message-@alice:test')));
      await tester.pumpAndSettle();
      expect(backend.actions, ['dm:@alice:test']);
      expect(controller.selection.value?.id, directRoom.id);
      expect(controller.threadSidebarOpen.value, isFalse);
      expect(find.byType(DesktopShell), findsOneWidget);
    },
  );
}
