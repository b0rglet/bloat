import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:bloat/app/bloat_app.dart';
import 'package:bloat/app/connected_account.dart';
import 'package:bloat/app/mobile_shell.dart';
import 'package:bloat/app/mobile_side_navigation.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/send_button.dart';
import 'package:bloat/features/timeline/reaction_picker.dart';
import 'package:bloat/core/mobile_push.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _DelayedRooms extends ThreadedPreviewBackend {
  final updates = StreamController<RoomListUpdate>.broadcast(sync: true);

  @override
  Stream<RoomListUpdate> watchRooms() => updates.stream;

  void publish({bool ready = false}) {
    updates.add(
      RoomListUpdate(
        status: ConnectionStatus.online,
        rooms: [
          const ChatRoom(id: '!preview-0:local.preview', name: 'General'),
          if (ready)
            const ChatRoom(id: '!preview-1:local.preview', name: 'Design'),
        ],
      ),
    );
  }
}

class _LongRoomList extends PreviewBackend {
  _LongRoomList([this.userId = '@reader:test']);
  @override
  final String userId;
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(
      status: ConnectionStatus.online,
      rooms: List.generate(
        80,
        (i) => ChatRoom(
          id: '!r$i:test',
          name: 'Room ${i.toString().padLeft(2, '0')}',
        ),
      ),
    ),
  );
}

void main() {
  void phoneTest(String name, WidgetTesterCallback body) =>
      testWidgets(name, (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        tester.view.viewPadding = const FakeViewPadding(top: 54, bottom: 34);
        addTearDown(tester.view.reset);
        final messenger = tester.binding.defaultBinaryMessenger;
        const channel = EventChannel('fold_layout/layout');
        messenger.setMockStreamHandler(
          channel,
          MockStreamHandler.inline(onListen: (_, _) {}),
        );
        addTearDown(() => messenger.setMockStreamHandler(channel, null));
        await body(tester);
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
      }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  phoneTest('a notification tap dismisses Settings and shows its room', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    Map<String, String>? target;
    messenger.setMockMethodCallHandler(MobilePushService.channel, (call) async {
      if (call.method == 'takeAction') return target;
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(MobilePushService.channel, null),
    );
    final preview = ThreadedPreviewBackend();
    await tester.pumpWidget(BloatApp(initialBackend: preview));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mobile-tab-Settings')));
    await tester.pumpAndSettle();
    final settings = find.byKey(const ValueKey('mobile-settings-appearance'));
    expect(settings, findsOneWidget);
    target = {
      'account': preview.userId,
      'room': '!preview-1:local.preview',
      'event': r'$preview-!preview-1:local.preview-2',
    };
    await messenger.handlePlatformMessage(
      MobilePushService.channel.name,
      const StandardMethodCodec().encodeMethodCall(const MethodCall('action')),
      (_) {},
    );
    await tester.pumpAndSettle();
    expect(settings, findsNothing);
    expect(
      find.byKey(const ValueKey('message-input')).hitTestable(),
      findsOneWidget,
    );
  });

  for (final interaction in ['typing', 'threads', 'typing before paint']) {
    phoneTest('a delayed tap does not interrupt $interaction', (tester) async {
      final backend = _DelayedRooms();
      addTearDown(backend.updates.close);
      final messenger = tester.binding.defaultBinaryMessenger;
      Map<String, String>? target;
      messenger.setMockMethodCallHandler(MobilePushService.channel, (
        call,
      ) async {
        if (call.method == 'takeAction') return target;
        return null;
      });
      addTearDown(
        () =>
            messenger.setMockMethodCallHandler(MobilePushService.channel, null),
      );
      await tester.pumpWidget(BloatApp(initialBackend: backend));
      backend.publish();
      await tester.pumpAndSettle();
      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      final controller = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      target = {
        'account': backend.userId,
        'room': '!preview-1:local.preview',
        'event': r'$preview-!preview-1:local.preview-2',
      };
      Future<void> tapAlert() async {
        await messenger.handlePlatformMessage(
          MobilePushService.channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('action'),
          ),
          (_) {},
        );
        await tester.pump();
      }

      await tapAlert();
      if (interaction == 'typing before paint') backend.publish(ready: true);
      if (interaction == 'threads') {
        controller.showThreads();
      } else {
        controller.saveComposerText(controller.selection.value!.id, 'Draft');
      }
      if (interaction != 'typing before paint') backend.publish(ready: true);
      await tester.pumpAndSettle();
      expect(controller.selection.value!.name, 'General');
      expect(controller.notificationEvent.value, isNull);
      // A newer tap takes a fresh snapshot and should now succeed.
      await tapAlert();
      await tester.pumpAndSettle();
      expect(controller.selection.value!.name, 'Design');
    });
  }

  phoneTest('a failed second account can be retried from Accounts', (
    tester,
  ) async {
    final available = _LongRoomList('@available:test');
    final unavailable = _LongRoomList('@recoverable:test');
    var attempts = 0;
    await tester.pumpWidget(
      BloatApp(
        loadAccounts: () async => [
          AccountRestoreRequest(
            id: available.userId,
            userId: available.userId,
            restore: () async => available,
          ),
          AccountRestoreRequest(
            id: unavailable.userId,
            userId: unavailable.userId,
            restore: () async {
              if (++attempts == 1) throw StateError('Unavailable');
              return unavailable;
            },
            removeSavedSignIn: () async {},
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('mobile-tab-Account')));
    await tester.pumpAndSettle();
    expect(find.text('Remove saved sign-in'), findsOneWidget);
    await tester.tap(find.text('Retry sign-in'));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('Retry sign-in'), findsNothing);
    expect(find.text(unavailable.userId), findsOneWidget);
  });

  for (final last in [false, true]) {
    phoneTest(
      last ? 'removing the last saved sign-in withdraws the device push token' : 'removing one of several saved sign-ins keeps the device push token',
      (tester) async {
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <String>[];
        messenger.setMockMethodCallHandler(MobilePushService.channel, (
          call,
        ) async {
          calls.add(call.method);
          return null;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(
            MobilePushService.channel,
            null,
          ),
        );
        final available = _LongRoomList('@available:test');
        await tester.pumpWidget(
          BloatApp(
            loadAccounts: () async => [
              if (!last)
                AccountRestoreRequest(
                  id: available.userId,
                  userId: available.userId,
                  restore: () async => available,
                ),
              AccountRestoreRequest(
                id: '@broken:test',
                userId: '@broken:test',
                restore: () async => throw StateError('Unavailable'),
                removeSavedSignIn: () async {},
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        if (!last) {
          await tester.tap(find.byKey(const ValueKey('mobile-tab-Account')));
          await tester.pumpAndSettle();
        }
        final remove = find.text('Remove saved sign-in');
        await tester.ensureVisible(remove.first);
        await tester.tap(remove.first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Remove saved sign-in').last);
        await tester.pumpAndSettle();
        expect(find.text('@broken:test'), findsNothing);
        expect(calls.contains('unregister'), last);
      },
    );
  }

  for (final last in [false, true]) {
    phoneTest(
      last ? 'a removal finished at launch withdraws the device push token' : 'a removal finished at launch clears its alerts and keeps the token',
      (tester) async {
        final messenger = tester.binding.defaultBinaryMessenger;
        final calls = <(String, Object?)>[];
        messenger.setMockMethodCallHandler(MobilePushService.channel, (
          call,
        ) async {
          calls.add((call.method, call.arguments));
          return null;
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(
            MobilePushService.channel,
            null,
          ),
        );
        final available = _LongRoomList('@available:test');
        await tester.pumpWidget(
          BloatApp(
            loadAccounts: () async => [
              if (!last)
                AccountRestoreRequest(
                  id: available.userId,
                  userId: available.userId,
                  restore: () async => available,
                ),
              // An interrupted Remove saved sign-in completes while restoring.
              AccountRestoreRequest(
                id: '@removed:test',
                userId: '@removed:test',
                restore: () async => null,
                removeSavedSignIn: () async {},
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('@removed:test'), findsNothing);
        expect(calls, contains(('clear', '@removed:test')));
        expect(calls.any((call) => call.$1 == 'unregister'), last);
      },
    );
  }

  phoneTest('room can be reopened while its previous route is animating out', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('back-to-chats')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    final tile = tester.widget<CupertinoListTile>(
      find
          .ancestor(
            of: find.text('General', skipOffstage: false),
            matching: find.byType(CupertinoListTile, skipOffstage: false),
          )
          .first,
    );
    tile.onTap!();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(
      find.byKey(const ValueKey('message-input')).hitTestable(),
      findsOneWidget,
    );
  });

  phoneTest('the message field underlines misspelled words', (tester) async {
    tester.platformDispatcher.nativeSpellCheckServiceDefinedTestValue = true;
    addTearDown(tester.platformDispatcher.clearNativeSpellCheckServiceDefined);
    final messenger = tester.binding.defaultBinaryMessenger;
    final checked = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.spellCheck, (call) async {
      final text = (call.arguments as List)[1] as String;
      checked.add(text);
      final start = text.indexOf('teh');
      return [
        if (start >= 0)
          {
            'startIndex': start,
            'endIndex': start + 3,
            'suggestions': ['the', 'ten'],
          },
      ];
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.spellCheck, null),
    );
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byKey(const ValueKey('message-input')),
      matching: find.byType(EditableText),
    );
    expect(tester.state<EditableTextState>(field).spellCheckEnabled, isTrue);
    await tester.enterText(field, 'see teh cat');
    await tester.pumpAndSettle();
    expect(checked, contains('see teh cat'));
    final shown = tester.state<EditableTextState>(field).renderEditable.text!;
    final misspelled = <String>[];
    shown.visitChildren((span) {
      if (span is TextSpan &&
          span.style?.decorationStyle ==
              CupertinoTextField.cupertinoMisspelledTextStyle.decorationStyle &&
          span.style?.decoration == TextDecoration.underline) {
        misspelled.add(span.text!);
      }
      return true;
    });
    expect(misspelled, ['teh']);
  });

  testWidgets('fields stay unchecked without a platform spell checker', (
    tester,
  ) async {
    await tester.pumpWidget(
      const BloatApplication(home: BloatTextField(spellCheck: true)),
    );
    expect(
      tester
          .state<EditableTextState>(find.byType(EditableText))
          .spellCheckEnabled,
      isFalse,
    );
    expect(tester.takeException(), isNull);
  });

  phoneTest('send is a circle at the end of the field, beside the last line', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    final bar = find.byKey(const ValueKey('composer-glass'));
    final input = find.descendant(of: bar, matching: find.byType(EditableText));
    final send = find.byKey(const ValueKey('send-message'));
    Rect circle() => tester.getRect(
      find.descendant(of: send, matching: find.byType(DecoratedBox)).last,
    );
    expect(send, findsNothing);
    await tester.enterText(input, 'Hi');
    await tester.pumpAndSettle();
    expect(tester.widget(send), isA<ComposerSendButton>());
    expect(find.bySemanticsLabel('Send message'), findsOneWidget);
    // A single line keeps the field one touch target tall. The send button
    // fills that target with a smaller circle, concentric with the field's
    // rounded end.
    const line = ComposerSendButton.extent;
    var field = tester.getRect(bar);
    expect(field.height, line);
    expect(tester.getSize(send), const Size.square(line));
    expect(circle().size, const Size.square(ComposerSendButton.diameter));
    expect(field.right - circle().center.dx, closeTo(line / 2, .5));
    expect(circle().center.dy, closeTo(field.center.dy, .5));
    // As the message grows, the controls stay beside its last line.
    await tester.enterText(
      input,
      List.filled(12, 'A longer message').join(' '),
    );
    await tester.pumpAndSettle();
    field = tester.getRect(bar);
    expect(field.height, greaterThan(line * 2));
    expect(field.bottom - circle().center.dy, closeTo(line / 2, .5));
    expect(field.right - circle().center.dx, closeTo(line / 2, .5));
    for (final control in ['composer-format', 'composer-stickers']) {
      expect(
        tester.getCenter(find.byKey(ValueKey(control))).dy,
        closeTo(circle().center.dy, .5),
        reason: control,
      );
    }
  });

  phoneTest('the reaction bar leads with recent reactions, as many as fit', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('General'));
    await tester.pumpAndSettle();
    final controller = tester
        .widget<MobileShell>(find.byType(MobileShell))
        .controller;
    final message = controller.timeline.value.messages.last;
    for (final emoji in ['🚀', '🙏', '😭', '🔥', '❤️']) {
      await controller.toggleReaction(
        controller.selection.value!.id,
        message,
        emoji,
      );
      await tester.pumpAndSettle();
    }
    final expected = quickReactions(controller.pickerRecents.reactions);
    expect(expected, [
      '❤️',
      '🔥',
      '😭',
      '🙏',
      '🚀',
      '👍',
      '😂',
      '🎉',
      '👀',
      '✅',
    ]);
    List<String> shown() => [
      for (final emoji in expected)
        if (find
            .byKey(ValueKey('quick-reaction-$emoji'))
            .hitTestable()
            .evaluate()
            .isNotEmpty)
          emoji,
    ];
    Future<void> open() async {
      final id = controller.timeline.value.messages.last.id;
      await tester.longPress(find.byKey(ValueKey('message-body-$id')));
      await tester.pumpAndSettle();
    }

    // A portrait phone fits seven beside the emoji button, in order.
    await open();
    final bar = find.byKey(const ValueKey('message-reaction-bar'));
    expect(shown(), expected.take(7));
    expect(tester.getRect(bar).left, greaterThanOrEqualTo(0));
    expect(tester.getRect(bar).right, lessThanOrEqualTo(390));
    expect(find.bySemanticsLabel('Remove heart'), findsOneWidget);
    expect(find.bySemanticsLabel('React with 🎉'), findsNothing);
    await tester.tapAt(const Offset(195, 20));
    await tester.pumpAndSettle();
    // A wider pane shows all ten, and never more.
    tester.view.physicalSize = const Size(956, 440);
    tester.view.viewPadding = const FakeViewPadding(left: 62, right: 62);
    await tester.pumpAndSettle();
    await open();
    expect(shown(), expected);
    expect(
      find.descendant(of: bar, matching: find.byType(CupertinoButton)),
      findsNWidgets(maxQuickReactions + 1),
    );
  });

  phoneTest('the latest-messages control is a round glass button', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: ThreadedPreviewBackend()));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Music exchange'));
    await tester.pumpAndSettle();
    final latest = find.byKey(const ValueKey('timeline-latest'));
    expect(latest, findsNothing);
    await tester.drag(
      find.byKey(const ValueKey('timeline-viewport')),
      const Offset(0, 500),
    );
    await tester.pumpAndSettle();
    expect(latest, findsOneWidget);
    expect(tester.widget(latest), isA<MobileToolbarButton>());
    expect(find.text('Latest messages'), findsNothing);
    expect(find.bySemanticsLabel('Latest messages'), findsOneWidget);
    final size = tester.getSize(latest);
    expect(size.width, MobileToolbarButton.extent);
    expect(size.height, MobileToolbarButton.extent);
    // It sits above the composer, aligned with its trailing edge.
    final field = tester.getRect(find.byKey(const ValueKey('composer-glass')));
    expect(tester.getRect(latest).bottom, lessThan(field.top));
    expect(tester.getRect(latest).right, closeTo(field.right, .5));
    await tester.tap(latest);
    await tester.pumpAndSettle();
    expect(latest, findsNothing);
  });

  phoneTest('Chats restores its list position after Account and filtering', (
    tester,
  ) async {
    await tester.pumpWidget(BloatApp(initialBackend: _LongRoomList()));
    await tester.pumpAndSettle();
    final room = find.text('Room 24');
    final list = find
        .descendant(
          of: find.byType(ListView),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.scrollUntilVisible(room, 270, scrollable: list);
    await tester.pumpAndSettle();
    final position = tester.getTopLeft(room);
    Future<void> tab(String name) async {
      await tester.tap(find.byKey(ValueKey('mobile-tab-$name')));
      await tester.pumpAndSettle();
    }

    await tab('Account');
    expect(find.text('Add account').hitTestable(), findsOneWidget);
    await tab('Chats');
    expect(tester.getTopLeft(room), position);
    final filter = find.byType(CupertinoSearchTextField);
    await tester.enterText(filter, 'Room 02');
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(CupertinoListTile, 'Room 02').hitTestable(),
      findsOneWidget,
    );
    await tester.enterText(filter, '');
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(room), position);
  });

  phoneTest(
    'VoiceOver identifies the selected account after switching accounts',
    (tester) async {
      await tester.pumpWidget(
        BloatApp(
          initialBackends: [
            _LongRoomList('@first:test'),
            _LongRoomList('@second:test'),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mobile-tab-Account')));
      await tester.pumpAndSettle();
      Tristate selected(String name) =>
          tester.getSemantics(find.text(name)).flagsCollection.isSelected;
      expect(selected('@first:test'), Tristate.isTrue);
      expect(selected('@second:test'), Tristate.isFalse);
      await tester.tap(find.text('@second:test'));
      await tester.pumpAndSettle();
      expect(selected('@second:test'), Tristate.isTrue);
      expect(selected('@first:test'), Tristate.isFalse);
    },
  );

  phoneTest(
    'Appearance choices stay reachable with large text on a small phone',
    (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.viewPadding = const FakeViewPadding(top: 20);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mobile-tab-Settings')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('mobile-settings-appearance')),
      );
      await tester.pumpAndSettle();
      final row = find.text('Time format');
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row.hitTestable());
      await tester.pumpAndSettle();
      await tester.tap(find.text('12-hour').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('12-hour').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  phoneTest(
    'edge swipe cannot leave a room while a room details change is pending',
    (tester) async {
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('mobile-room-title')));
      await tester.pumpAndSettle();
      final owner = tester
          .widget<MobileShell>(find.byType(MobileShell))
          .controller;
      final finish = owner.beginInspectorOperation(owner.selection.value!.id);
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(1, 340), const Offset(340, 0));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('copy-room-id')).hitTestable(),
        findsOneWidget,
      );
      finish();
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Back to room'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(1, 340), const Offset(340, 0));
      await tester.pumpAndSettle();
      expect(
        find.byType(CupertinoSearchTextField).hitTestable(),
        findsOneWidget,
      );
    },
  );

  phoneTest(
    'a wide landscape phone keeps the room and draft in one pane when the keyboard opens',
    (tester) async {
      await tester.pumpWidget(
        BloatApp(initialBackend: ThreadedPreviewBackend()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('General'));
      await tester.pumpAndSettle();
      final bar = find.byKey(const ValueKey('composer-glass'));
      final input = find.descendant(
        of: bar,
        matching: find.byType(EditableText),
      );
      await tester.enterText(input, 'Landscape draft');
      final editor = tester.state<EditableTextState>(input);
      tester.view.physicalSize = const Size(956, 440);
      tester.view.viewPadding = const FakeViewPadding(
        left: 62,
        right: 62,
        bottom: 21,
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('mobile-tab-Chats')).hitTestable(),
        findsNothing,
      );
      for (final bottom in [200.0, 0.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: bottom);
        await tester.pumpAndSettle();
        expect(
          find.byType(CupertinoSearchTextField).hitTestable(),
          findsNothing,
        );
        expect(tester.state<EditableTextState>(input), same(editor));
        expect(editor.widget.focusNode.hasFocus, isTrue);
        expect(editor.widget.controller.text, 'Landscape draft');
        expect(tester.getBottomLeft(bar).dy, lessThanOrEqualTo(440 - bottom));
        expect(tester.takeException(), isNull);
      }
    },
  );
}
