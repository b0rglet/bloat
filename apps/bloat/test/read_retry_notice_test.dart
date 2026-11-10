import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/read_coordinator.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'notification_coordinator_test.dart' show TestDesktop;
import 'read_coordinator_test.dart' show ReadTestBackend;

class _RejectedReadBackend extends ReadTestBackend {
  _RejectedReadBackend()
    : super(
        initialWorkspace: const WorkspaceSnapshot(
          readProgress: {
            '!room:test': RoomReadProgress(seen: r'$seen', pending: true),
          },
        ),
      );
  bool rejected = true;
  int attempts = 0;
  @override
  Future<RoomChange> advanceReadState(
    String roomId,
    String seenEventId,
    String? fullyReadEventId,
    bool sharePublic,
  ) async {
    attempts++;
    if (rejected) {
      throw const ChatFailure(
        'The server rejected this read update. Check access and retry.',
        kind: ChatFailureKind.roomUnavailable,
      );
    }
    return super.advanceReadState(
      roomId,
      seenEventId,
      fullyReadEventId,
      sharePublic,
    );
  }
}

void main() {
  testWidgets(
    'read warning retries retained progress, unrelated errors do not',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = _RejectedReadBackend();
      final controller = ChatController(backend);
      controller.connection.value = ConnectionStatus.online;
      final desktop = TestDesktop();
      final reads = ReadCoordinator(controller, desktop: desktop);
      addTearDown(
        () => tester.runAsync(() async {
          await reads.dispose();
          await controller.dispose();
          await backend.roomStream.close();
          await desktop.eventStream.close();
        }),
      );
      await reads.start();
      await tester.pump(const Duration(milliseconds: 200));
      final warning = controller.readWarning.value;
      expect(backend.attempts, 1);
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: controller,
            reads: reads,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      expect(find.text('Retry syncing'), findsOneWidget);

      controller.readWarning.value =
          'Could not stop the previous conversation stream.';
      await tester.pump();
      expect(find.text('Retry syncing'), findsNothing);
      expect(
        find.text('Could not stop the previous conversation stream.'),
        findsOneWidget,
      );
      controller.readWarning.value = warning;
      await tester.pump();
      backend.rejected = false;
      await tester.tap(find.text('Retry syncing'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(backend.attempts, 2);
      expect(controller.reads.forRoom('!room:test')!.pending, isFalse);
      expect(find.text('Retry syncing'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
