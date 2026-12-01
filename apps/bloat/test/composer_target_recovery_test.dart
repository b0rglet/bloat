import 'dart:async';

import 'package:bloat/features/composer/send_button.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/event_navigation_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'message_identity_test.dart' show ActionPane, publish, row;
import 'polls_test.dart' show pollMessage;
import 'thread_panes_test.dart' show settleController;

class _RecoveryBackend extends ActionPane implements EventNavigationBackend {
  final contexts = <String>[];
  bool failClose = false;
  Completer<void>? closeGate;

  @override
  Future<ChatBackend> createTimelineView() async {
    final view = _RecoveryBackend();
    views.add(view);
    return view;
  }

  @override
  Stream<TimelineBatch> watchEvent(String room, int sub, String event) {
    contexts.add(event);
    return watchTimeline(room, sub);
  }

  @override
  Stream<TimelineBatch> watchThread(
    String room,
    int sub,
    String root, {
    String? eventId,
  }) {
    if (eventId != null) contexts.add(eventId);
    return watchTimeline(room, sub);
  }

  @override
  Future<bool> loadNewer(int subscriptionId) async => true;

  @override
  Future<MessageLocation> resolveMessageLink(String link) async =>
      throw UnimplementedError();

  @override
  Future<void> closeTimeline(int subscriptionId) async {
    await closeGate?.future;
    if (failClose) throw const ChatFailure('Could not close timeline.');
    await super.closeTimeline(subscriptionId);
  }
}

Future<void> _showComposer(WidgetTester tester, ChatController owner) =>
    tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: Column(
            children: [
              const Expanded(child: SizedBox()),
              MessageComposer(
                key: ObjectKey(owner),
                controller: owner,
                room: firstRoom,
                draftKey: owner.timeline.value.draftKey,
                threadRootId: owner.timeline.value.threadRootId,
              ),
            ],
          ),
        ),
      ),
    );

void main() {
  for (final edit in [false, true]) {
    test(
      '${edit ? 'edit' : 'reply'} loses only its handle on context replacement',
      () async {
        final backend = _RecoveryBackend();
        final owner = ChatController(backend)..start();
        addTearDown(owner.dispose);
        await owner.selectRoom(firstRoom);
        final original = row('old:target', r'$target');
        publish(backend, owner, [original]);
        if (edit) {
          owner.beginEdit(firstRoom.id, original);
        } else {
          owner.beginReply(firstRoom.id, original);
        }
        owner.saveComposerText(firstRoom.id, 'Keep this text');
        final intent = owner.compositionFor(firstRoom.id)!.intent;
        final interaction = owner.composerEditRevision;

        await owner.navigateToEvent(firstRoom, r'$other');
        expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
        publish(backend, owner, [row('old:target', r'$other')]);
        expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
        expect(owner.compositionFor(firstRoom.id)!.intent, same(intent));
        expect(owner.composerTextFor(firstRoom.id), 'Keep this text');
        await expectLater(
          owner.submitMessage(firstRoom.id, 'Keep this text'),
          throwsA(isA<ChatFailure>()),
        );
        expect(backend.calls, isEmpty);

        publish(backend, owner, [row('fresh:target', r'$target')], sequence: 1);
        final rebound = owner.compositionFor(firstRoom.id)!;
        expect(rebound.targetLoaded, isTrue);
        expect(rebound.target.id, 'fresh:target');
        expect(rebound.intent, same(intent));
        expect(owner.composerTextFor(firstRoom.id), 'Keep this text');
        expect(owner.composerEditRevision, interaction);
        await owner.submitMessage(firstRoom.id, 'Keep this text');
        expect(backend.calls, [(edit ? 'edit' : 'reply', 'fresh:target')]);
      },
    );

    testWidgets(
      'reopened thread ${edit ? 'edit' : 'reply'} exposes Load original and sends after recovery',
      (tester) async {
        final backend = _RecoveryBackend();
        final main = ChatController(backend)..start();
        addTearDown(() async {
          await tester.pumpWidget(const SizedBox.shrink());
          await settleController(tester, main.dispose());
        });
        await main.selectRoom(firstRoom);
        publish(backend, main, [row('main:root', r'$root')]);
        await main.openThread(firstRoom, r'$root');
        final first = main.threadPanel.value!;
        final target = row('old:target', r'$target', root: r'$root');
        publish(backend.views.single, first, [target]);
        final key = first.timeline.value.draftKey;
        if (edit) {
          first.beginEdit(key, target);
        } else {
          first.beginReply(key, target);
        }
        await _showComposer(tester, first);
        final input = find.byKey(const ValueKey('message-input'));
        final send = find.byKey(const ValueKey('send-message'));
        await tester.enterText(input, 'Unfinished text');
        final intent = first.compositionFor(key)!.intent;
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, main.closeThread());
        expect(main.compositionFor(key)!.targetLoaded, isFalse);
        await main.openThread(firstRoom, r'$root');
        final reopened = main.threadPanel.value!;
        final view = backend.views.last as _RecoveryBackend;
        publish(view, reopened, [
          row('unrelated', r'$unrelated', root: r'$root'),
        ]);
        await _showComposer(tester, reopened);
        await tester.pumpAndSettle();
        expect(find.text('Load original'), findsOneWidget);
        expect(tester.widget<ComposerSendButton>(send).onPressed, isNull);
        expect(
          tester.widget<BloatTextField>(input).controller!.text,
          'Unfinished text',
        );

        await tester.tap(find.text('Load original'));
        await tester.pumpAndSettle();
        expect(view.contexts, [r'$target']);
        publish(view, reopened, [
          row('fresh:target', r'$target', root: r'$root'),
        ]);
        await tester.pumpAndSettle();
        expect(find.text('Load original'), findsNothing);
        expect(reopened.compositionFor(key)!.intent, same(intent));
        expect(
          tester.widget<BloatTextField>(input).controller!.text,
          'Unfinished text',
        );
        expect(tester.widget<ComposerSendButton>(send).onPressed, isNotNull);
        await tester.tap(send);
        await tester.pumpAndSettle();
        expect(view.calls, [(edit ? 'edit' : 'reply', 'fresh:target')]);
        expect(backend.calls, isEmpty);
        expect(main.compositionFor(key), isNull);
      },
    );
  }

  test(
    'a local edit rebinds by transaction and adopts the acknowledged event',
    () async {
      final backend = _RecoveryBackend();
      final owner = ChatController(backend)..start();
      addTearDown(owner.dispose);
      await owner.selectRoom(firstRoom);
      final local = row('local:old', null, transaction: 'transaction');
      publish(backend, owner, [local]);
      owner.beginEdit(firstRoom.id, local);
      owner.saveComposerText(firstRoom.id, 'Local edit');
      final intent = owner.compositionFor(firstRoom.id)!.intent;
      await owner.selectRoom(secondRoom);
      expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
      await owner.selectRoom(firstRoom);
      publish(backend, owner, [
        row('remote:new', r'$sent', transaction: 'transaction'),
      ]);
      expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isTrue);
      expect(owner.compositionFor(firstRoom.id)!.target.eventId, r'$sent');
      expect(owner.compositionFor(firstRoom.id)!.intent, same(intent));
      expect(owner.composerTextFor(firstRoom.id), 'Local edit');
      await owner.submitMessage(firstRoom.id, 'Local edit');
      expect(backend.calls, [('edit', 'remote:new')]);
    },
  );

  test(
    'an opaque ID alone cannot restore a target after owner replacement',
    () async {
      final backend = _RecoveryBackend();
      final owner = ChatController(backend)..start();
      addTearDown(owner.dispose);
      await owner.selectRoom(firstRoom);
      final original = row('opaque', null);
      publish(backend, owner, [original]);
      owner.beginEdit(firstRoom.id, original);
      owner.saveComposerText(firstRoom.id, 'Preserve edit');
      final intent = owner.compositionFor(firstRoom.id)!.intent;
      await owner.navigateToEvent(firstRoom, r'$other');
      publish(backend, owner, [row('opaque', r'$other')]);
      expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
      expect(owner.compositionFor(firstRoom.id)!.intent, same(intent));
      expect(owner.composerTextFor(firstRoom.id), 'Preserve edit');
    },
  );

  test(
    'ordinary publications and projected absence retain a loaded target',
    () async {
      final backend = _RecoveryBackend();
      final owner = ChatController(backend)..start();
      addTearDown(owner.dispose);
      await owner.selectRoom(firstRoom);
      final target = row('loaded', r'$target');
      publish(backend, owner, [target]);
      owner.beginEdit(firstRoom.id, target);
      final composition = owner.compositionFor(firstRoom.id);
      var changes = 0;
      owner.compositions.addListener(() => changes++);
      publish(backend, owner, [row('loaded', r'$target')], sequence: 1);
      publish(backend, owner, [row('other', r'$other')], sequence: 2);
      expect(owner.compositionFor(firstRoom.id), same(composition));
      expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isTrue);
      expect(changes, 0);
    },
  );

  for (final clear in [false, true]) {
    test(
      '${clear ? 'clearing' : 'failed replacement of'} a timeline invalidates its target',
      () async {
        final backend = _RecoveryBackend();
        final owner = ChatController(backend)..start();
        addTearDown(owner.dispose);
        await owner.selectRoom(firstRoom);
        final target = row('old', r'$target');
        publish(backend, owner, [target]);
        owner.beginReply(firstRoom.id, target);
        owner.saveComposerText(firstRoom.id, 'Keep draft');
        final intent = owner.compositionFor(firstRoom.id)!.intent;
        if (clear) {
          await owner.markUnread(firstRoom);
        } else {
          backend.failClose = true;
          await owner.navigateToEvent(firstRoom, r'$other');
          backend.failClose = false;
          expect(owner.timeline.value.error, isNotNull);
        }
        expect(owner.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
        expect(owner.compositionFor(firstRoom.id)!.intent, same(intent));
        expect(owner.composerTextFor(firstRoom.id), 'Keep draft');
      },
    );
  }

  testWidgets(
    'borrowed root recovers through the main owner after replacement',
    (tester) async {
      final backend = _RecoveryBackend();
      final main = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, main.dispose());
      });
      await main.selectRoom(firstRoom);
      publish(backend, main, [row('old:root', r'$root')]);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final side = backend.views.single as _RecoveryBackend;
      publish(side, pane, [row('reply', r'$reply', root: r'$root')]);
      final key = pane.timeline.value.draftKey;
      pane.beginEdit(key, pane.timeline.value.messages.first);
      pane.saveComposerText(key, 'Borrowed root edit');
      final intent = pane.compositionFor(key)!.intent;
      await _showComposer(tester, pane);

      await main.navigateToEvent(firstRoom, r'$other');
      publish(backend, main, [row('other', r'$other')]);
      publish(side, pane, [
        row('reply', r'$reply', root: r'$root'),
      ], sequence: 1);
      await tester.pumpAndSettle();
      expect(pane.compositionFor(key)!.targetLoaded, isFalse);
      expect(
        pane.timeline.value.messages.any((m) => m.eventId == r'$root'),
        isFalse,
      );
      expect(find.text('Load original'), findsOneWidget);
      await tester.tap(find.text('Load original'));
      await tester.pumpAndSettle();
      expect(backend.contexts, [r'$other', r'$root']);
      expect(side.contexts, isEmpty);
      publish(backend, main, [row('fresh:root', r'$root')]);
      await tester.pumpAndSettle();
      expect(find.text('Load original'), findsNothing);
      expect(pane.compositionFor(key)!.target.id, 'fresh:root');
      expect(pane.compositionFor(key)!.intent, same(intent));
      expect(
        pane.backendForMessage(pane.timeline.value.messages.first),
        same(backend),
      );
      expect(pane.composerTextFor(key), 'Borrowed root edit');
      await tester.tap(find.byKey(const ValueKey('send-message')));
      await tester.pumpAndSettle();
      expect(backend.calls, [('edit', 'fresh:root')]);
      expect(side.calls, isEmpty);
    },
  );

  test('a poll borrowed from the room closes inside the open thread', () async {
    final backend = _RecoveryBackend();
    final main = ChatController(backend)..start();
    addTearDown(main.dispose);
    await main.selectRoom(firstRoom);
    final open = pollMessage();
    final root = open.eventId!;
    publish(backend, main, [open]);
    await main.openThread(firstRoom, root);
    final pane = main.threadPanel.value!;
    publish(backend.views.single, pane, [row('reply', r'$reply', root: root)]);
    expect(pane.timeline.value.messages.first.poll?.closed, isFalse);
    publish(backend, main, [pollMessage(closed: true)], sequence: 1);
    expect(pane.timeline.value.messages.first.poll?.closed, isTrue);
    expect(
      pane.backendForMessage(pane.timeline.value.messages.first),
      same(backend),
    );
  });

  test(
    'borrowed root refresh rebinds ID and permission without side publication',
    () async {
      final backend = _RecoveryBackend();
      final main = ChatController(backend)..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      publish(backend, main, [row('old:root', r'$root')]);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      publish(backend.views.single, pane, [
        row('reply', r'$reply', root: r'$root'),
      ]);
      final key = pane.timeline.value.draftKey;
      pane.beginEdit(key, pane.timeline.value.messages.first);
      pane.saveComposerText(key, 'Keep edit');
      final intent = pane.compositionFor(key)!.intent;
      publish(backend, main, [row('fresh:root', r'$root')], sequence: 1);
      expect(pane.compositionFor(key)!.target.id, 'fresh:root');
      expect(pane.timeline.value.messages.first.id, 'fresh:root');
      publish(backend, main, [
        row('fresh:root', r'$root').copyWith(canEdit: false),
      ], sequence: 2);
      expect(pane.compositionFor(key)!.target.canEdit, isFalse);
      expect(pane.timeline.value.messages.first.canEdit, isFalse);
      expect(pane.compositionFor(key)!.intent, same(intent));
      expect(pane.composerTextFor(key), 'Keep edit');
      final unchanged = pane.compositionFor(key);
      publish(backend, main, [row('other', r'$other')], sequence: 3);
      expect(pane.compositionFor(key), same(unchanged));
      expect(pane.timeline.value.messages.first.id, 'fresh:root');
    },
  );

  test(
    'main context replacement preserves a side-owned root and its handle',
    () async {
      final backend = _RecoveryBackend();
      final main = ChatController(backend)..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      publish(backend, main, [row('main:root', r'$root')]);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final side = backend.views.single as _RecoveryBackend;
      publish(side, pane, [row('side:root', r'$root')]);
      final key = pane.timeline.value.draftKey;
      pane.beginEdit(key, pane.timeline.value.messages.first);
      final original = pane.compositionFor(key);
      await main.navigateToEvent(firstRoom, r'$other');
      expect(pane.compositionFor(key), same(original));
      publish(backend, main, [
        row('fresh:main', r'$root', body: 'Root updated'),
      ]);
      expect(pane.compositionFor(key)!.targetLoaded, isTrue);
      expect(pane.compositionFor(key)!.target.id, 'side:root');
      expect(pane.compositionFor(key)!.target.body, 'Root updated');
      expect(pane.composerTextFor(key), 'Original');
      await pane.submitMessage(firstRoom.id, 'Original', draftKey: key);
      expect(side.calls, [('edit', 'side:root')]);
      expect(backend.calls, isEmpty);
    },
  );

  for (final failure in [false, true]) {
    test(
      'parent updates cannot rebind a side context before its first batch (close failure: $failure)',
      () async {
        final backend = _RecoveryBackend();
        final main = ChatController(backend)..start();
        addTearDown(main.dispose);
        await main.selectRoom(firstRoom);
        publish(backend, main, [row('main:root', r'$root')]);
        await main.openThread(firstRoom, r'$root');
        final pane = main.threadPanel.value!;
        final side = backend.views.single as _RecoveryBackend;
        publish(side, pane, [row('reply', r'$reply', root: r'$root')]);
        final key = pane.timeline.value.draftKey;
        pane.beginReply(key, pane.timeline.value.messages.first);
        pane.saveComposerText(key, 'Wait for side owner');
        side.failClose = failure;
        final closing = side.closeGate = Completer<void>();
        final opening = pane.openThread(
          firstRoom,
          r'$root',
          eventId: r'$other',
        );
        try {
          publish(backend, main, [row('main:root', r'$root')], sequence: 1);
          expect(pane.timeline.value.loading, isTrue);
          expect(pane.compositionFor(key)!.targetLoaded, isFalse);
          expect(pane.timeline.value.messages, isEmpty);
        } finally {
          closing.complete();
          side.closeGate = null;
        }
        await opening;
        side.failClose = false;
        publish(backend, main, [row('main:root', r'$root')], sequence: 2);
        expect(pane.compositionFor(key)!.targetLoaded, isFalse);
        expect(pane.timeline.value.messages, isEmpty);
        expect(pane.composerTextFor(key), 'Wait for side owner');
        if (!failure) {
          publish(side, pane, [row('other', r'$other', root: r'$root')]);
          expect(pane.compositionFor(key)!.targetLoaded, isTrue);
        }
      },
    );
  }

  test(
    'restored borrowed root keeps the latest 499 replies and thread routing',
    () async {
      final backend = _RecoveryBackend();
      final main = ChatController(backend)..start();
      addTearDown(main.dispose);
      await main.selectRoom(firstRoom);
      publish(backend, main, [row('old:root', r'$root')]);
      await main.openThread(firstRoom, r'$root');
      final pane = main.threadPanel.value!;
      final side = backend.views.single as _RecoveryBackend;
      final replies = List.generate(
        500,
        (i) => row('reply$i', '\$reply$i', root: r'$root'),
      );
      publish(side, pane, replies);
      final key = pane.timeline.value.draftKey;
      pane.beginReply(key, pane.timeline.value.messages.first);
      pane.saveComposerText(key, 'Root reply');
      await main.navigateToEvent(firstRoom, r'$other');
      publish(side, pane, replies, sequence: 1);
      publish(backend, main, [row('fresh:root', r'$root')]);
      expect(pane.timeline.value.messages.length, 500);
      expect(pane.timeline.value.messages.first.id, 'fresh:root');
      expect(pane.timeline.value.messages.last.id, 'reply499');
      expect(pane.timeline.value.messages[1].id, 'reply1');
      expect(pane.compositionFor(key)!.targetLoaded, isTrue);
      await pane.submitMessage(
        firstRoom.id,
        'Root reply',
        draftKey: key,
        threadRootId: r'$root',
      );
      expect(side.calls, [('reply', r'$root')]);
      expect(backend.calls, isEmpty);
    },
  );
}
