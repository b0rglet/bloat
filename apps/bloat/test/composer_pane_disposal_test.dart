import 'dart:async';

import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'message_identity_test.dart' show ActionPane, publish, row;

class _HeldPane extends ActionPane {
  Completer<void>? writeGate, enqueueGate;
  final writeStarted = Completer<void>();
  final closeStarted = Completer<void>();
  bool failEnqueue = false;

  @override
  Future<ChatBackend> createTimelineView() async {
    final view = _HeldPane();
    views.add(view);
    return view;
  }

  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    if (writeGate != null && !writeStarted.isCompleted) writeStarted.complete();
    await writeGate?.future;
    await super.saveWorkspace(value);
  }

  @override
  Future<void> closeTimeline(int subscriptionId) async {
    if (closeGates.containsKey(subscriptionId) && !closeStarted.isCompleted) {
      closeStarted.complete();
    }
    await super.closeTimeline(subscriptionId);
  }

  Future<void> _enqueue() async {
    await enqueueGate?.future;
    if (failEnqueue) throw const ChatFailure('The enqueue failed.');
  }

  @override
  Future<void> sendThreadText(String room, String root, String body) async {
    await _enqueue();
    await super.sendThreadText(room, root, body);
  }

  @override
  Future<void> replyMessage(String room, String id, String body) async {
    await _enqueue();
    await super.replyMessage(room, id, body);
  }

  @override
  Future<void> editMessage(String room, String id, String body) async {
    await _enqueue();
    await super.editMessage(room, id, body);
  }
}

class _PendingThread {
  _PendingThread(this.backend, this.owner, this.pane, this.view, this.mode);

  final _HeldPane backend, view;
  final ChatController owner, pane;
  final String mode;
  String get key => conversationKey(firstRoom.id, r'$root');
  static const body = 'Submitted text';
  static const ordinaryDraft = 'Unsent ordinary draft';

  static Future<_PendingThread> open(String mode) async {
    final backend = _HeldPane();
    final owner = ChatController(backend)..start();
    await owner.selectRoom(firstRoom);
    await owner.openThread(firstRoom, r'$root');
    final pane = owner.threadPanel.value!;
    final view = backend.views.single as _HeldPane;
    final fixture = _PendingThread(backend, owner, pane, view, mode);
    addTearDown(() async {
      for (final gate in [
        backend.writeGate,
        view.enqueueGate,
        ...view.closeGates.values,
      ]) {
        if (gate != null && !gate.isCompleted) gate.complete();
      }
      await owner.dispose();
    });
    final target = row('target', r'$target', root: r'$root');
    publish(view, pane, [target]);
    pane.saveDraft(fixture.key, ordinaryDraft);
    if (mode == 'reply') pane.beginReply(fixture.key, target);
    if (mode == 'edit') pane.beginEdit(fixture.key, target);
    pane.saveComposerText(fixture.key, body);
    await owner.flushLocalStateChecked();
    view.enqueueGate = Completer<void>();
    return fixture;
  }

  Future<void> submit() => pane.submitMessage(
    firstRoom.id,
    body,
    draftKey: key,
    threadRootId: r'$root',
  );

  void holdNativeClose() {
    view.closeGates[pane.timelineGeneration] = Completer<void>();
  }

  void expectNativeOwnerRetained() {
    expect(pane.acceptingSends, isFalse);
    expect(view.shutdowns, 0);
  }

  void expectRetired() {
    expect(owner.compositionFor(key), isNull);
    expect(
      owner.composerTextFor(key),
      mode == 'edit' ? ordinaryDraft : isEmpty,
    );
    expect(backend.saved!.compositions[key], isNull);
    expect(backend.saved!.drafts[key], mode == 'edit' ? ordinaryDraft : isNull);
  }
}

void main() {
  for (final mode in ['text', 'reply', 'edit']) {
    test(
      '$mode acknowledgement survives pane close during workspace saving',
      () async {
        final fixture = await _PendingThread.open(mode);
        final sending = fixture.submit();
        fixture.backend.writeGate = Completer<void>();
        fixture.owner.saveDraft(secondRoom.id, 'Unrelated draft');
        final closing = fixture.owner.closeThread();
        await fixture.backend.writeStarted.future;
        fixture.expectNativeOwnerRetained();

        fixture.view.enqueueGate!.complete();
        await Future<void>.delayed(Duration.zero);
        fixture.expectNativeOwnerRetained();
        expect(fixture.owner.compositionFor(fixture.key), isNull);
        expect(
          fixture.owner.composerTextFor(fixture.key),
          mode == 'edit' ? _PendingThread.ordinaryDraft : isEmpty,
        );

        fixture.backend.writeGate!.complete();
        await sending;
        await closing;
        await fixture.owner.flushLocalStateChecked();
        fixture.expectRetired();
      },
    );
  }

  for (final mode in ['reply', 'edit']) {
    test(
      '$mode acknowledgement survives room navigation during native close',
      () async {
        final fixture = await _PendingThread.open(mode);
        final sending = fixture.submit();
        fixture.holdNativeClose();
        await fixture.owner.selectRoom(secondRoom);
        await fixture.view.closeStarted.future;
        fixture.expectNativeOwnerRetained();

        fixture.view.enqueueGate!.complete();
        await sending;
        fixture.expectNativeOwnerRetained();
        fixture.expectRetired();
        expect(fixture.owner.selection.value?.id, secondRoom.id);
      },
    );
  }

  for (final mode in ['text', 'edit']) {
    test(
      '$mode acknowledgement after pane close preserves newer text',
      () async {
        final fixture = await _PendingThread.open(mode);
        final sending = fixture.submit();
        fixture.holdNativeClose();
        unawaited(fixture.owner.closeThread());
        await fixture.view.closeStarted.future;
        fixture.owner.saveComposerText(fixture.key, 'Newer text');
        final intent = fixture.owner.compositionFor(fixture.key)?.intent;

        fixture.view.enqueueGate!.complete();
        await sending;
        fixture.expectNativeOwnerRetained();
        expect(fixture.owner.composerTextFor(fixture.key), 'Newer text');
        expect(fixture.owner.compositionFor(fixture.key)?.intent, same(intent));
        await fixture.owner.flushLocalStateChecked();
        expect(
          mode == 'edit'
              ? fixture.backend.saved!.compositions[fixture.key]!.text
              : fixture.backend.saved!.drafts[fixture.key],
          'Newer text',
        );
      },
    );
  }

  for (final mode in ['reply', 'edit']) {
    test(
      '$mode acknowledgement after pane close preserves newer intent',
      () async {
        final fixture = await _PendingThread.open(mode);
        final sending = fixture.submit();
        fixture.holdNativeClose();
        unawaited(fixture.owner.closeThread());
        await fixture.view.closeStarted.future;
        final next = row('next', r'$next', root: r'$root');
        if (mode == 'edit') {
          fixture.owner.beginEdit(fixture.key, next);
        } else {
          fixture.owner.beginReply(fixture.key, next);
        }
        fixture.owner.saveComposerText(fixture.key, _PendingThread.body);
        final intent = fixture.owner.compositionFor(fixture.key)!.intent;

        fixture.view.enqueueGate!.complete();
        await sending;
        fixture.expectNativeOwnerRetained();
        expect(fixture.owner.compositionFor(fixture.key)!.intent, same(intent));
        expect(fixture.owner.composerTextFor(fixture.key), _PendingThread.body);
        await fixture.owner.flushLocalStateChecked();
        expect(
          fixture.backend.saved!.compositions[fixture.key]!.eventId,
          r'$next',
        );
      },
    );
  }

  for (final mode in ['text', 'reply']) {
    test(
      '$mode acknowledgement respects fast-quit freeze after pane close',
      () async {
        final fixture = await _PendingThread.open(mode);
        final sending = fixture.submit();
        fixture.holdNativeClose();
        unawaited(fixture.owner.closeThread());
        await fixture.view.closeStarted.future;
        await fixture.owner.prepareWorkspaceShutdown(waitForSends: false);
        expect(fixture.view.enqueueGate!.isCompleted, isFalse);
        final snapshot = fixture.owner.workspace.toJson();

        fixture.view.enqueueGate!.complete();
        await sending;
        fixture.expectNativeOwnerRetained();
        expect(fixture.owner.composerTextFor(fixture.key), _PendingThread.body);
        expect(fixture.owner.workspace.toJson(), snapshot);
        expect(fixture.backend.saved!.toJson(), snapshot);
      },
    );

    test(
      '$mode acknowledgement is inert once account disposal starts',
      () async {
        final fixture = await _PendingThread.open(mode);
        final sending = fixture.submit();
        fixture.holdNativeClose();
        final disposing = fixture.owner.dispose();
        await fixture.view.closeStarted.future;
        final snapshot = fixture.owner.workspace.toJson();
        final composition = fixture.owner.compositionFor(fixture.key);

        fixture.view.enqueueGate!.complete();
        await sending;
        fixture.expectNativeOwnerRetained();
        expect(fixture.owner.composerTextFor(fixture.key), _PendingThread.body);
        expect(fixture.owner.compositionFor(fixture.key), same(composition));
        expect(fixture.owner.workspace.toJson(), snapshot);
        fixture.view.closeGates[fixture.pane.timelineGeneration]!.complete();
        await disposing;
        expect(fixture.backend.saved!.toJson(), snapshot);
      },
    );
  }

  test(
    'failed reply after pane close retains its persisted composition',
    () async {
      final fixture = await _PendingThread.open('reply');
      fixture.view.failEnqueue = true;
      final sending = fixture.submit();
      final failure = expectLater(sending, throwsA(isA<ChatFailure>()));
      fixture.holdNativeClose();
      unawaited(fixture.owner.closeThread());
      await fixture.view.closeStarted.future;
      final composition = fixture.owner.compositionFor(fixture.key);

      fixture.view.enqueueGate!.complete();
      await failure;
      fixture.expectNativeOwnerRetained();
      expect(fixture.owner.compositionFor(fixture.key), same(composition));
      expect(fixture.owner.composerTextFor(fixture.key), _PendingThread.body);
      expect(fixture.owner.pendingSubmissions.value, isEmpty);
      expect(fixture.backend.saved!.drafts[fixture.key], _PendingThread.body);
    },
  );
}
