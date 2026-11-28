import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/media_backend.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/features/timeline/username_column_handle.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'conversation_inspector_test.dart' show InspectorBackend;
import 'support/glass_finders.dart';
import 'thread_panes_test.dart' show settleController;
import 'support/generic_platform.dart';

class _Backend extends PaneBackend {
  _Backend(this.userId);
  @override
  final String userId;
}

class _ContentBackend extends InspectorBackend implements MediaBackend {
  _ContentBackend(this.userId);
  @override
  final String userId;
  @override
  Future<Uint8List> downloadAttachment(String roomId, String id) async =>
      Uint8List(0);
  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) async {}
}

Finder _messageMention(String pane, String user) => find.descendant(
  of: find.byWidgetPredicate(
    (widget) => widget is MessageText && widget.body == '$pane for $user',
  ),
  matching: find.text(user),
);

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'inspector and thread username widths survive account switches without sharing conversation input',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      });
      final first = _Backend('@alice:test'), second = _Backend('@bob:test');
      await tester.pumpWidget(BloatApp(initialBackends: [first, second]));
      await tester.pumpAndSettle();
      final navigation = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .navigation!;
      const root = r'$same-root';
      final draftKey = conversationKey(firstRoom.id, root);
      for (final backend in [first, second]) {
        final owner = navigation.account(backend.userId)!.controller!;
        await settleController(tester, owner.selectRoom(firstRoom));
        backend.publish(owner, 'Room for ${backend.userId}');
        await settleController(tester, owner.openThread(firstRoom, root));
        backend.views.single.publish(
          owner.threadPanel.value!,
          'Thread for ${backend.userId}',
        );
        owner.saveDraft(firstRoom.id, 'Room draft for ${backend.userId}');
        owner.saveDraft(draftKey, 'Thread draft for ${backend.userId}');
      }
      await tester.pumpAndSettle();
      final panel = find.byKey(const ValueKey('thread-panel'));
      final username = find.descendant(
        of: panel,
        matching: find.byType(UsernameColumnHandle),
      );
      Future<void> drag(Finder handle, double dx) async {
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        final start = tester.getCenter(handle);
        await mouse.addPointer(location: start);
        await mouse.down(start);
        await mouse.moveBy(Offset(dx / 2, 0));
        await mouse.moveBy(Offset(dx / 2, 0));
        await mouse.up();
        await mouse.removePointer();
        await tester.pumpAndSettle();
      }

      final originalWidth = tester.getSize(panel).width;
      await drag(find.byKey(const ValueKey('thread-panel-resize')), -120);
      final width = tester.getSize(panel).width;
      expect(width, greaterThan(originalWidth));
      final originalUsername = tester
          .widget<UsernameColumnHandle>(username)
          .width;
      await drag(username, 32);
      final usernameWidth = tester.widget<UsernameColumnHandle>(username).width;
      expect(usernameWidth, greaterThan(originalUsername));

      void expectOwner(_Backend backend) {
        final owner = navigation.account(backend.userId)!.controller!;
        for (final controller in [owner, owner.threadPanel.value!]) {
          final conversation = find.byWidgetPredicate(
            (widget) =>
                widget is ConversationView && widget.controller == controller,
          );
          final input = find.descendant(
            of: conversation,
            matching: find.byKey(const ValueKey('message-input')),
          );
          expect(
            tester.widget<BloatTextField>(input).controller!.text,
            '${controller.isThreadPane ? 'Thread' : 'Room'} draft for ${backend.userId}',
          );
        }
        expect(_messageMention('Room', backend.userId), findsOneWidget);
        expect(_messageMention('Thread', backend.userId), findsOneWidget);
      }

      for (final backend in [second, first]) {
        navigation.selectAccount(backend.userId);
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, width);
        expect(
          tester.widget<UsernameColumnHandle>(username).width,
          usernameWidth,
        );
        expectOwner(backend);
      }
      tester.view.physicalSize = const Size(760, 800);
      await tester.pumpAndSettle();
      final firstOwner = navigation.account(first.userId)!.controller!;
      final secondOwner = navigation.account(second.userId)!.controller!;
      expect(firstOwner.inspectorCoversMain, isTrue);
      navigation.selectAccount(second.userId);
      await tester.pumpAndSettle();
      expect(firstOwner.inspectorCoversMain, isFalse);
      expect(secondOwner.inspectorCoversMain, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(secondOwner.inspectorCoversMain, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'shared pane geometry does not retain another account’s staged files or inspector form',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      const methods = MethodChannel('dev.slopbot.desktop_services/methods');
      const events = MethodChannel('dev.slopbot.desktop_services/events');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(methods, (call) async {
        if (call.method == 'files.pick') {
          return [
            {
              'name': 'alice-notes.txt',
              'mime': 'text/plain',
              'bytes': Uint8List.fromList([1, 2, 3]),
            },
          ];
        }
        return null;
      });
      messenger.setMockMethodCallHandler(events, (_) async => null);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        messenger.setMockMethodCallHandler(methods, null);
        messenger.setMockMethodCallHandler(events, null);
        debugDefaultTargetPlatformOverride = null;
      });
      final first = _ContentBackend('@alice:test');
      final second = _ContentBackend('@bob:test');
      await tester.pumpWidget(BloatApp(initialBackends: [first, second]));
      await tester.pumpAndSettle();
      final navigation = tester
          .widget<DesktopShell>(find.byType(DesktopShell))
          .navigation!;
      for (final backend in [first, second]) {
        final owner = navigation.account(backend.userId)!.controller!;
        await settleController(tester, owner.selectRoom(firstRoom));
        backend.publish(owner, 'Room for ${backend.userId}');
        owner.showInspector(ConversationInspectorPage.members);
      }
      await tester.pumpAndSettle();
      final name = find.byKey(const ValueKey('room-name'));
      await tester.enterText(name, 'Alice’s unfinished room name');
      await tester.tap(findGlassTooltip('Attach files'));
      await tester.pumpAndSettle();
      expect(find.text('alice-notes.txt'), findsOneWidget);

      navigation.selectAccount(second.userId);
      await tester.pumpAndSettle();
      expect(find.text('alice-notes.txt'), findsNothing);
      expect(tester.widget<BloatTextField>(name).controller!.text, 'Room');
      expect(_messageMention('Room', second.userId), findsOneWidget);
      expect(_messageMention('Room', first.userId), findsNothing);
      await tester.enterText(name, 'Bob’s unfinished room name');

      navigation.selectAccount(first.userId);
      await tester.pumpAndSettle();
      expect(find.text('alice-notes.txt'), findsNothing);
      expect(tester.widget<BloatTextField>(name).controller!.text, 'Room');
      expect(_messageMention('Room', first.userId), findsOneWidget);
      expect(_messageMention('Room', second.userId), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
