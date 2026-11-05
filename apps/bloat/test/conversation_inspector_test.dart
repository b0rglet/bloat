import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/room_directory_backend.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart';
import 'room_directory_widget_test.dart' show DirectoryFake;
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;

class InspectorBackend extends PaneBackend implements RoomDirectoryBackend {
  final directory = DirectoryFake();
  @override
  Future<RoomDirectory> roomDirectory(String roomId, {String query = ''}) =>
      directory.roomDirectory(roomId, query: query);
  @override
  Future<void> setRoomName(String roomId, String name) =>
      directory.setRoomName(roomId, name);
  @override
  Future<void> setRoomTopic(String roomId, String topic) =>
      directory.setRoomTopic(roomId, topic);
  @override
  Future<void> inviteRoomMember(String roomId, String user) =>
      directory.inviteRoomMember(roomId, user);
  @override
  Future<RoomChange> createPrivateRoom(String name, String topic) =>
      directory.createPrivateRoom(name, topic);
}

void main() {
  testWidgets(
    'details, members, media and threads share one inspector and preserve form input',
    (tester) async {
      tester.view.physicalSize = const Size(1320, 820);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = InspectorBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      backend.publish(main, 'Main message');
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: main,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Room details'));
      await tester.pumpAndSettle();
      expect(main.inspectorPage.value, ConversationInspectorPage.details);
      expect(find.byType(BloatDialog), findsNothing);
      await tester.tap(find.byKey(const ValueKey('room-info-members')));
      await tester.pumpAndSettle();
      expect(main.inspectorPage.value, ConversationInspectorPage.members);
      final field = find.byKey(const ValueKey('room-name'));
      await tester.enterText(field, 'Unfinished room name');
      await tester.tap(findGlassTooltip('Back to room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-info-media')));
      await tester.pumpAndSettle();
      expect(find.text('No media in loaded history.'), findsOneWidget);
      await tester.tap(findGlassTooltip('Back to room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-info-members')));
      await tester.pumpAndSettle();
      expect(
        tester.widget<BloatTextField>(field).controller!.text,
        'Unfinished room name',
      );
      await tester.tap(findGlassTooltip('Back to room details'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('room-info-threads')));
      await tester.pumpAndSettle();
      expect(main.inspectorPage.value, ConversationInspectorPage.threads);
      expect(find.byKey(const ValueKey('thread-overview')), findsOneWidget);
      await tester.tap(findGlassTooltip('Back to room details'));
      await tester.pumpAndSettle();
      expect(main.inspectorPage.value, ConversationInspectorPage.details);
      expect(find.byKey(const ValueKey('room-info-threads')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(findGlassTooltip('Close sidebar'));
      await settleController(tester, main.closeThread());
      await tester.pumpWidget(const SizedBox.shrink());
      await settleController(tester, main.dispose());
    },
  );
}
