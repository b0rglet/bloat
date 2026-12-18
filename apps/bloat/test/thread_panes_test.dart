import 'dart:async';

import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'concurrent_threads_test.dart' show PaneBackend;
import 'support/glass_finders.dart';

// Drain asynchronous controller cleanup within the widget test's fake clock.
Future<void> settleController(
  WidgetTester tester,
  Future<void> operation,
) async {
  var completed = false;
  Object? failure;
  unawaited(
    operation.then(
      (_) => completed = true,
      onError: (Object error) {
        failure = error;
        completed = true;
      },
    ),
  );
  for (var i = 0; i < 100 && !completed; i++) {
    await tester.pump(const Duration(milliseconds: 10));
    // Stream cancellation can finish in Dart's real async zone even though
    // the layout and persistence timers belong to the widget's fake clock.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
  expect(failure, isNull);
  expect(completed, isTrue, reason: 'Controller teardown must finish.');
  await operation;
}

void main() {
  testWidgets(
    'restoring a side thread keeps typing in the selected room',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox());
        await settleController(tester, main.dispose());
      });
      await main.selectRoom(firstRoom);
      await main.openThread(firstRoom, r'$root');
      main.saveDraft(firstRoom.id, 'Room draft');
      final key = conversationKey(firstRoom.id, r'$root');
      main.saveDraft(key, 'Thread draft');
      await settleController(tester, main.selectRoom(secondRoom));
      backend.publish(main, 'Second room');
      backend.createGate = Completer<ChatBackend>();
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
      await tester.tap(find.text('First'));
      await tester.pump();
      backend.publish(main, 'First room');
      await tester.pump();
      final input = find.byKey(const ValueKey('message-input'));
      final room = tester.widget<BloatTextField>(input);
      expect(room.focusNode!.hasFocus, isTrue);
      tester.testTextInput.enterText('Editing the room');
      await tester.pump();
      final view = PaneBackend();
      backend.createGate!.complete(view);
      await tester.pump();
      view.publish(main.threadPanel.value!, 'Thread reply');
      await tester.pumpAndSettle();
      expect(find.text('Thread draft'), findsOneWidget);
      expect(room.focusNode!.hasFocus, isTrue);
      tester.testTextInput.enterText('Still editing the room');
      await tester.pump();
      expect(main.draftFor(firstRoom.id), 'Still editing the room');
      expect(main.draftFor(key), 'Thread draft');

      await settleController(tester, main.openThread(firstRoom, r'$other'));
      view.publish(main.threadPanel.value!, 'Another thread');
      await tester.pumpAndSettle();
      final thread = find.descendant(
        of: find.byKey(const ValueKey('thread-panel')),
        matching: input,
      );
      expect(tester.widget<BloatTextField>(thread).focusNode!.hasFocus, isTrue);
      expect(room.focusNode!.hasFocus, isFalse);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    'thread panel retains the live room, composers, resizing and narrow-window state',
    (tester) async {
      tester.view.physicalSize = const Size(2560, 1440);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final backend = PaneBackend();
      final main = ChatController(backend)..start();
      await main.selectRoom(firstRoom);
      backend.publish(main, 'Room message');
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
      final input = find.byKey(const ValueKey('message-input'));
      await tester.enterText(input, 'Main draft');
      final mainView = find.byWidgetPredicate(
        (w) => w is ConversationView && w.controller == main,
      );
      final originalState = tester.state(mainView);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      backend.views.single.publish(pane, 'Thread reply');
      await tester.pumpAndSettle();
      expect(find.text('Room message'), findsOneWidget);
      expect(find.text('Thread reply'), findsOneWidget);
      expect(tester.state(mainView), same(originalState));
      final panel = find.byKey(const ValueKey('thread-panel'));
      final threadInput = find.descendant(of: panel, matching: input);
      await tester.enterText(threadInput, 'Thread draft');
      final resize = find.byKey(const ValueKey('thread-panel-resize'));
      final originalWidth = tester.getSize(panel).width;
      await tester.drag(resize, const Offset(-1000, 0));
      await tester.pumpAndSettle();
      final wideWidth = tester.getSize(panel).width;
      expect(wideWidth, originalWidth + 1000);
      tester.view.physicalSize = const Size(1360, 820);
      await tester.pumpAndSettle();
      expect(tester.getSize(mainView).width, 365);
      expect(tester.getSize(panel).width, lessThan(wideWidth));
      tester.view.physicalSize = const Size(2560, 1440);
      await tester.pumpAndSettle();
      expect(tester.getSize(panel).width, wideWidth);
      backend.publish(main, 'Room kept receiving', sequence: 1);
      await tester.pumpAndSettle();
      expect(find.text('Room kept receiving'), findsOneWidget);
      tester.view.physicalSize = const Size(760, 700);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Thread reply'), findsOneWidget);
      expect(main.visibility.value.messages, isEmpty);
      expect(main.viewAtLiveEnd.value, isFalse);
      final hiddenMain = find.byWidgetPredicate(
        (w) => w is ConversationView && w.controller == main,
        skipOffstage: false,
      );
      expect(tester.state(hiddenMain), same(originalState));
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      tester.platformDispatcher.clearTextScaleFactorTestValue();
      await tester.pumpAndSettle();
      await tester.tap(findGlassTooltip('Close sidebar'));
      await settleController(tester, main.closeThread());
      await tester.pumpAndSettle();
      expect(find.text('Room kept receiving'), findsOneWidget);
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Main draft',
      );
      expect(
        main.draftFor(conversationKey(firstRoom.id, r'$root')),
        'Thread draft',
      );
      expect(main.visibility.value.messages, isNotEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await settleController(tester, main.dispose());
    },
  );
}
