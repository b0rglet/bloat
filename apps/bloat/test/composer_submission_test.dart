import 'dart:async';

import 'package:bloat/features/composer/send_button.dart';
import 'package:bloat/app/desktop_shell.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'concurrent_threads_test.dart' show PaneBackend;
import 'message_actions_controller_test.dart' show ActionBackend, actionMessage;
import 'thread_panes_test.dart' show settleController;

class _SubmissionBackend extends ActionBackend {
  final queued = <(String, String)>[];

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      Stream.value(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: 0,
          messages: const [],
        ),
      );

  @override
  Future<void> sendText(String roomId, String body) async {
    queued.add((roomId, body));
    await super.sendText(roomId, body);
  }
}

void main() {
  test(
    'controller rejects duplicate intake through either send entry point',
    () async {
      final backend = _SubmissionBackend()..sendGate = Completer<void>();
      final owner = ChatController(backend);
      addTearDown(owner.dispose);
      owner.saveComposerText(firstRoom.id, 'Queue once');
      final sending = owner.submitMessage(firstRoom.id, 'Queue once');
      final submission = owner.pendingSubmissions.value[firstRoom.id];
      expect(submission, isNotNull);
      await expectLater(
        owner.submitMessage(firstRoom.id, 'Queue once'),
        throwsA(isA<ChatFailure>()),
      );
      await expectLater(
        owner.sendText(firstRoom.id, 'Queue once'),
        throwsA(isA<ChatFailure>()),
      );
      expect(owner.pendingSubmissions.value[firstRoom.id], same(submission));
      expect(backend.queued, [(firstRoom.id, 'Queue once')]);
      backend.sendGate!.complete();
      await sending;
      expect(owner.pendingSubmissions.value, isEmpty);
      expect(owner.draftFor(firstRoom.id), isEmpty);
    },
  );

  test('pending intake is isolated by conversation and account', () async {
    final backend = _SubmissionBackend()..sendGate = Completer<void>();
    final otherBackend = _SubmissionBackend()..sendGate = Completer<void>();
    final owner = ChatController(backend);
    final otherOwner = ChatController(otherBackend);
    addTearDown(owner.dispose);
    addTearDown(otherOwner.dispose);
    final first = owner.sendText(firstRoom.id, 'First room');
    final second = owner.submitMessage(secondRoom.id, 'Second room');
    final other = otherOwner.submitMessage(firstRoom.id, 'Other account');
    expect(backend.queued, [
      (firstRoom.id, 'First room'),
      (secondRoom.id, 'Second room'),
    ]);
    expect(otherBackend.queued, [(firstRoom.id, 'Other account')]);
    expect(
      owner.pendingSubmissions.value.keys,
      containsAll([firstRoom.id, secondRoom.id]),
    );
    backend.sendGate!.complete();
    otherBackend.sendGate!.complete();
    await Future.wait([first, second, other]);
    expect(owner.pendingSubmissions.value, isEmpty);
    expect(otherOwner.pendingSubmissions.value, isEmpty);
  });

  test(
    'thread intake is shared across panes without blocking the main room',
    () async {
      final backend = PaneBackend()..sendGate = Completer<void>();
      final owner = ChatController(backend)..start();
      addTearDown(owner.dispose);
      await owner.selectRoom(firstRoom);
      await owner.openThread(firstRoom, r'$root');
      final pane = owner.threadPanel.value!;
      final view = backend.views.single..sendGate = Completer<void>();
      final key = pane.timeline.value.draftKey;
      final thread = pane.submitMessage(
        firstRoom.id,
        'Thread body',
        draftKey: key,
        threadRootId: r'$root',
      );
      expect(owner.pendingSubmissions.value[key], isNotNull);
      await expectLater(
        owner.submitMessage(
          firstRoom.id,
          'Thread body',
          draftKey: key,
          threadRootId: r'$root',
        ),
        throwsA(isA<ChatFailure>()),
      );
      final room = owner.submitMessage(firstRoom.id, 'Room body');
      expect(
        pane.pendingSubmissions.value.keys,
        containsAll([key, firstRoom.id]),
      );
      backend.sendGate!.complete();
      view.sendGate!.complete();
      await Future.wait([thread, room]);
      expect(view.sends, [(firstRoom.id, r'$root', 'Thread body')]);
      expect(backend.sends, isEmpty);
      expect(owner.pendingSubmissions.value, isEmpty);
    },
  );

  test(
    'late intake completion does not publish after account disposal',
    () async {
      final backend = _SubmissionBackend()..sendGate = Completer<void>();
      final owner = ChatController(backend);
      var publications = 0;
      owner.pendingSubmissions.addListener(() => publications++);
      final sending = owner.submitMessage(firstRoom.id, 'Pending');
      expect(publications, 1);
      await owner.dispose();
      backend.sendGate!.complete();
      await sending;
      expect(publications, 1);
    },
  );

  testWidgets(
    'room navigation retains busy state and observes successful intake',
    (tester) async {
      final backend = _SubmissionBackend()..sendGate = Completer<void>();
      final owner = ChatController(backend)..start();
      addTearDown(() async {
        if (!backend.sendGate!.isCompleted) backend.sendGate!.complete();
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, owner.dispose());
      });
      await owner.selectRoom(firstRoom);
      await tester.pumpWidget(
        BloatApplication(
          home: DesktopShell(
            controller: owner,
            onLogout: () async {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('message-input'));
      final send = find.byKey(const ValueKey('send-message'));
      await tester.enterText(input, 'Queue once');
      await tester.pump();
      await tester.tap(send);
      await tester.pump();
      expect(backend.queued, [(firstRoom.id, 'Queue once')]);
      await owner.selectRoom(secondRoom);
      await tester.pump();
      await owner.selectRoom(firstRoom);
      await tester.pump();
      expect(
        tester.widget<BloatTextField>(input).controller!.text,
        'Queue once',
      );
      expect(tester.widget<ComposerSendButton>(send).onPressed, isNull);
      expect(find.byType(BloatActivityIndicator), findsOneWidget);
      await tester.tap(send);
      await tester.tap(input);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(backend.queued, [(firstRoom.id, 'Queue once')]);
      backend.sendGate!.complete();
      await tester.pumpAndSettle();
      expect(owner.draftFor(firstRoom.id), isEmpty);
      expect(tester.widget<BloatTextField>(input).controller!.text, isEmpty);
      expect(find.byType(BloatActivityIndicator), findsNothing);
    },
  );

  for (final mode in ['plain', 'reply', 'edit']) {
    testWidgets(
      'a delayed $mode send leaves the cursor in the newly focused field',
      (tester) async {
        final gate = Completer<void>();
        final backend = _SubmissionBackend()
          ..sendGate = gate
          ..gate = gate;
        final owner = ChatController(backend);
        addTearDown(() async {
          if (!gate.isCompleted) gate.complete();
          await tester.pumpWidget(const SizedBox.shrink());
          await settleController(tester, owner.dispose());
        });
        if (mode == 'reply') {
          owner.beginReply(firstRoom.id, actionMessage('target', own: false));
        } else if (mode == 'edit') {
          owner.saveDraft(firstRoom.id, 'Ordinary draft');
          owner.beginEdit(firstRoom.id, actionMessage('target'));
        }
        const search = ValueKey('search');
        await tester.pumpWidget(
          BloatApplication(
            home: CupertinoPageScaffold(
              child: Column(
                children: [
                  const BloatTextField(key: search),
                  const Spacer(),
                  MessageComposer(controller: owner, room: firstRoom),
                ],
              ),
            ),
          ),
        );
        final input = find.byKey(const ValueKey('message-input'));
        await tester.enterText(input, 'Pending text');
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('send-message')));
        await tester.pump();
        expect(owner.pendingSubmissions.value, contains(firstRoom.id));
        expect(
          tester.widget<BloatTextField>(input).focusNode!.hasFocus,
          isTrue,
        );
        await tester.enterText(find.byKey(search), 'New query');
        await tester.pump();
        gate.complete();
        await tester.pumpAndSettle();
        expect(owner.pendingSubmissions.value, isEmpty);
        expect(
          tester.widget<BloatTextField>(input).controller!.text,
          mode == 'edit' ? 'Ordinary draft' : '',
        );
        final field = tester.widget<EditableText>(
          find.descendant(
            of: find.byKey(search),
            matching: find.byType(EditableText),
          ),
        );
        expect(field.focusNode.hasFocus, isTrue);
        expect(field.controller.text, 'New query');
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );

    for (final failure in [false, true]) {
      testWidgets(
        '$mode composer remount ${failure ? 'releases failed intake for retry' : 'observes successful intake'}',
        (tester) async {
          final gate = Completer<void>();
          final backend = _SubmissionBackend()
            ..sendGate = gate
            ..gate = gate
            ..failSend = failure
            ..fail = failure;
          final owner = ChatController(backend);
          addTearDown(() async {
            if (!gate.isCompleted) gate.complete();
            await tester.pumpWidget(const SizedBox.shrink());
            await settleController(tester, owner.dispose());
          });
          if (mode == 'reply') {
            owner.beginReply(firstRoom.id, actionMessage('target', own: false));
          } else if (mode == 'edit') {
            owner.saveDraft(firstRoom.id, 'Ordinary draft');
            owner.beginEdit(firstRoom.id, actionMessage('target'));
          }
          Future<void> show(ChatRoom room) => tester.pumpWidget(
            BloatApplication(
              home: CupertinoPageScaffold(
                child: Column(
                  children: [
                    const Expanded(child: SizedBox()),
                    MessageComposer(
                      key: ValueKey(room.id),
                      controller: owner,
                      room: room,
                    ),
                  ],
                ),
              ),
            ),
          );
          final input = find.byKey(const ValueKey('message-input'));
          final send = find.byKey(const ValueKey('send-message'));
          await show(firstRoom);
          await tester.enterText(input, 'Pending text');
          await tester.pump();
          await tester.tap(send);
          await tester.pump();
          await show(secondRoom);
          await tester.enterText(input, 'Independent draft');
          await tester.pump();
          expect(tester.widget<ComposerSendButton>(send).onPressed, isNotNull);
          await show(firstRoom);
          expect(tester.widget<ComposerSendButton>(send).onPressed, isNull);
          gate.complete();
          await tester.pumpAndSettle();
          expect(owner.pendingSubmissions.value, isEmpty);
          expect(
            tester.widget<BloatTextField>(input).controller!.text,
            failure
                ? 'Pending text'
                : mode == 'edit'
                ? 'Ordinary draft'
                : '',
          );
          if (failure) {
            expect(
              tester.widget<ComposerSendButton>(send).onPressed,
              isNotNull,
            );
            backend.failSend = false;
            backend.fail = false;
            await tester.tap(send);
            await tester.pumpAndSettle();
            expect(backend.queued.length + backend.calls.length, 2);
            expect(
              tester.widget<BloatTextField>(input).controller!.text,
              mode == 'edit' ? 'Ordinary draft' : '',
            );
          } else {
            expect(backend.queued.length + backend.calls.length, 1);
          }
          expect(owner.draftFor(secondRoom.id), 'Independent draft');
        },
      );
    }
  }

  testWidgets('replacement composer keeps text changed during pending intake', (
    tester,
  ) async {
    final backend = _SubmissionBackend()..sendGate = Completer<void>();
    final owner = ChatController(backend);
    addTearDown(() async {
      if (!backend.sendGate!.isCompleted) backend.sendGate!.complete();
      await tester.pumpWidget(const SizedBox.shrink());
      await settleController(tester, owner.dispose());
    });
    Future<void> show(int instance) => tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Column(
            children: [
              const Expanded(child: SizedBox()),
              MessageComposer(
                key: ValueKey(instance),
                controller: owner,
                room: firstRoom,
              ),
            ],
          ),
        ),
      ),
    );
    final input = find.byKey(const ValueKey('message-input'));
    final send = find.byKey(const ValueKey('send-message'));
    await show(1);
    await tester.enterText(input, 'Submitted text');
    await tester.pump();
    await tester.tap(send);
    await tester.pump();
    await show(2);
    await tester.enterText(input, 'New text');
    await tester.pump();
    expect(tester.widget<ComposerSendButton>(send).onPressed, isNull);
    backend.sendGate!.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<BloatTextField>(input).controller!.text, 'New text');
    expect(tester.widget<ComposerSendButton>(send).onPressed, isNotNull);
    expect(owner.draftFor(firstRoom.id), 'New text');
    expect(backend.queued, [(firstRoom.id, 'Submitted text')]);
  });
}
