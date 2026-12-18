import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/account_navigation.dart';
import 'package:bloat/core/call_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/features/calls/desktop_calls.dart';
import 'package:flutter_test/flutter_test.dart';

import 'call_bar_test.dart' show settle;
import 'call_coordinator_test.dart' show FakeCallBackend, connected;
import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'thread_panes_test.dart' show settleController;

class _Backend extends PaneBackend implements CallBackend {
  final voice = FakeCallBackend();

  @override
  bool get canJoinCalls => true;

  @override
  Future<JoinedCall> joinCall(String roomId) => voice.joinCall(roomId);

  @override
  Stream<List<String>> watchRoomCall(String roomId) =>
      voice.watchRoomCall(roomId);
}

void main() {
  final back = find.byKey(const ValueKey('return-to-call'));
  final mute = find.byKey(const ValueKey('conversation-call-microphone'));
  final leave = find.byKey(const ValueKey('conversation-call-leave'));

  final desktops = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  });
  testWidgets('a call stays reachable across rooms and a narrow thread', (
    tester,
  ) async {
    final backend = _Backend();
    final owner = ChatController(backend)..start();
    await owner.selectRoom(firstRoom);
    backend.publish(owner, 'First message');
    await tester.pumpWidget(
      BloatApplication(
        home: DesktopShell(
          controller: owner,
          onLogout: () async {},
          onToggleTheme: () {},
        ),
      ),
    );
    await owner.calls!.join(firstRoom.id);
    final call = backend.voice.calls.single;
    call.controller.add(connected());
    await settle(tester);
    expect(back, findsNothing);
    expect(mute, findsOneWidget);
    await owner.selectRoom(secondRoom);
    backend.publish(owner, 'Second message');
    await settle(tester);
    expect(find.text('In call · First'), findsOneWidget);
    call.failMicrophone = true;
    await tester.tap(mute);
    await settle(tester);
    expect(call.microphone, [false]);
    expect(find.text('Could not turn off the microphone.'), findsOneWidget);
    owner.calls!.dismissFailure();
    call.controller.add(
      const CallSnapshot(
        connection: CallConnection.connected,
        microphone: true,
        camera: true,
        speaking: false,
        participants: [],
        screen: CallScreenShare.sharing,
      ),
    );
    await settle(tester);
    expect(find.text('Sharing screen · First'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('conversation-call-screen')));
    await tester.tap(find.byKey(const ValueKey('conversation-call-camera')));
    await settle(tester);
    expect(call.screen, ['stop']);
    expect(call.camera, [false]);
    call.controller.add(connected());
    await settle(tester);
    await tester.tap(back);
    await settle(tester);
    expect(owner.selection.value, firstRoom);
    expect(back, findsNothing);
    backend.publish(owner, 'First message');
    await owner.openThread(firstRoom, r'$root');
    final thread = owner.threadPanel.value!;
    backend.views.single.publish(thread, 'Reply');
    await settle(tester);
    expect(back, findsOneWidget);
    expect(leave, findsOneWidget);
    await tester.tap(back);
    await settle(tester);
    expect(owner.threadSidebarOpen.value, isFalse);
    expect(owner.threadPanel.value, same(thread));
    expect(back, findsNothing);
    await tester.tap(leave);
    await settle(tester);
    expect(call.leaves, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await settleController(tester, owner.dispose());
  }, variant: desktops);

  testWidgets(
    'a different account in the same room still has its own controls',
    (tester) async {
      final backend = _Backend();
      final owner = ChatController(backend)..start();
      final other = ChatController(_Backend())..start();
      await owner.selectRoom(firstRoom);
      await other.selectRoom(firstRoom);
      await owner.openThread(firstRoom, r'$root');
      expect(owner.threadSidebarOpen.value, isTrue);
      final nav = AccountNavigation()
        ..updateAccounts([
          AccountView(id: 'other', userId: '@other:test', controller: other),
          AccountView(id: 'owner', userId: backend.userId, controller: owner),
        ]);
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: Center(
              child: SizedBox(
                width: 440,
                child: ListenableBuilder(
                  listenable: nav,
                  builder: (_, _) => DesktopCalls(
                    controller: nav.active!.controller!,
                    navigation: nav,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await owner.calls!.join(firstRoom.id);
      final call = backend.voice.calls.single;
      call.controller.add(connected());
      await settle(tester);
      expect(find.text('In call · First · @tester:test'), findsOneWidget);
      await tester.tap(back);
      await settle(tester);
      expect(nav.activeAccountId, 'owner');
      expect(owner.threadSidebarOpen.value, isFalse);
      expect(back, findsNothing);
      nav.selectAccount('other');
      await settle(tester);
      await tester.tap(leave);
      await settle(tester);
      expect(call.leaves, 1);
      expect(back, findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      nav.dispose();
      await settleController(tester, owner.dispose());
      await settleController(tester, other.dispose());
    },
    variant: desktops,
  );
}
