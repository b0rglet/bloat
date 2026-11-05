import 'dart:convert';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/composition_draft.dart';
import 'package:bloat/core/message_actions_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/persistence_bounds.dart';
import 'package:bloat/core/read_state.dart';
import 'package:bloat/core/scroll_anchor.dart';
import 'package:bloat/core/thread_backend.dart';
import 'package:bloat/core/workspace.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show firstRoom, secondRoom;
import 'message_actions_controller_test.dart' show ActionBackend;
import 'timeline_position_test.dart' show HistoryBackend, TimelineHarness;

class _PersistenceBackend extends ActionBackend implements WorkspaceBackend {
  @override
  WorkspaceSnapshot get initialWorkspace => const WorkspaceSnapshot();
  WorkspaceSnapshot? saved;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) async {
    // Apply the same reader gate that previously rejected the entire save.
    saved = WorkspaceSnapshot.fromJson(value.toJson());
  }
}

class _RestoredPersistenceBackend extends _PersistenceBackend {
  _RestoredPersistenceBackend(this.initialWorkspace);
  @override
  final WorkspaceSnapshot initialWorkspace;
}

class _PreferencePersistenceBackend extends _PersistenceBackend {
  _PreferencePersistenceBackend(
    this.rooms, {
    this.initialWorkspace = const WorkspaceSnapshot(),
  });
  final List<ChatRoom> rooms;
  @override
  final WorkspaceSnapshot initialWorkspace;
  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(rooms: rooms, status: ConnectionStatus.online),
  );
}

ChatMessage target({
  String id = 'row',
  String? event = r'$event',
  String? transaction,
  String sender = '@peer:test',
}) => ChatMessage(
  id: id,
  eventId: event,
  transactionId: transaction,
  senderId: sender,
  senderName: 'Peer',
  body: 'Original body',
  timestamp: DateTime(2026),
  isOwn: true,
  canEdit: true,
  canReply: true,
);

void main() {
  test(
    'oversized direct anchors cannot block an unrelated draft flush',
    () async {
      final backend = _PersistenceBackend();
      final controller = ChatController(backend);
      addTearDown(controller.dispose);
      const valid = ScrollAnchor(
        messageId: 'row',
        eventId: r'$event',
        top: 2,
        pixels: 300,
      );
      controller.saveScrollAnchor(firstRoom.id, valid);
      controller.saveScrollAnchor(
        firstRoom.id,
        ScrollAnchor(
          messageId: 'row',
          eventId: '\$${'x' * 512}',
          top: 2,
          pixels: 300,
        ),
      );
      expect(controller.workspace.scrollAnchors, isEmpty);
      expect(
        controller.saveDraft(secondRoom.id, 'Unrelated text remains saved'),
        isTrue,
      );
      await controller.flushLocalState();
      expect(controller.workspaceWarning.value, isNull);
      expect(
        backend.saved!.drafts[secondRoom.id],
        'Unrelated text remains saved',
      );
    },
  );

  test('composition ingress rejects each oversized identity before replacing existing work', () async {
    final backend = _PersistenceBackend();
    final controller = ChatController(backend);
    addTearDown(controller.dispose);
    controller.beginReply(firstRoom.id, target());
    controller.saveDraft(secondRoom.id, 'Other room draft');
    for (final invalid in [
      target(id: 'x' * 4097),
      target(event: '💬' * 1025), // 2,050 code units but 4,100 UTF-8 bytes.
      target(transaction: 'é' * 2049),
      target(sender: '€' * 1366),
    ]) {
      for (final begin in [controller.beginReply, controller.beginEdit]) {
        expect(
          () => begin(firstRoom.id, invalid),
          throwsA(
            isA<ChatFailure>().having(
              (error) => error.message,
              'meaningful rejection',
              contains('unsupported identifier'),
            ),
          ),
        );
        expect(controller.compositionFor(firstRoom.id)!.target.id, 'row');
      }
    }
    await controller.flushLocalState();
    expect(controller.workspaceWarning.value, isNull);
    expect(backend.saved!.drafts[secondRoom.id], 'Other room draft');
    expect(backend.saved!.compositions[firstRoom.id]!.targetId, 'row');
  });

  test('a refreshed oversized target preserves edit text and disables stale send permission', () async {
    final backend = _PersistenceBackend();
    final controller = ChatController(backend)..start();
    addTearDown(controller.dispose);
    await controller.selectRoom(firstRoom);
    controller.beginEdit(firstRoom.id, target());
    controller.saveComposerText(firstRoom.id, 'Keep this unfinished edit');
    backend.timelines[controller.timelineGeneration]!.add(
      TimelineBatch(
        subscriptionId: controller.timelineGeneration,
        sequence: 0,
        messages: [target(id: 'x' * 4097)],
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(controller.compositionFor(firstRoom.id)!.target.id, 'row');
    expect(controller.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
    expect(
      controller.composerTextFor(firstRoom.id),
      'Keep this unfinished edit',
    );
    await expectLater(
      controller.submitMessage(firstRoom.id, 'Keep this unfinished edit'),
      throwsA(isA<ChatFailure>()),
    );
    expect(backend.calls, isEmpty);
    controller.saveDraft(secondRoom.id, 'An unrelated draft still saves');
    await controller.flushLocalState();
    expect(controller.workspaceWarning.value, isNull);
    expect(
      backend.saved!.drafts[secondRoom.id],
      'An unrelated draft still saves',
    );
    expect(
      backend.saved!.compositions[firstRoom.id]!.text,
      'Keep this unfinished edit',
    );
  });

  test('a valid refreshed preview cannot exhaust aggregate composition storage or block another draft', () async {
    final backend = _PersistenceBackend();
    final controller = ChatController(backend)..start();
    addTearDown(controller.dispose);
    await controller.selectRoom(firstRoom);
    for (var index = 0; index < 31; index++) {
      final key = '!other$index:test';
      controller.beginEdit(key, target());
      expect(controller.saveComposerText(key, 'x' * maxDraftBytes), isTrue);
    }
    controller.beginEdit(firstRoom.id, target());
    int compositionBytes() => utf8
        .encode(jsonEncode(controller.workspace.toJson()['compositions']))
        .length;
    final remaining = maxCompositionStorageBytes - compositionBytes() - 64;
    expect(remaining, inInclusiveRange(1, maxDraftBytes));
    final edit = 'x' * remaining;
    expect(controller.saveComposerText(firstRoom.id, edit), isTrue);
    expect(compositionBytes(), lessThanOrEqualTo(maxCompositionStorageBytes));
    await controller.flushLocalStateChecked();

    final expanded = ChatMessage(
      id: 'row',
      eventId: r'$event',
      senderId: '@peer:test',
      senderName: '😀' * 128,
      body: '😀' * 512,
      timestamp: DateTime(2026),
      isOwn: true,
      canEdit: true,
      canReply: true,
    );
    expect(CompositionDraft.acceptsTarget(expanded), isTrue);
    void update(int sequence) =>
        backend.timelines[controller.timelineGeneration]!.add(
          TimelineBatch(
            subscriptionId: controller.timelineGeneration,
            sequence: sequence,
            messages: [expanded],
          ),
        );
    update(0);
    await Future<void>.delayed(Duration.zero);
    expect(controller.compositionFor(firstRoom.id)!.targetLoaded, isFalse);
    expect(
      controller.compositionFor(firstRoom.id)!.target.body,
      'Original body',
    );
    expect(controller.composerTextFor(firstRoom.id), edit);
    await expectLater(
      controller.submitMessage(firstRoom.id, edit),
      throwsA(isA<ChatFailure>()),
    );
    expect(backend.calls, isEmpty);
    expect(
      controller.saveDraft(secondRoom.id, 'Unrelated draft survives refresh'),
      isTrue,
    );
    await controller.flushLocalStateChecked();
    expect(controller.workspaceWarning.value, isNull);
    expect(
      backend.saved!.drafts[secondRoom.id],
      'Unrelated draft survives refresh',
    );
    expect(backend.saved!.compositions[firstRoom.id]!.text, edit);
    expect(backend.saved!.compositions[firstRoom.id]!.preview, 'Original body');

    controller.cancelComposition('!other0:test');
    update(1);
    await Future<void>.delayed(Duration.zero);
    expect(controller.compositionFor(firstRoom.id)!.targetLoaded, isTrue);
    expect(controller.compositionFor(firstRoom.id)!.target.body, expanded.body);
    expect(controller.composerTextFor(firstRoom.id), edit);
    expect(
      controller.saveDraft(
        secondRoom.id,
        'Refresh recovers when space is available',
      ),
      isTrue,
    );
    await controller.flushLocalStateChecked();
    expect(compositionBytes(), lessThanOrEqualTo(maxCompositionStorageBytes));
    expect(controller.workspaceWarning.value, isNull);
  });

  test('legacy context and room keys keep their reader boundaries while draft keys retain their limit', () async {
    final root = '\$${'💬' * 1023}abc';
    final key = conversationKey('!room:test', root);
    final room = '!${'💬' * 1024}';
    expect(utf8.encode(root), hasLength(4096));
    expect(utf8.encode(key), hasLength(4120));
    expect(utf8.encode(room), hasLength(4097));
    final legacy = WorkspaceSnapshot.fromJson(
      WorkspaceSnapshot(
        readProgress: {
          room: const RoomReadProgress(
            seen: r'$read',
            viewed: [r'$read'],
            pending: true,
          ),
        },
      ).toJson(),
    );
    expect(
      WorkspaceSnapshot.fromJson(
        WorkspaceSnapshot(
          compositions: {
            key: CompositionDraft.capture(
              MessageComposition(CompositionKind.edit, target()),
              'Existing edit',
            ),
          },
        ).toJson(),
      ).compositions[key]!.text,
      'Existing edit',
    );
    final backend = _RestoredPersistenceBackend(legacy);
    final controller = ChatController(backend);
    addTearDown(controller.dispose);
    expect(controller.reads.forRoom(room)!.pending, isTrue);
    expect(controller.reads.forRoom(room)!.seen, r'$read');
    controller.beginEdit(key, target());
    expect(
      controller.saveComposerText(key, 'Thread edit is still supported'),
      isTrue,
    );
    const anchor = ScrollAnchor(
      messageId: 'row',
      eventId: r'$event',
      top: 0,
      pixels: 1,
    );
    controller.saveScrollAnchor(key, anchor);
    expect(
      controller.saveDraft(
        key,
        'A separate draft still obeys its old key limit',
      ),
      isFalse,
    );
    expect(
      controller.saveDraft(
        secondRoom.id,
        'Unrelated draft keeps legacy metadata',
      ),
      isTrue,
    );
    await controller.flushLocalStateChecked();
    final saved = backend.saved!;
    expect(saved.compositions[key]!.text, 'Thread edit is still supported');
    expect(saved.scrollAnchors[key], anchor);
    expect(saved.readProgress[room]!.pending, isTrue);
    expect(saved.readProgress[room]!.viewed, [r'$read']);
    expect(
      saved.drafts[secondRoom.id],
      'Unrelated draft keeps legacy metadata',
    );
    expect(controller.workspaceWarning.value, isNull);
    final restored = ChatController(_RestoredPersistenceBackend(saved));
    addTearDown(restored.dispose);
    expect(restored.composerTextFor(key), 'Thread edit is still supported');
    expect(restored.compositionFor(key)!.targetLoaded, isFalse);
    expect(restored.reads.forRoom(room)!.pending, isTrue);
  });

  for (final isSpace in [false, true]) {
    test(
      'oversized selected ${isSpace ? 'space' : 'room'} preference cannot poison draft, layout or anchor publications',
      () async {
        final large = ChatRoom(
          id: '!${'\u0001' * (3 * 1024 * 1024)}',
          name: 'Owned oversized identity fixture',
          isSpace: isSpace,
          spaceChildren: isSpace ? [firstRoom.id] : const [],
        );
        final backend = _PreferencePersistenceBackend(
          [
            firstRoom,
            secondRoom,
            large,
            const ChatRoom(id: '!pending:test', name: 'Pending read'),
          ],
          initialWorkspace: const WorkspaceSnapshot(
            readProgress: {
              '!pending:test': RoomReadProgress(seen: r'$seen', pending: true),
            },
          ),
        );
        final controller = ChatController(backend)..start();
        addTearDown(controller.dispose);
        await controller.selectRoom(firstRoom);
        controller.beginEdit(firstRoom.id, target());
        expect(
          controller.saveComposerText(firstRoom.id, 'Preserved edit text'),
          isTrue,
        );
        if (isSpace) {
          controller.selectSpace(large.id);
          expect(controller.selectedSpace.value, large.id);
        } else {
          await controller.selectRoom(large);
          expect(controller.selection.value?.id, large.id);
        }
        expect(
          controller.workspace.selectedRoomId,
          isSpace ? firstRoom.id : null,
        );
        expect(controller.workspace.selectedSpaceId, isNull);
        WorkspaceSnapshot.fromJson(controller.workspace.toJson());
        controller.saveLayout(usernameWidth: 180, sidebarWidth: 300);
        WorkspaceSnapshot.fromJson(controller.workspace.toJson());
        const anchor = ScrollAnchor(
          messageId: 'row',
          eventId: r'$event',
          top: 2,
          pixels: 300,
        );
        controller.saveScrollAnchor(secondRoom.id, anchor);
        WorkspaceSnapshot.fromJson(controller.workspace.toJson());
        expect(
          controller.saveDraft(
            secondRoom.id,
            'Unrelated draft beside omitted preference',
          ),
          isTrue,
        );
        await controller.flushLocalStateChecked();
        expect(controller.workspaceWarning.value, isNull);
        expect(
          backend.saved!.drafts[secondRoom.id],
          'Unrelated draft beside omitted preference',
        );
        expect(
          backend.saved!.compositions[firstRoom.id]!.text,
          'Preserved edit text',
        );
        expect(backend.saved!.readProgress['!pending:test']!.pending, isTrue);
        expect(backend.saved!.scrollAnchors[secondRoom.id], anchor);
        expect(backend.saved!.usernameWidth, 180);
        expect(backend.saved!.sidebarWidth, 300);
        if (isSpace) {
          expect(controller.selectedSpace.value, large.id);
        } else {
          expect(controller.selection.value?.id, large.id);
        }
      },
    );
  }

  test('whole-workspace preference admission preserves a legacy-valid large room while declining only a new overflowing space', () async {
    final room = ChatRoom(
      id: '!${'\u0001' * (2 * 1024 * 1024)}',
      name: 'Large room',
    );
    final space = ChatRoom(
      id: '!${'\u0002' * (2 * 1024 * 1024)}',
      name: 'Large space',
      isSpace: true,
      spaceChildren: [room.id],
    );
    final backend = _PreferencePersistenceBackend([room, space, secondRoom]);
    final controller = ChatController(backend)..start();
    addTearDown(controller.dispose);
    await controller.selectRoom(room);
    expect(controller.workspace.selectedRoomId, room.id);
    await controller.flushLocalStateChecked();
    expect(backend.saved!.selectedRoomId, room.id);
    controller.selectSpace(space.id);
    expect(controller.selectedSpace.value, space.id);
    expect(controller.selection.value?.id, room.id);
    expect(controller.workspace.selectedRoomId, room.id);
    expect(controller.workspace.selectedSpaceId, isNull);
    controller.saveLayout(usernameWidth: 180);
    controller.saveScrollAnchor(
      secondRoom.id,
      const ScrollAnchor(messageId: 'row', top: 0, pixels: 1),
    );
    expect(
      controller.saveDraft(
        secondRoom.id,
        'Keep the existing valid preference and this draft',
      ),
      isTrue,
    );
    await controller.flushLocalStateChecked();
    expect(backend.saved!.selectedRoomId, room.id);
    expect(backend.saved!.selectedSpaceId, isNull);
    expect(
      backend.saved!.drafts[secondRoom.id],
      'Keep the existing valid preference and this draft',
    );
    expect(controller.workspaceWarning.value, isNull);
  });

  test(
    'identity readers and admission use exact string and UTF-8 boundaries',
    () {
      final event = '\$${'x' * 511}';
      final anchor = ScrollAnchor(
        messageId: '😀' * 256,
        eventId: event,
        top: -4,
        pixels: 900,
      );
      expect(anchor.isPersistable, isTrue);
      expect(ScrollAnchor.fromJson(anchor.toJson()), anchor);
      expect(
        ScrollAnchor(
          messageId: '${anchor.messageId}x',
          top: 0,
          pixels: 1,
        ).isPersistable,
        isFalse,
      );
      final composition = MessageComposition(
        CompositionKind.reply,
        target(event: '💬' * 1024),
      );
      final captured = CompositionDraft.capture(composition, '');
      expect(utf8.encode(captured.eventId!).length, 4096);
      expect(
        CompositionDraft.fromJson(captured.toJson()).eventId,
        composition.target.eventId,
      );
      expect(compositionIdentityBounds.accepts('💬' * 1025), isFalse);
      expect(compositionIdentityBounds.accepts('x' * 4097), isFalse);
      expect(utf8.encode('💬' * 1025).length, greaterThan(4096));
      expect(('💬' * 1025).length, lessThan(4096));
      // Thread receipts retain their existing code-unit schema; composition
      // identities independently retain the stricter existing UTF-8 limit.
      final threadEvent = '😀' * 2048;
      expect(threadEvent.length, 4096);
      expect(
        ThreadReadPosition.fromJson([firstRoom.id, r'$root', threadEvent])
            .eventId,
        threadEvent,
      );
      expect(
        () => ThreadReadPosition.fromJson([
          firstRoom.id,
          r'$root',
          '${threadEvent}x',
        ]),
        throwsFormatException,
      );
    },
  );

  test(
    'direct room and thread read admission omit unsupported identities',
    () async {
      final backend = _PersistenceBackend();
      final controller = ChatController(backend);
      addTearDown(controller.dispose);
      controller.recordThreadRead(firstRoom.id, r'$root', r'$event');
      final previous = controller.threadReads.value;
      final giant = 'x' * 4097;
      for (final ids in [
        [giant, r'$root', r'$event'],
        [firstRoom.id, giant, r'$event'],
        [firstRoom.id, r'$root', giant],
      ]) {
        controller.recordThreadRead(ids[0], ids[1], ids[2]);
        expect(controller.threadReads.value, same(previous));
      }
      expect(controller.readWarning.value, contains('unsupported identifier'));
      final event = '\$${'x' * 512}';
      controller.reads.roomUpdate(firstRoom);
      controller.reads.timelineUpdate(
        TimelineState(
          room: firstRoom,
          messages: [target(event: event)],
        ),
      );
      expect(
        controller.reads.recordVisible(
          firstRoom.id,
          MessageVisibility(event, 0, 1, 1),
        ),
        isFalse,
      );
      controller.reads.recordThreadViewed(firstRoom.id, target(event: event));
      expect(controller.reads.forRoom(firstRoom.id)!.viewed, isEmpty);
      expect(
        controller.reads.capacityWarning,
        contains('unsupported identifiers'),
      );
      controller.saveDraft(
        secondRoom.id,
        'Still saves beside rejected receipts',
      );
      await controller.flushLocalState();
      expect(controller.workspaceWarning.value, isNull);
      expect(
        backend.saved!.drafts[secondRoom.id],
        'Still saves beside rejected receipts',
      );
      expect(backend.saved!.threadReads.values.single.eventId, r'$event');
    },
  );

  test(
    'anchor and thread-read byte budgets hold before unrelated draft saves',
    () async {
      final backend = _PersistenceBackend();
      final controller = ChatController(backend);
      addTearDown(controller.dispose);
      for (var i = 0; i < 40; i++) {
        controller.saveScrollAnchor(
          '$i${'é' * 2000}',
          const ScrollAnchor(
            messageId: 'row',
            eventId: r'$event',
            top: 2,
            pixels: 300,
          ),
        );
      }
      expect(controller.workspace.scrollAnchors.length, lessThan(40));
      expect(
        scrollAnchorBytes(controller.workspace.scrollAnchors),
        lessThanOrEqualTo(maxScrollAnchorBytes),
      );
      for (var i = 0; i < 8; i++) {
        controller.recordThreadRead(
          '$i${'\u0001' * 4000}',
          '\u0002' * 4000,
          '\u0003' * 4000,
        );
      }
      expect(controller.threadReads.value.length, lessThan(8));
      expect(
        threadReadBytes(controller.threadReads.value),
        lessThanOrEqualTo(maxThreadReadBytes),
      );
      controller.saveDraft(
        secondRoom.id,
        'Budget admission preserved this draft',
      );
      await controller.flushLocalState();
      expect(controller.workspaceWarning.value, isNull);
      expect(
        backend.saved!.drafts[secondRoom.id],
        'Budget admission preserved this draft',
      );
      expect(
        backend.saved!.threadReads.keys.every(
          (key) =>
              key ==
              conversationKey(
                backend.saved!.threadReads[key]!.roomId,
                backend.saved!.threadReads[key]!.rootEventId,
              ),
        ),
        isTrue,
      );
    },
  );

  for (final allInvalid in [false, true]) {
    testWidgets(
      'actual scrolling ${allInvalid ? 'omits all-invalid anchors' : 'uses a persistable visible neighbour'}',
      (tester) async {
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final backend = HistoryBackend();
        final messages = backend.history[firstRoom.id]!;
        for (var i = 0; i < messages.length; i++) {
          if (!allInvalid && i.isOdd) continue;
          final message = messages[i];
          messages[i] = ChatMessage(
            id: '${'x' * 513}-$i',
            eventId: '${'\$' * 513}-$i',
            senderId: message.senderId,
            senderName: message.senderName,
            body: message.body,
            timestamp: message.timestamp,
          );
        }
        final harness = TimelineHarness(tester, backend);
        try {
          await harness.open();
          harness.scroll.jumpTo(350);
          await tester.pumpAndSettle();
          final anchor =
              harness.controller.workspace.scrollAnchors[firstRoom.id];
          if (allInvalid) {
            expect(anchor, isNull);
          } else {
            expect(anchor, isNotNull);
            expect(anchor!.isPersistable, isTrue);
            expect(
              messages.any(
                (message) =>
                    message.id == anchor.messageId &&
                    message.eventId == anchor.eventId,
              ),
              isTrue,
            );
          }
          expect(harness.scroll.pixels, closeTo(350, 1));
          harness.controller.saveDraft(
            secondRoom.id,
            'Saved after actual scrolling',
          );
          await tester.runAsync(harness.controller.flushLocalState);
          expect(
            WorkspaceSnapshot.fromJson(backend.saved!.toJson())
                .drafts[secondRoom.id],
            'Saved after actual scrolling',
          );
        } finally {
          await harness.close();
          await tester.pump(const Duration(milliseconds: 300));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  }
}
