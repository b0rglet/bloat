import 'support/glass_finders.dart';

import 'dart:ui' show SemanticsAction, Tristate;

import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:bloat/app/native_widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bloat/core/appearance.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/timeline/irc_message_row.dart';
import 'package:bloat/features/timeline/member_avatars.dart';
import 'package:bloat/features/timeline/message_actions.dart';

import 'chat_controller_test.dart' show firstRoom;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'support/generic_platform.dart';

void main() {
  useGenericPlatform();
  late ActionBackend backend;
  late ChatController controller;

  Future<void> showMessage(
    WidgetTester tester,
    ChatMessage message, {
    Set<MessageHoverAction> hoverActions = const {},
  }) async {
    backend = ActionBackend();
    controller = ChatController(backend)..start();
    controller.saveDraft(firstRoom.id, 'An ordinary draft');
    await tester.pumpWidget(
      BloatApplication(
        theme: bloatTheme(
          Brightness.dark,
          preferences: AppearancePreferences(hoverActions: hoverActions),
        ),
        home: CupertinoPageScaffold(
          child: Column(
            children: [
              Expanded(
                child: BloatSelectionArea(
                  // Like the timeline's list, give the row the full width
                  // and only the height it needs.
                  child: UnconstrainedBox(
                    constrainedAxis: Axis.horizontal,
                    alignment: Alignment.topLeft,
                    child: MessageActions(
                      controller: controller,
                      roomId: firstRoom.id,
                      message: message,
                      // As the conversation view does; this width is not compact.
                      receiptsInset: MessageReaders.inset(
                        message.readers.length,
                        false,
                      ),
                      child: MessageRow(
                        message: message,
                        usernameColumnWidth: 120,
                        onReaction: (key) => controller.toggleReaction(
                          firstRoom.id,
                          message,
                          key,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              MessageComposer(controller: controller, room: firstRoom),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(controller.dispose);
    });
  }

  Future<void> openMenu(WidgetTester tester, String id) async {
    await tester.tap(
      find.byKey(ValueKey('message-body-$id')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Copy text'), findsOneWidget);
    expect(find.byType(CupertinoAdaptiveTextSelectionToolbar), findsNothing);
    expect(controller.conversationObscured.value, isTrue);
  }

  final input = find.byKey(const ValueKey('message-input'));
  String inputText(WidgetTester tester) =>
      tester.widget<BloatTextField>(input).controller!.text;

  genericTestWidgets(
    'right-click edit preserves the draft and Escape restores it',
    (tester) async {
      await showMessage(tester, actionMessage('one'));
      final body = find.byKey(const ValueKey('message-body-one'));
      final initialX = tester.getTopLeft(body).dx;
      await openMenu(tester, 'one');
      await tester.tap(find.text('Edit message'));
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      expect(find.text('Editing your message'), findsOneWidget);
      expect(inputText(tester), 'Original text');
      expect(controller.draftFor(firstRoom.id), 'An ordinary draft');
      await tester.enterText(input, 'Unsaved change');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-context')), findsNothing);
      expect(inputText(tester), 'An ordinary draft');
      expect(tester.getTopLeft(body).dx, initialX);
      expect(tester.takeException(), isNull);
    },
  );

  genericTestWidgets(
    'reply Enter uses the selected target and clears only its draft',
    (tester) async {
      await showMessage(tester, actionMessage('peer', own: false));
      await openMenu(tester, 'peer');
      expect(find.text('Edit message'), findsNothing);
      expect(find.text('Remove message'), findsNothing);
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(find.text('Replying to Peer'), findsOneWidget);
      await tester.enterText(input, 'A threaded response');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(backend.calls.single, (
        'reply',
        firstRoom.id,
        'peer',
        'A threaded response',
      ));
      expect(inputText(tester), isEmpty);
      expect(controller.compositionFor(firstRoom.id), isNull);
    },
  );

  genericTestWidgets('removal requires confirmation and keeps reads obscured', (
    tester,
  ) async {
    await showMessage(tester, actionMessage('one').copyWith(canReact: false));
    await openMenu(tester, 'one');
    await tester.tap(find.text('Remove message'));
    await tester.pumpAndSettle();
    expect(find.text('Remove your message?'), findsOneWidget);
    expect(controller.conversationObscured.value, isTrue);
    await tester.tap(find.text('Keep message'));
    await tester.pumpAndSettle();
    expect(backend.calls, isEmpty);
    expect(controller.conversationObscured.value, isFalse);
    await openMenu(tester, 'one');
    await tester.tap(find.text('Remove message'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove message'));
    await tester.pumpAndSettle();
    expect(backend.calls.single, ('redact', firstRoom.id, 'one', null));
    expect(controller.conversationObscured.value, isFalse);
  });

  genericTestWidgets(
    'Reply is first and quick reactions share one keyboard-accessible row',
    (tester) async {
      await showMessage(
        tester,
        actionMessage('one').copyWith(
          reactions: const [
            MessageReaction(
              key: '👍',
              count: 1,
              senders: ['You'],
              selected: true,
            ),
          ],
        ),
      );
      await openMenu(tester, 'one');
      final thumbs = find.bySemanticsLabel('Remove thumbs up');
      final heart = find.bySemanticsLabel('React with heart');
      final more = find.bySemanticsLabel('Choose emoji…');
      expect(
        tester.getSemantics(thumbs).flagsCollection.isToggled,
        Tristate.isTrue,
      );
      expect(
        tester.getSemantics(heart).flagsCollection.isToggled,
        Tristate.isFalse,
      );
      final rowY = tester.getCenter(thumbs).dy;
      expect(tester.getCenter(find.text('Reply')).dy, lessThan(rowY));
      expect(tester.getCenter(heart).dy, rowY);
      expect(tester.getCenter(more).dy, rowY);
      expect(tester.getCenter(find.text('Copy text')).dy, greaterThan(rowY));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Replying to You'), findsOneWidget);
      expect(controller.conversationObscured.value, isFalse);

      await openMenu(tester, 'one');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(
        tester
            .getSemantics(find.text('Edit message'))
            .flagsCollection
            .isFocused,
        Tristate.isTrue,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(backend.calls.single, ('react', firstRoom.id, 'one', '❤️'));
      await openMenu(tester, 'one');
      await tester.tap(thumbs);
      await tester.pumpAndSettle();
      expect(backend.calls.last, ('react', firstRoom.id, 'one', '👍'));
    },
    variant: TargetPlatformVariant.desktop(),
  );

  genericTestWidgets(
    'recent reactions lead the quick row, which wraps into aligned rows',
    (tester) async {
      final message = actionMessage('one');
      await showMessage(tester, message);
      for (final emoji in ['🚀', '🙏', '😭', '🔥', '❤️']) {
        await controller.toggleReaction(firstRoom.id, message, emoji);
      }
      await tester.pumpAndSettle();
      await openMenu(tester, 'one');
      Offset at(String emoji) => tester.getCenter(find.text(emoji));
      final more = tester.getCenter(find.bySemanticsLabel('Choose emoji…'));
      // Ten emoji: the recent ones, then the defaults not used recently.
      const first = ['❤️', '🔥', '😭', '🙏', '🚀', '👍'];
      const second = ['😂', '🎉', '👀', '✅'];
      for (final emoji in first) {
        expect(at(emoji).dy, at(first.first).dy, reason: emoji);
      }
      for (final (column, emoji) in second.indexed) {
        expect(at(emoji).dy, greaterThan(at(first.first).dy), reason: emoji);
        // The second row's columns line up under the first's.
        expect(at(emoji).dx, closeTo(at(first[column]).dx, .5), reason: emoji);
      }
      expect(more.dy, at(second.first).dy);
      expect(more.dx, closeTo(at(first[second.length]).dx, .5));
      expect(find.bySemanticsLabel('React with 🚀'), findsOneWidget);
      await tester.tap(find.text('🔥'));
      await tester.pumpAndSettle();
      expect(backend.calls.last, ('react', firstRoom.id, 'one', '🔥'));
    },
    variant: TargetPlatformVariant.desktop(),
  );

  genericTestWidgets(
    'failed hidden removals expose cancellation without a false retry',
    (tester) async {
      await showMessage(
        tester,
        actionMessage('one').copyWith(
          canReact: false,
          canReply: false,
          canEdit: false,
          canRedact: false,
          pendingChanges: const [
            PendingChange(
              transactionId: 'removal-transaction',
              kind: 'removal',
              failed: true,
              canRetry: false,
            ),
          ],
        ),
      );
      await openMenu(tester, 'one');
      expect(find.text('Retry removal'), findsNothing);
      await tester.tap(find.text('Cancel removal'));
      await tester.pumpAndSettle();
      expect(backend.calls.single, (
        'cancel',
        firstRoom.id,
        'removal-transaction',
        null,
      ));
    },
  );

  genericTestWidgets(
    'reaction labels use the button cursor and toggle their key',
    (tester) async {
      await showMessage(
        tester,
        actionMessage('one').copyWith(
          reactions: const [
            MessageReaction(
              key: '👍',
              count: 2,
              senders: ['You', 'Peer'],
              selected: true,
            ),
          ],
        ),
      );
      final mouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        pointer: 1,
      );
      final body =
          tester.getTopLeft(find.byKey(const ValueKey('message-body-one'))) +
          const Offset(4, 5);
      await mouse.addPointer(location: body);
      await tester.pump();
      MouseCursor? cursor() =>
          tester.binding.mouseTracker.debugDeviceActiveCursor(1);
      expect(cursor(), SystemMouseCursors.text);
      final label = tester.getCenter(find.text('👍 2'));
      await mouse.moveTo(label);
      await tester.pump();
      final expected = defaultTargetPlatform == TargetPlatform.macOS
          ? SystemMouseCursors.basic
          : SystemMouseCursors.click;
      expect(cursor(), expected);
      await mouse.down(label);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(backend.calls.single, ('react', firstRoom.id, 'one', '👍'));
      await mouse.moveTo(body);
      await tester.pump();
      expect(cursor(), SystemMouseCursors.text);
      await mouse.removePointer();
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.desktop(),
  );

  genericTestWidgets(
    'removed messages without queued work have no empty action button',
    (tester) async {
      await showMessage(
        tester,
        actionMessage('removed').copyWith(
          kind: MessageKind.redacted,
          body: 'Message removed',
          canReply: false,
          canEdit: false,
          canReact: false,
          canRedact: false,
        ),
      );
      expect(findGlassTooltip('Message actions'), findsNothing);
    },
  );

  genericTestWidgets(
    'actions are accessible before pointer hover and activate from the keyboard',
    (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await showMessage(tester, actionMessage('one'));
        final actions = find.bySemanticsLabel('Message actions');
        expect(actions, findsOneWidget);
        final data = tester.getSemantics(actions).getSemanticsData();
        expect(data.flagsCollection.isButton, isTrue);
        expect(data.hasAction(SemanticsAction.tap), isTrue);
        // Selectable conversation, then the row action, precede the composer.
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.text('Copy text'), findsOneWidget);
        expect(controller.conversationObscured.value, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(controller.conversationObscured.value, isFalse);
      } finally {
        semantics.dispose();
      }
    },
  );

  for (final key in [
    LogicalKeyboardKey.space,
    LogicalKeyboardKey.contextMenu,
    LogicalKeyboardKey.f10,
  ]) {
    genericTestWidgets('focused message actions accept ${key.keyLabel}', (
      tester,
    ) async {
      await showMessage(tester, actionMessage('one'));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      if (key == LogicalKeyboardKey.f10) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.sendKeyEvent(key);
      if (key == LogicalKeyboardKey.f10) {
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      }
      await tester.pumpAndSettle();
      expect(find.text('Copy text'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
      expect(backend.calls, isEmpty);
    });
  }

  genericTestWidgets(
    'modified Enter does not activate the focused row action',
    (tester) async {
      await showMessage(tester, actionMessage('one'));
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(find.text('Copy text'), findsNothing);
      expect(controller.conversationObscured.value, isFalse);
    },
  );

  genericTestWidgets('the unhovered row action accepts an accessibility tap', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    try {
      await showMessage(tester, actionMessage('one'));
      final node = tester.getSemantics(
        find.bySemanticsLabel('Message actions'),
      );
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(find.text('Copy text'), findsOneWidget);
      expect(controller.conversationObscured.value, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(controller.conversationObscured.value, isFalse);
    } finally {
      semantics.dispose();
    }
  });

  group('hover actions', () {
    final everyAction = MessageHoverAction.values.toSet();
    final bar = find.byKey(const ValueKey('message-hover-actions'));
    Finder button(MessageHoverAction action) =>
        find.byKey(ValueKey('message-hover-${action.name}'));

    Future<TestGesture> hover(WidgetTester tester, String id) async {
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(
        location:
            tester.getTopLeft(find.byKey(ValueKey('message-body-$id'))) +
            const Offset(4, 5),
      );
      await tester.pump();
      return mouse;
    }

    Future<void> click(
      WidgetTester tester,
      TestGesture mouse,
      Finder target,
    ) async {
      final point = tester.getCenter(target);
      await mouse.moveTo(point);
      await tester.pump();
      await mouse.down(point);
      await mouse.up();
      await tester.pumpAndSettle();
    }

    List<bool> recordObscured() {
      final changes = <bool>[];
      controller.conversationObscured.addListener(
        () => changes.add(controller.conversationObscured.value),
      );
      return changes;
    }

    test('are offered on the desktop platforms only', () {
      expect(
        [
          for (final platform in TargetPlatform.values)
            if (MessageHoverAction.supportedOn(platform)) platform,
        ],
        unorderedEquals([
          TargetPlatform.macOS,
          TargetPlatform.windows,
          TargetPlatform.linux,
        ]),
      );
    });

    genericTestWidgets(
      'appear under the pointer in menu order, only where the menu offers them',
      (tester) async {
        await showMessage(
          tester,
          actionMessage('one'),
          hoverActions: everyAction,
        );
        expect(bar, findsNothing);
        final mouse = await hover(tester, 'one');
        expect(bar, findsOneWidget);
        // The fixture backend has neither threads nor forwarding.
        expect(button(MessageHoverAction.thread), findsNothing);
        expect(button(MessageHoverAction.forward), findsNothing);
        final shown = [
          MessageHoverAction.reply,
          MessageHoverAction.react,
          MessageHoverAction.edit,
          MessageHoverAction.copy,
        ];
        final centres = [for (final a in shown) tester.getCenter(button(a)).dx];
        expect(centres, orderedEquals([...centres]..sort()));
        final more = tester.getRect(findGlassTooltip('Message actions'));
        expect(tester.getRect(bar).right, more.left);
        expect(tester.getRect(bar).top, more.top);
        // Without read receipts the actions keep to the row's right edge.
        expect(more.right, tester.getRect(find.byType(MessageActions)).right);
        for (final a in shown) {
          expect(findGlassTooltip(a.label), findsOneWidget);
        }

        await mouse.moveTo(
          tester.getCenter(find.byKey(const ValueKey('message-input'))),
        );
        await tester.pump();
        expect(bar, findsNothing);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.desktop(),
    );

    // A one-line message with someone's read receipt on it.
    ChatMessage read() {
      final plain = actionMessage('read');
      return ChatMessage(
        id: plain.id,
        eventId: plain.eventId,
        senderId: plain.senderId,
        senderName: plain.senderName,
        body: plain.body,
        timestamp: plain.timestamp,
        isOwn: true,
        canReply: true,
        canEdit: true,
        canRedact: true,
        canReact: true,
        readers: [(userId: '@peer:test', timestamp: DateTime(2026))],
      );
    }

    final receipts = find.byKey(const ValueKey(r'read-receipts-$event-read'));

    genericTestWidgets(
      'stay left of read receipts, which the pointer can still reach',
      (tester) async {
        await showMessage(tester, read(), hoverActions: everyAction);
        final mouse = await hover(tester, 'read');
        final readers = tester.getRect(receipts);
        final more = tester.getRect(findGlassTooltip('Message actions'));
        // One line: the actions and the receipts share its height.
        expect(more.top, lessThan(readers.bottom));
        expect(readers.top, lessThan(more.bottom));
        // The toolbar stays whole and ends just left of the receipts.
        expect(tester.getRect(bar).right, more.left);
        expect(more.right, lessThanOrEqualTo(readers.left));
        expect(tester.getRect(bar).overlaps(readers), isFalse);
        // Moving onto the receipts keeps the row hovered; they stay on top.
        await mouse.moveTo(readers.center);
        await tester.pump();
        expect(bar, findsOneWidget);
        expect(receipts.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.desktop(),
    );

    genericTestWidgets(
      'without hover buttons, the actions button keeps its gutter beside receipts',
      (tester) async {
        await showMessage(tester, read());
        await hover(tester, 'read');
        expect(bar, findsNothing);
        final more = tester.getRect(findGlassTooltip('Message actions'));
        expect(more.right, tester.getRect(find.byType(MessageActions)).right);
        expect(more.overlaps(tester.getRect(receipts)), isFalse);
        expect(receipts.hitTestable(), findsOneWidget);
      },
      variant: TargetPlatformVariant.desktop(),
    );

    genericTestWidgets('leave out edit on another person\'s message', (
      tester,
    ) async {
      await showMessage(
        tester,
        actionMessage('peer', own: false),
        hoverActions: everyAction,
      );
      await hover(tester, 'peer');
      expect(button(MessageHoverAction.edit), findsNothing);
      expect(button(MessageHoverAction.reply), findsOneWidget);
      expect(button(MessageHoverAction.react), findsOneWidget);
      expect(button(MessageHoverAction.copy), findsOneWidget);
    }, variant: TargetPlatformVariant.desktop());

    genericTestWidgets('are absent until chosen, leaving the actions button', (
      tester,
    ) async {
      await showMessage(tester, actionMessage('one'));
      await hover(tester, 'one');
      expect(bar, findsNothing);
      final more = find.descendant(
        of: findGlassTooltip('Message actions'),
        matching: find.byType(DecoratedBox),
      );
      expect(more, findsOneWidget);
      expect(
        (tester.widget<DecoratedBox>(more).decoration as BoxDecoration)
            .borderRadius,
        BorderRadius.circular(4),
      );
    }, variant: TargetPlatformVariant.desktop());

    genericTestWidgets('never appear on iOS', (tester) async {
      await showMessage(
        tester,
        actionMessage('one'),
        hoverActions: everyAction,
      );
      await hover(tester, 'one');
      expect(bar, findsNothing);
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    genericTestWidgets('reply starts the menu\'s reply without pausing reads', (
      tester,
    ) async {
      await showMessage(
        tester,
        actionMessage('peer', own: false),
        hoverActions: {MessageHoverAction.reply},
      );
      final mouse = await hover(tester, 'peer');
      final obscured = recordObscured();
      await click(tester, mouse, button(MessageHoverAction.reply));
      expect(find.text('Replying to Peer'), findsOneWidget);
      expect(obscured, isEmpty);
      await tester.enterText(input, 'A hover reply');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(backend.calls.single, (
        'reply',
        firstRoom.id,
        'peer',
        'A hover reply',
      ));
    }, variant: TargetPlatformVariant.desktop());

    genericTestWidgets(
      'edit opens the message in the composer and keeps the draft',
      (tester) async {
        await showMessage(
          tester,
          actionMessage('one'),
          hoverActions: {MessageHoverAction.edit},
        );
        final mouse = await hover(tester, 'one');
        final obscured = recordObscured();
        await click(tester, mouse, button(MessageHoverAction.edit));
        expect(find.text('Editing your message'), findsOneWidget);
        expect(inputText(tester), 'Original text');
        expect(controller.draftFor(firstRoom.id), 'An ordinary draft');
        expect(obscured, isEmpty);
      },
      variant: TargetPlatformVariant.desktop(),
    );

    genericTestWidgets('copy puts the message text on the clipboard', (
      tester,
    ) async {
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await showMessage(
        tester,
        actionMessage('one'),
        hoverActions: {MessageHoverAction.copy},
      );
      final mouse = await hover(tester, 'one');
      await click(tester, mouse, button(MessageHoverAction.copy));
      expect(copied, 'Original text');
      expect(backend.calls, isEmpty);
    }, variant: TargetPlatformVariant.desktop());

    genericTestWidgets(
      'react asks with the menu\'s reaction row, then toggles it',
      (tester) async {
        await showMessage(
          tester,
          actionMessage('one'),
          hoverActions: {MessageHoverAction.react},
        );
        final mouse = await hover(tester, 'one');
        await click(tester, mouse, button(MessageHoverAction.react));
        expect(find.text('👍'), findsOneWidget);
        expect(find.text('Copy text'), findsNothing);
        expect(controller.conversationObscured.value, isTrue);
        // The hover buttons stay while their reaction row covers the row.
        expect(bar, findsOneWidget);
        await click(tester, mouse, find.text('👍'));
        expect(backend.calls.single, ('react', firstRoom.id, 'one', '👍'));
        expect(controller.conversationObscured.value, isFalse);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant.desktop(),
    );
  });
}
