import 'dart:async';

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
  testWidgets('an old room save cannot unlock a newer inspector operation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1320, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final backend = InspectorBackend();
    final controller = ChatController(backend)..start();
    await controller.selectRoom(firstRoom);
    backend.publish(controller, 'First main message');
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
    final firstSave = Completer<void>();
    backend.directory.gate = firstSave;
    await tester.enterText(
      find.byKey(const ValueKey('room-name')),
      'First changed name',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-room-name')));
    await tester.pump();
    expect(controller.inspectorBusy.value, isTrue);
    await tester.tap(find.byKey(ValueKey('room-${secondRoom.id}')));
    await tester.pump();
    backend.publish(controller, 'Second main message');
    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.inspectorBusy.value, isFalse);
    final secondSave = Completer<void>();
    backend.directory.gate = secondSave;
    await tester.enterText(
      find.byKey(const ValueKey('room-name')),
      'Second changed name',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('save-room-name')));
    await tester.pump();
    expect(backend.directory.changes, [
      'name:First changed name',
      'name:Second changed name',
    ]);
    firstSave.complete();
    await tester.pump();
    expect(controller.inspectorBusy.value, isTrue);
    await tester.tap(findGlassTooltip('Back to room details'));
    await tester.pump();
    expect(controller.inspectorPage.value, ConversationInspectorPage.members);
    secondSave.complete();
    await tester.pump();
    expect(controller.inspectorBusy.value, isFalse);
    await tester.tap(findGlassTooltip('Back to room details'));
    await tester.pump();
    expect(controller.inspectorPage.value, ConversationInspectorPage.details);
    await tester.pumpWidget(const SizedBox.shrink());
    await settleController(tester, controller.dispose());
    expect(tester.takeException(), isNull);
  });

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
