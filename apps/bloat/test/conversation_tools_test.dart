import 'dart:async';

import 'package:bloat/app/glass_widgets.dart';
import 'package:bloat/app/native_widgets.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/conversation_tools_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/preview_backend.dart';
import 'package:bloat/core/room_directory_backend.dart';
import 'package:bloat/core/room_management_backend.dart';
import 'package:bloat/core/time_command.dart';
import 'package:bloat/core/typing_activity.dart';
import 'package:bloat/features/account/notification_rules.dart';
import 'package:bloat/features/composer/message_composer.dart';
import 'package:bloat/features/rooms/conversation_tools_dialog.dart';
import 'package:bloat/features/rooms/room_dialogs.dart';
import 'package:bloat/features/rooms/room_directory_dialog.dart';
import 'package:bloat/features/rooms/room_sidebar.dart';
import 'package:bloat/features/timeline/conversation_view.dart';
import 'package:bloat/features/timeline/timeline_layout.dart';
import 'package:bloat/features/timeline/message_text.dart';
import 'package:bloat/features/timeline/message_actions.dart';
import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart';
import 'support/generic_platform.dart';
import 'thread_panes_test.dart' show settleController;

class _BlockedUpload extends PreviewBackend implements RoomSendRecoveryBackend {
  final updates = StreamController<RoomListUpdate>.broadcast(sync: true);
  final actions = <String>[];
  final recoveryActions = <SendRecoveryAction>[];
  int sequence = 0;
  bool blocked = true;
  final later = <WaitingSend>[
    for (final value in ['first', 'duplicate', 'last'])
      (
        transactionId: value,
        kind: 'message',
        createdAtMs: 1700000000010,
        preview: 'queued $value',
      ),
  ];
  bool readError = false;
  String get token => later.map((entry) => entry.transactionId).join('/');
  PendingChange failure({bool review = false, int offset = 0}) => PendingChange(
    transactionId: 'upload',
    kind: 'attachment',
    failed: true,
    canRetry: true,
    createdAtMs: 1700000000000,
    reason: 'The server rejected the upload as too large (HTTP 413).',
    reviewToken: review ? token : null,
    waitingOffset: offset,
    waitingCount: later.length,
    waiting: review ? later.skip(offset).take(50).toList() : const [],
  );
  void publish({
    ConnectionStatus status = ConnectionStatus.online,
    bool retrying = false,
  }) {
    updates.add(
      RoomListUpdate(
        sequence: ++sequence,
        rooms: const [firstRoom, secondRoom],
        status: status,
        sendIssues: {
          if (blocked)
            firstRoom.id: failure()
          else if (retrying)
            firstRoom.id: const PendingChange(
              transactionId: 'later',
              kind: 'message',
              failed: false,
              canRetry: false,
            ),
        },
      ),
    );
  }

  @override
  Stream<RoomListUpdate> watchRooms() => updates.stream;
  @override
  Future<PendingChange?> failedRoomSend(String roomId, {int offset = 0}) async {
    if (readError) throw const ChatFailure('Queue read failed');
    return blocked && roomId == firstRoom.id
        ? failure(review: true, offset: offset < later.length ? offset : 0)
        : null;
  }

  @override
  Future<bool> recoverRoomSend(
    String roomId,
    String transactionId,
    SendRecoveryAction action,
    String reviewToken,
  ) async {
    recoveryActions.add(action);
    if (!blocked || roomId != firstRoom.id || reviewToken != token) {
      return false;
    }
    if (action == SendRecoveryAction.cancelWaiting) {
      if (!later.any((entry) => entry.transactionId == transactionId)) {
        return false;
      }
    } else if (transactionId != 'upload') {
      return false;
    }
    if (action == SendRecoveryAction.retry) {
      await retryMessage(roomId, transactionId);
    } else {
      await cancelMessage(roomId, transactionId);
    }
    return true;
  }

  @override
  Future<void> retryMessage(String roomId, String transactionId) async {
    actions.add('retry $transactionId');
    blocked = false;
    publish();
  }

  @override
  Future<void> cancelMessage(String roomId, String transactionId) async {
    actions.add('cancel $transactionId');
    if (transactionId == 'upload') blocked = false;
    later.removeWhere((item) => item.transactionId == transactionId);
    publish();
  }

  @override
  Future<void> shutdown() async {
    await updates.close();
    await super.shutdown();
  }
}

class _RecoveryBackend extends PreviewBackend
    implements RoomSendRecoveryBackend {
  final actions = <(String, String, String)>[];
  final reads = <String>[];
  final failures = [
    const PendingChange(
      transactionId: 'failed-edit',
      reviewToken: 'review-failed-edit',
      kind: 'edit',
      failed: true,
      canRetry: true,
    ),
    const PendingChange(
      transactionId: 'failed-removal',
      reviewToken: 'review-failed-removal',
      kind: 'removal',
      failed: true,
      canRetry: false,
    ),
  ];
  @override
  Future<PendingChange?> failedRoomSend(String roomId, {int offset = 0}) async {
    reads.add(roomId);
    return failures.firstOrNull;
  }

  @override
  Future<bool> recoverRoomSend(
    String roomId,
    String transactionId,
    SendRecoveryAction action,
    String reviewToken,
  ) async {
    final entry = failures.first;
    expect(reviewToken, entry.reviewToken);
    expect(transactionId, entry.transactionId);
    expect(
      action,
      entry.canRetry ? SendRecoveryAction.retry : SendRecoveryAction.discard,
    );
    if (action == SendRecoveryAction.retry) {
      await retryMessage(roomId, transactionId);
    } else {
      await cancelMessage(roomId, transactionId);
    }
    return true;
  }

  @override
  Future<void> retryMessage(String roomId, String transactionId) async {
    actions.add(('retry', roomId, transactionId));
    failures.removeAt(0);
  }

  @override
  Future<void> cancelMessage(String roomId, String transactionId) async {
    actions.add(('cancel', roomId, transactionId));
    failures.removeAt(0);
  }
}

class _Backend extends ControlledBackend
    implements ConversationToolsBackend, RoomDirectoryBackend {
  final calls = <(String, String, String)>[];
  final typing = <(String, bool)>[];
  final incoming = StreamController<List<String>>.broadcast();
  final keywords = <String>[];
  bool delayKeywordSync = false;
  bool failDefaults = false;
  final defaults = [true, false, true, false];
  final pins = [r'$earlier'];
  final pendingPreviews = <String, Completer<String?>>{};
  bool delayUnpinSync = false;
  bool allowPin = true;
  bool manageChildren = false;
  String joinRule = 'invite';
  final policyWrites = <(String, String, String)>[];
  @override
  Future<void> setSpaceChild(String room, String child, bool add) async {
    calls.add((room, child, add ? 'add' : 'remove'));
  }

  final creations = <(String, bool, bool, bool, String)>[];
  @override
  Future<RoomChange> createConversation(
    String name,
    String topic, {
    required bool public,
    required bool space,
    required bool encrypted,
    required String alias,
  }) async {
    creations.add((name, public, space, encrypted, alias));
    return RoomChange(
      revision: 1,
      room: ChatRoom(
        id: '!new:test',
        name: name,
        isSpace: space,
        encrypted: encrypted && !space,
      ),
    );
  }

  Completer<void>? typingGate, topicGate, forwardGate;
  @override
  Future<void> setRoomTopic(String room, String topic) async {
    calls.add(('topic', room, topic));
    await topicGate?.future;
  }

  @override
  Future<void> sendText(String room, String body) async =>
      calls.add(('send', room, body));
  @override
  Future<void> forwardMessage(
    String room,
    String row,
    String destination,
  ) async {
    calls.add((room, row, destination));
    await forwardGate?.future;
  }

  @override
  Future<WebPreview> urlPreview(String url) async {
    calls.add(('preview', url, ''));
    return (title: 'Release notes', description: 'Changes in this version');
  }

  @override
  Future<void> typingNotice(String room, bool value) async {
    typing.add((room, value));
    if (value) await typingGate?.future;
  }

  @override
  Stream<List<String>> watchTyping(String room) => incoming.stream;

  @override
  Future<List<bool>> notificationDefaults() async {
    if (failDefaults) throw const ChatFailure('Room defaults unavailable.');
    return [...defaults];
  }

  @override
  Future<void> setNotificationDefault(
    bool encrypted,
    bool direct,
    bool all,
  ) async => defaults[(encrypted ? 2 : 0) + (direct ? 1 : 0)] = all;
  @override
  Future<List<String>> notificationKeywords() async =>
      delayKeywordSync ? [] : [...keywords];
  @override
  Future<void> changeNotificationKeyword(String key, bool add) async {
    if (add) {
      keywords.add(key);
    } else {
      keywords.remove(key);
    }
  }

  @override
  Future<bool> canPinMessages(String room) async => allowPin;
  @override
  Future<List<String>> pinnedMessages(String room) async => [...pins];
  @override
  Future<String?> messagePreview(String room, String event) async {
    final pending = pendingPreviews[event];
    return pending == null ? 'Alex · Earlier decision' : await pending.future;
  }

  @override
  Future<ConversationPolicy> roomPolicy(String room) async =>
      ConversationPolicy(
        join: joinRule,
        history: 'shared',
        editJoin: true,
        editHistory: true,
        editLevels: true,
        notifyRoom: true,
        manageChildren: manageChildren,
        pin: true,
        levels: {RoomPermission.invite: 0},
      );
  @override
  Future<void> changeRoomPolicy(
    String room,
    String field,
    String expected,
    String value,
  ) async {
    policyWrites.add((field, expected, value));
  }

  @override
  Future<void> setMessagePin(String room, String event, bool pin) async {
    if (pin) {
      pins.add(event);
    } else if (!delayUnpinSync) {
      pins.remove(event);
    }
  }

  @override
  Future<RoomDirectory> roomDirectory(
    String roomId, {
    String query = '',
  }) async => RoomDirectory(
    name: 'Room',
    topic: '',
    encrypted: false,
    canInvite: true,
    canSetName: true,
    canSetTopic: true,
    total: 3,
    matched: 3,
    members: [
      for (final person in const [
        RoomPerson(id: '@river:test', name: 'River Song', membership: 'join'),
        RoomPerson(id: '@rory:test', name: 'Rory', membership: 'join'),
        RoomPerson(id: '@tester:test', name: 'Self', membership: 'join'),
      ])
        if (person.name.toLowerCase().contains(query.toLowerCase())) person,
    ],
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  useGenericPlatform();
  genericTestWidgets(
    'saving an invite power level names the permission before writing',
    (tester) async {
      final backend = _Backend();
      final controller = ChatController(backend)..start();
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => BloatButton(
              onPressed: () => showConversationTool(
                context,
                controller,
                firstRoom,
                RoomTool.policy,
              ),
              child: const Text('Room access'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Room access'));
      await tester.pumpAndSettle();
      final choice = find.text('Invite people · 0');
      await tester.ensureVisible(choice);
      await tester.tap(choice);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText).last, '25');
      await tester.pumpAndSettle();
      final save = find.text('Save permission');
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(
        find.text('Change required power level for “Invite people”?'),
        findsOneWidget,
      );
      expect(backend.policyWrites, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );
  test('a sent sticker exposes forwarding while a pending sticker waits for its event ID', () async {
    final controller = ChatController(_Backend());
    addTearDown(controller.dispose);
    ChatMessage sticker(String? event) => ChatMessage(
      id: 'row',
      eventId: event,
      senderId: '@user:test',
      senderName: 'User',
      body: 'Sticker',
      timestamp: DateTime(2026),
      kind: MessageKind.sticker,
    );
    expect(controller.canForwardMessage(sticker(r'$sticker')), isTrue);
    expect(controller.canForwardMessage(sticker(null)), isFalse);
  });

  genericTestWidgets(
    'failed attachment blocks its room, survives a thread view and allows duplicate review',
    (tester) async {
      final backend = _BlockedUpload();
      final controller = ChatController(backend)..start();
      final layout = TimelineLayout();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
        layout.dispose();
      });
      backend.publish();
      await controller.selectRoom(firstRoom);
      final state = TimelineState(
        room: firstRoom,
        threadRootId: r'$root',
        messages: [
          ChatMessage(
            id: 'row',
            transactionId: 'first',
            senderId: backend.userId,
            senderName: 'You',
            body: 'Message in thread',
            timestamp: DateTime(2026),
            isOwn: true,
            status: SendStatus.pending,
          ),
        ],
      );
      controller.timeline.value = state;
      await tester.pumpWidget(
        BloatApplication(
          home: Row(
            children: [
              SizedBox(
                width: 260,
                child: RoomSidebar(
                  controller: controller,
                  onSwitchRoom: () {},
                  onSignOut: () {},
                  onToggleTheme: () {},
                ),
              ),
              Expanded(
                child: ConversationView(
                  controller: controller,
                  state: state,
                  layout: layout,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(ValueKey('send-blocked-${firstRoom.id}')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('send-blocked-${secondRoom.id}')),
        findsNothing,
      );
      expect(find.textContaining('3 later sends are waiting.'), findsOneWidget);
      expect(find.text('Blocked by earlier send'), findsOneWidget);
      backend.updates.add(
        RoomListUpdate(
          sequence: ++backend.sequence,
          status: ConnectionStatus.online,
          rooms: const [firstRoom, secondRoom],
          sendIssues: null,
        ),
      );
      await tester.pump();
      expect(find.text('Blocked by earlier send'), findsOneWidget);
      expect(find.text('queued duplicate'), findsNothing);
      await tester.tap(find.byKey(ValueKey('review-queue-${firstRoom.id}')));
      await tester.pumpAndSettle();
      expect(find.textContaining('HTTP 413'), findsOneWidget);
      expect(find.text('queued duplicate'), findsOneWidget);
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap(find.text('Cancel queued message…').at(1));
      await tap(find.text('Cancel send'));
      expect(backend.actions, ['cancel duplicate']);
      expect(find.text('queued duplicate'), findsNothing);
      await tap(find.text('Retry attachment'));
      expect(find.textContaining('automatically').last, findsOneWidget);
      await tap(find.text('Back'));
      expect(backend.actions, ['cancel duplicate']);
      await tap(find.text('Discard attachment…'));
      await tap(find.text('Keep'));
      expect(backend.actions, ['cancel duplicate']);
      await tap(find.text('Retry attachment'));
      // A second pane cancels one of the sends while the dialog is open.
      backend.later.removeLast();
      backend.publish();
      await tap(find.text('Retry'));
      expect(backend.actions, ['cancel duplicate']);
      expect(find.text('queued last'), findsNothing);
      await tap(find.text('Retry attachment'));
      await tap(find.text('Retry'));
      expect(backend.actions, ['cancel duplicate', 'retry upload']);
      expect(
        find.text('There are no failed sends in this room.'),
        findsOneWidget,
      );
      await tap(find.text('Close').last);
      expect(
        find.byKey(ValueKey('send-blocked-${firstRoom.id}')),
        findsNothing,
      );
      expect(find.text('Sending…'), findsOneWidget);
      backend.publish(status: ConnectionStatus.reconnecting);
      await tester.pump();
      expect(find.text('Queued · Offline'), findsOneWidget);
      backend.publish(retrying: true);
      await tester.pump();
      expect(find.text('Retrying…'), findsOneWidget);
      expect(find.text('Review'), findsNothing);
    },
    variant: TargetPlatformVariant({
      TargetPlatform.windows,
      TargetPlatform.macOS,
      TargetPlatform.linux,
    }),
  );

  genericTestWidgets(
    'review pages reach the last waiting send and cancel it without releasing the room',
    (tester) async {
      final backend = _BlockedUpload();
      backend.later.addAll([
        for (int i = 4; i <= 51; i++)
          (
            transactionId: 'item-$i',
            kind: 'message',
            createdAtMs: null,
            preview: 'queued item $i',
          ),
      ]);
      final controller = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
      });
      backend.publish();
      await tester.pumpWidget(
        BloatApplication(
          home: SendQueueBanner(controller: controller, room: firstRoom),
        ),
      );
      Future<void> tap(String label) async {
        final finder = find.text(label);
        await tester.ensureVisible(finder);
        await tester.pumpAndSettle();
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      await tap('Review');
      expect(find.text('1–50 of 51 waiting sends'), findsOneWidget);
      expect(find.text('queued item 51'), findsNothing);
      // A replacement on the hidden page must invalidate the review even
      // when both the first page and the total count are unchanged.
      final original = backend.later.removeLast();
      backend.later.add((
        transactionId: 'replacement',
        kind: 'message',
        createdAtMs: null,
        preview: 'a different item',
      ));
      await tap('Next');
      expect(find.text('queued first'), findsOneWidget);
      expect(find.text('a different item'), findsNothing);
      expect(backend.actions, isEmpty);
      backend.later.last = original;
      await tap('Next');
      expect(find.text('queued first'), findsOneWidget);
      await tap('Next');
      expect(find.text('51 of 51 waiting sends'), findsOneWidget);
      expect(find.text('queued item 51'), findsOneWidget);
      await tap('Previous');
      expect(find.text('queued first'), findsOneWidget);
      await tap('Next');
      await tap('Cancel queued message…');
      await tap('Cancel send');
      expect(backend.actions, ['cancel item-51']);
      expect(backend.blocked, isTrue);
      expect(find.text('queued first'), findsOneWidget);
      expect(find.text('queued item 51'), findsNothing);
      expect(find.text('Next'), findsNothing);
    },
  );

  genericTestWidgets(
    'a failed row cannot bypass review before the room summary arrives',
    (tester) async {
      final backend = _BlockedUpload();
      final controller = ChatController(backend)..start();
      final layout = TimelineLayout();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
        layout.dispose();
      });
      // The timeline is already aware of a failed send. The debounced room
      // update has not arrived yet. Reading the SDK directly finds three waiting.
      backend.updates.add(
        RoomListUpdate(
          sequence: ++backend.sequence,
          rooms: const [firstRoom, secondRoom],
          status: ConnectionStatus.online,
        ),
      );
      await controller.selectRoom(firstRoom);
      expect(controller.sendIssues.value, isEmpty);
      expect((await backend.failedRoomSend(firstRoom.id))?.waitingCount, 3);
      final state = TimelineState(
        room: firstRoom,
        messages: [
          ChatMessage(
            id: 'row',
            transactionId: 'upload',
            senderId: backend.userId,
            senderName: 'You',
            body: 'Attachment',
            timestamp: DateTime(2026),
            isOwn: true,
            status: SendStatus.failed,
          ),
        ],
      );
      controller.timeline.value = state;
      await tester.pumpWidget(
        BloatApplication(
          home: ConversationView(
            controller: controller,
            state: state,
            layout: layout,
          ),
        ),
      );
      await tester.pumpAndSettle();
      backend.readError = true;
      await tester.tap(find.text('Retry send'));
      await tester.pumpAndSettle();
      expect(backend.actions, isEmpty);
      expect(find.text('Queue read failed'), findsOneWidget);
      backend.readError = false;
      await tester.tap(find.text('Retry send'));
      await tester.pumpAndSettle();
      expect(backend.actions, isEmpty);
      expect(find.textContaining('HTTP 413'), findsOneWidget);
    },
  );

  genericTestWidgets(
    'the message menu cancels a waiting item but reviews a failed send',
    (tester) async {
      final backend = _BlockedUpload();
      final controller = ChatController(backend)..start();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
      });
      backend.publish();
      await controller.selectRoom(firstRoom);
      Future<void> cancel(String id, SendStatus status) async {
        await tester.pumpWidget(
          BloatApplication(
            home: Center(
              child: MessageActions(
                controller: controller,
                roomId: firstRoom.id,
                message: ChatMessage(
                  id: id,
                  transactionId: id,
                  senderId: backend.userId,
                  senderName: 'You',
                  body: id,
                  timestamp: DateTime(2026),
                  isOwn: true,
                  status: status,
                ),
                child: Text(id),
              ),
            ),
          ),
        );
        await tester.tap(find.text(id), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cancel send'));
        await tester.pumpAndSettle();
      }

      await cancel('duplicate', SendStatus.pending);
      expect(backend.actions, ['cancel duplicate']);
      expect(backend.recoveryActions, [SendRecoveryAction.cancelWaiting]);
      await cancel('upload', SendStatus.failed);
      expect(backend.actions, ['cancel duplicate']);
      expect(find.textContaining('HTTP 413'), findsOneWidget);
      expect(find.text('2 later sends are waiting.'), findsOneWidget);
    },
  );

  genericTestWidgets(
    'inline retry opens review and stale cancellation cannot clear a new blocker',
    (tester) async {
      final backend = _BlockedUpload();
      final controller = ChatController(backend)..start();
      final layout = TimelineLayout();
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await settleController(tester, controller.dispose());
        layout.dispose();
      });
      backend.publish();
      await controller.selectRoom(firstRoom);
      final state = TimelineState(
        room: firstRoom,
        messages: [
          ChatMessage(
            id: 'row',
            transactionId: 'upload',
            senderId: backend.userId,
            senderName: 'You',
            body: 'Attachment',
            timestamp: DateTime(2026),
            isOwn: true,
            status: SendStatus.failed,
          ),
        ],
      );
      controller.timeline.value = state;
      await tester.pumpWidget(
        BloatApplication(
          home: ConversationView(
            controller: controller,
            state: state,
            layout: layout,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry send'));
      await tester.pumpAndSettle();
      expect(backend.actions, isEmpty);
      expect(find.textContaining('HTTP 413'), findsOneWidget);
      final cancel = find.text('Cancel queued message…').first;
      await tester.ensureVisible(cancel);
      await tester.pumpAndSettle();
      await tester.tap(cancel);
      await tester.pumpAndSettle();
      // Another pane has already resolved the original blocker.
      backend.blocked = false;
      backend.publish();
      await tester.tap(find.text('Cancel send'));
      await tester.pumpAndSettle();
      expect(backend.actions, isEmpty);
      expect(
        find.text('There are no failed sends in this room.'),
        findsOneWidget,
      );
    },
  );

  genericTestWidgets(
    'Room details recovers off-screen sends by room and transaction',
    (tester) async {
      final backend = _RecoveryBackend();
      final controller = ChatController(backend);
      await tester.pumpWidget(
        BloatApplication(
          home: RoomDetailsDialog(
            controller: controller,
            room: firstRoom,
            embedded: true,
          ),
        ),
      );
      final open = find.byKey(const ValueKey('room-info-failed-sends'));
      await tester.ensureVisible(open);
      await tester.tap(open);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry edit'));
      await tester.pumpAndSettle();
      expect(find.text('Retry removal'), findsNothing);
      await tester.tap(find.text('Discard removal…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep'));
      await tester.pumpAndSettle();
      expect(backend.actions, [('retry', firstRoom.id, 'failed-edit')]);
      await tester.tap(find.text('Discard removal…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(backend.actions.last, ('cancel', firstRoom.id, 'failed-removal'));
      expect(
        find.text('There are no failed sends in this room.'),
        findsOneWidget,
      );
      // The mutation checks the review atomically. Reload after each action.
      expect(backend.reads, List.filled(3, firstRoom.id));
      await tester.pumpWidget(const SizedBox());
      await controller.dispose();
    },
  );
  for (final restricted in [false, true]) {
    genericTestWidgets(
      'room access changes require confirmation, restricted = $restricted',
      (tester) async {
        final backend = _Backend()
          ..joinRule = restricted ? 'restricted' : 'invite';
        final controller = ChatController(backend)..start();
        await tester.pumpWidget(
          BloatApplication(
            home: Builder(
              builder: (context) => BloatButton(
                onPressed: () => showConversationTool(
                  context,
                  controller,
                  firstRoom,
                  RoomTool.policy,
                ),
                child: const Text('Room access'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Room access'));
        await tester.pumpAndSettle();
        if (restricted) {
          expect(find.text('Who can join · restricted'), findsOneWidget);
          expect(find.text('public'), findsNothing);
          await tester.tap(find.text('Add allowed room…'));
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(EditableText), '!space:localhost');
          await tester.pump();
          await tester.ensureVisible(find.text('Save access rule'));
          await tester.tap(find.text('Save access rule'));
          await tester.pumpAndSettle();
          expect(
            find.text('Allow members of this room to join?'),
            findsOneWidget,
          );
          await tester.tap(find.text('Change'));
          await tester.pumpAndSettle();
          expect(backend.policyWrites.removeLast(), (
            'add_allowed_room',
            'restricted',
            '!space:localhost',
          ));
        }
        final choice = find.text(restricted ? 'world readable' : 'public');
        await tester.ensureVisible(choice);
        await tester.tap(choice);
        await tester.pumpAndSettle();
        expect(backend.policyWrites, isEmpty);
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
        expect(backend.policyWrites, isEmpty);
        await tester.tap(choice);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Change'));
        await tester.pumpAndSettle();
        expect(backend.policyWrites, [
          restricted
              ? ('history', 'shared', 'world_readable')
              : ('join', 'invite', 'public'),
        ]);
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.dispose);
      },
    );
  }
  genericTestWidgets(
    'a preview message can be forwarded, pinned and unpinned from its menu',
    (tester) async {
      final backend = ThreadedPreviewBackend();
      final rooms = (await tester.runAsync(() => backend.watchRooms().first))!
          .rooms;
      final source = rooms.first, destination = rooms[1];
      final controller = ChatController(backend);
      controller.rooms.value = rooms;
      final message = (await tester.runAsync(
        () => backend.watchTimeline(source.id, 90).first,
      ))!.messages.first;
      await backend.closeTimeline(90);
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: MessageActions(
              controller: controller,
              roomId: source.id,
              message: message,
              child: Text(message.body),
            ),
          ),
        ),
      );
      Future<void> openMenu() async {
        await tester.tap(
          find.text(message.body),
          buttons: kSecondaryMouseButton,
        );
        await tester.pumpAndSettle();
      }

      await openMenu();
      expect(
        tester.getCenter(find.text('Reply')).dy,
        lessThan(tester.getCenter(find.text('Forward…')).dy),
      );
      await tester.tap(find.text('Forward…'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Design studio ·'));
      await tester.pump();
      await tester.tap(find.text('Forward'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 200));
      final copy = (await tester.runAsync(
        () => backend.watchTimeline(destination.id, 91).first,
      ))!.messages.last;
      await backend.closeTimeline(91);
      expect(copy.body, message.body);
      expect(copy.isOwn, isTrue);
      expect(copy.eventId, isNot(message.eventId));

      for (final add in [true, false]) {
        await openMenu();
        await tester.tap(find.text('Pinned messages…'));
        await tester.pumpAndSettle();
        expect(find.textContaining('Saturday photo walk'), findsOneWidget);
        await tester.tap(
          find.text(add ? 'Pin this message' : 'Unpin this message'),
        );
        await tester.pumpAndSettle();
        expect(
          (await backend.pinnedMessages(source.id)).contains(message.eventId),
          add,
        );
      }
      expect(await backend.pinnedMessages(destination.id), isEmpty);
      await tester.pumpWidget(const SizedBox());
      await controller.dispose();
    },
  );

  genericTestWidgets(
    'room pins stay readable when a member cannot change them',
    (tester) async {
      final backend = _Backend()..allowPin = false;
      final controller = ChatController(backend)..start();
      final target = ChatMessage(
        id: 'row',
        eventId: r'$earlier',
        senderId: '@member:test',
        senderName: 'Member',
        body: 'Poll',
        kind: MessageKind.poll,
        timestamp: DateTime(2026),
      );
      await controller.selectRoom(firstRoom);
      await tester.pumpWidget(
        BloatApplication(
          home: Center(
            child: MessageActions(
              controller: controller,
              roomId: firstRoom.id,
              message: target,
              child: const Text('Poll'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Poll'), buttons: kSecondaryMouseButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Pinned messages…'));
      await tester.pumpAndSettle();
      expect(find.text('Alex · Earlier decision'), findsOneWidget);
      expect(find.text('Unpin this message'), findsNothing);
      expect(find.byIcon(CupertinoIcons.pin_slash), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );
  genericTestWidgets(
    'create a public Space and select it without opening a message timeline',
    (tester) async {
      final backend = _Backend(), controller = ChatController(backend)..start();
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => BloatButton(
              onPressed: () => showBloatDialog<void>(
                context: context,
                builder: (_) => CreateRoomDialog(controller: controller),
              ),
              child: const Text('New'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('New'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create a Space').last);
      await tester.pump();
      await tester.tap(find.text('Public and listed in the room directory'));
      await tester.enterText(
        find.byKey(const ValueKey('create-room-name')),
        'Releases',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('create-room-submit')));
      await tester.pumpAndSettle();
      expect(backend.creations.single.$1, 'Releases');
      expect(backend.creations.single.$2, isTrue);
      expect(backend.creations.single.$3, isTrue);
      expect(controller.selectedSpace.value, '!new:test');
      expect(backend.openedRooms, isNot(contains('!new:test')));
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );
  Future<(ChatController, _Backend)> showComposer(WidgetTester tester) async {
    final backend = _Backend(), controller = ChatController(backend)..start();
    await controller.selectRoom(firstRoom);
    await tester.pumpWidget(
      BloatApplication(
        home: CupertinoPageScaffold(
          child: MessageComposer(controller: controller, room: firstRoom),
        ),
      ),
    );
    await tester.pump();
    return (controller, backend);
  }

  String composerText(WidgetTester tester) =>
      tester.widget<EditableText>(find.byType(EditableText)).controller.text;

  genericTestWidgets(
    'slash commands complete from a described list by keyboard',
    (tester) async {
      final (controller, backend) = await showComposer(tester);
      final input = find.byKey(const ValueKey('message-input'));
      final list = find.byKey(const ValueKey('command-suggestions'));
      await tester.enterText(input, '/');
      await tester.pump();
      expect(list, findsOneWidget);
      expect(find.text('/me'), findsOneWidget);
      expect(find.text('<action>'), findsOneWidget);
      expect(find.text('Say what you are doing: * You wave'), findsOneWidget);
      expect(
        find.text('Slap someone around a bit with a large trout'),
        findsOneWidget,
      );
      // Arrows choose a command and Tab completes it without sending.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(composerText(tester), '/slap ');
      expect(list, findsNothing);
      // Enter completes a command that needs more, rather than sending it.
      await tester.enterText(input, '/me');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(composerText(tester), '/me ');
      expect(backend.calls.where((call) => call.$1 == 'send'), isEmpty);
      // Escape hides the list until the text changes.
      await tester.enterText(input, '/to');
      await tester.pump();
      expect(find.text('/topic'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(list, findsNothing);
      expect(composerText(tester), '/to');
      await tester.enterText(input, '/top');
      await tester.pump();
      expect(list, findsOneWidget);
      // A doubled slash sends a literal one, so nothing completes it.
      await tester.enterText(input, '//me');
      await tester.pump();
      expect(list, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );

  genericTestWidgets('/time shows what it sends before sending', (
    tester,
  ) async {
    final (controller, backend) = await showComposer(tester);
    final input = find.byKey(const ValueKey('message-input'));
    final preview = find.byKey(const ValueKey('time-preview'));
    await tester.enterText(input, '/time ');
    await tester.pump();
    expect(
      find.descendant(
        of: preview,
        matching: find.textContaining('Write a date and a time'),
      ),
      findsOneWidget,
    );
    await tester.enterText(input, '/time 2026-12-05 16:00 | standup');
    await tester.pump();
    expect(
      find.descendant(
        of: preview,
        matching: find.textContaining(
          RegExp(r'^Sends Sat 2026-12-05 16:00 UTC[+-]\d{2}:\d{2} — standup$'),
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: preview, matching: find.textContaining(' UTC')),
      findsNWidgets(2),
    );
    await tester.enterText(input, '/time 16:00');
    await tester.pump();
    expect(
      find.descendant(of: preview, matching: find.textContaining('Add a date')),
      findsOneWidget,
    );
    await tester.enterText(input, 'at 16:00');
    await tester.pump();
    expect(preview, findsNothing);
    expect(backend.calls.where((call) => call.$1 == 'send'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(controller.dispose);
  });

  genericTestWidgets(
    '/slap suggests members by name and never everyone in the room',
    (tester) async {
      final (controller, backend) = await showComposer(tester);
      final input = find.byKey(const ValueKey('message-input'));
      Future<void> settle() async {
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();
      }

      // An ordinary mention can notify everyone in this room.
      await tester.enterText(input, '@ro');
      await settle();
      expect(find.byKey(const ValueKey('mention-@room')), findsOneWidget);
      // A slap names one person, typed as on IRC without an @.
      await tester.enterText(input, '/slap ro');
      await settle();
      expect(find.byKey(const ValueKey('mention-@rory:test')), findsOneWidget);
      expect(find.byKey(const ValueKey('mention-@room')), findsNothing);
      await tester.enterText(input, '/slap riv');
      await settle();
      expect(find.byKey(const ValueKey('mention-@river:test')), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(composerText(tester), '/slap @river:test ');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(backend.calls.last, ('send', firstRoom.id, '/slap @river:test '));
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );

  genericTestWidgets(
    'composer typing has separate send and receive preferences and expires on idle',
    (tester) async {
      final backend = _Backend(), controller = ChatController(backend)..start();
      await controller.selectRoom(firstRoom);
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: MessageComposer(controller: controller, room: firstRoom),
          ),
        ),
      );
      await tester.pump();
      backend.incoming.add(['@alex:test']);
      await tester.pump();
      await tester.pump();
      expect(find.text('@alex:test is typing…'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'private draft');
      expect(backend.typing, isEmpty);
      controller.setTypingPreferences(send: true, show: true);
      await tester.pump();
      expect(find.text('@alex:test is typing…'), findsOneWidget);
      controller.setTypingPreferences(send: true, show: false);
      await tester.pump();
      expect(find.textContaining('is typing…'), findsNothing);
      await tester.enterText(find.byType(EditableText), 'shared typing');
      await tester.pump();
      expect(backend.typing, [(firstRoom.id, true)]);
      await tester.pump(const Duration(seconds: 4));
      expect(backend.typing, [(firstRoom.id, true), (firstRoom.id, false)]);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
      await backend.incoming.close();
    },
  );
  test('slash commands retain newer drafts and failed commands never reach the send queue', () async {
    final backend = _Backend()..topicGate = Completer<void>();
    final controller = ChatController(backend)..start();
    await controller.selectRoom(firstRoom);
    final room = firstRoom.id;
    controller.saveComposerText(room, '/topic Design');
    final submit = controller.submitMessage(room, '/topic Design');
    await Future<void>.delayed(Duration.zero);
    controller.saveComposerText(room, 'new draft');
    backend.topicGate!.complete();
    await submit;
    expect(backend.calls, [('topic', room, 'Design')]);
    expect(controller.draftFor(room), 'new draft');
    await expectLater(
      controller.submitMessage(room, '/unknown test'),
      throwsA(isA<ChatFailure>()),
    );
    await expectLater(
      controller.submitMessage(room, '/slap '),
      throwsA(isA<ChatFailure>()),
    );
    expect(backend.calls, hasLength(1));
    controller.saveComposerText(room, '/slap River Song');
    await controller.submitMessage(room, '/slap River Song');
    expect(backend.calls.last, ('send', room, '/slap River Song'));
    expect(controller.draftFor(room), isEmpty);
    await controller.dispose();
  });

  test('/time sends the resolved time and clears the draft as typed', () async {
    final backend = _Backend();
    final controller = ChatController(backend)..start();
    await controller.selectRoom(firstRoom);
    final room = firstRoom.id;
    const typed = '/time 2026-12-05 16:00 | standup';
    final expected = resolveTimeCommand(
      ' 2026-12-05 16:00 | standup',
      now: DateTime.now(),
    ).command!;
    expect(expected.command, startsWith('/time 2026-12-05T16:00'));
    controller.saveComposerText(room, typed);
    await controller.submitMessage(room, typed);
    expect(backend.calls.last, ('send', room, expected.command));
    expect(controller.draftFor(room), isEmpty);
    // A line break after /time is as good as a space.
    await controller.submitMessage(room, '/time\n2026-12-05 16:00');
    expect(backend.calls.last, (
      'send',
      room,
      expected.command.split(' | ').first,
    ));
    // Nothing that could be read two ways reaches the send queue.
    final sends = backend.calls.length;
    for (final input in [
      '/time 16:00',
      '/time fri 4pm',
      '/time',
      '/time 12pm tomorrow',
    ]) {
      await expectLater(
        controller.submitMessage(room, input),
        throwsA(isA<ChatFailure>()),
        reason: input,
      );
    }
    expect(backend.calls, hasLength(sends));
    await controller.dispose();
  });
  genericTestWidgets(
    'continuous typing renews between the SDK resend gate and server expiry',
    (tester) async {
      final activity = TypingActivity();
      final backend = _Backend();
      final editor = Object();
      addTearDown(activity.dispose);
      activity.edited(editor, backend, firstRoom.id);
      await tester.pump(const Duration(seconds: 2));
      activity.edited(editor, backend, firstRoom.id);
      await tester.pump(const Duration(seconds: 1));
      expect(backend.typing, [(firstRoom.id, true)]);
      await tester.pump(const Duration(milliseconds: 750));
      expect(backend.typing, [(firstRoom.id, true), (firstRoom.id, true)]);
      await tester.pump(const Duration(seconds: 3));
      expect(backend.typing.last, (firstRoom.id, false));
    },
  );
  test('disposing while typing starts still clears the room after the in-flight notice', () async {
    final activity = TypingActivity(),
        backend = _Backend()..typingGate = Completer<void>();
    activity.edited(Object(), backend, firstRoom.id);
    activity.dispose();
    backend.typingGate!.complete();
    await Future<void>.delayed(Duration.zero);
    expect(backend.typing, [(firstRoom.id, true), (firstRoom.id, false)]);
  });
  genericTestWidgets(
    'text previews require an explicit load and reset with the URL',
    (tester) async {
      final backend = _Backend();
      Future<void> show(String body) => tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: MessageText(
              body: body,
              style: const TextStyle(),
              previewBackend: backend,
            ),
          ),
        ),
      );
      await show('See https://example.test/notes?version=2#private-section');
      expect(backend.calls, isEmpty);
      await tester.tap(find.textContaining('Load preview from homeserver'));
      await tester.pumpAndSettle();
      expect(find.text('Release notes'), findsOneWidget);
      expect(backend.calls, [
        ('preview', 'https://example.test/notes?version=2', ''),
      ]);
      await show('See https://example.test/notes?version=2#other-section');
      expect(find.text('Release notes'), findsOneWidget);
      await show('See https://example.test/other');
      expect(find.text('Release notes'), findsNothing);
      expect(backend.calls, hasLength(1));
    },
  );
  genericTestWidgets(
    'account settings retain the acknowledged keyword while sync catches up',
    (tester) async {
      final backend = _Backend()
        ..delayKeywordSync = true
        ..failDefaults = true;
      await tester.pumpWidget(
        BloatApplication(
          home: CupertinoPageScaffold(
            child: NotificationRulesDialog(backend: backend),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Room defaults unavailable.'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'deployment');
      await tester.pump();
      await tester.tap(find.text('Add keyword'));
      await tester.pumpAndSettle();
      expect(backend.keywords, ['deployment']);
      expect(find.text('deployment'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'deployment');
      await tester.pump();
      expect(
        tester
            .widget<BloatTextButton>(
              find.widgetWithText(BloatTextButton, 'Add keyword'),
            )
            .onPressed,
        isNull,
      );
      backend
        ..failDefaults = false
        ..delayKeywordSync = false;
      await tester.tap(find.text('Reload'));
      await tester.pumpAndSettle();
      expect(find.text('Room defaults unavailable.'), findsNothing);
      expect(find.text('Encrypted two-person rooms'), findsOneWidget);
    },
  );
  for (final tool in [RoomTool.forwarding, RoomTool.pins]) {
    genericTestWidgets(
      'room dialog ${tool.name} uses the selected event and destination',
      (tester) async {
        final backend = _Backend(),
            controller = ChatController(backend)..start();
        await controller.selectRoom(firstRoom);
        final message = ChatMessage(
          id: 'stable-row',
          eventId: r'$source',
          senderId: '@user:test',
          senderName: 'User',
          body: 'Source message',
          timestamp: DateTime(2026),
        );
        await tester.pumpWidget(
          BloatApplication(
            home: Builder(
              builder: (context) => BloatButton(
                onPressed: () => showConversationTool(
                  context,
                  controller,
                  firstRoom,
                  tool,
                  message: message,
                ),
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        if (tool == RoomTool.forwarding) {
          await tester.tap(find.textContaining('Second ·'));
          await tester.pump();
          expect(
            find.textContaining('destination room is unencrypted'),
            findsOneWidget,
          );
          expect(backend.calls, isEmpty);
          await tester.enterText(find.byType(EditableText), 'no such room');
          await tester.pump();
          expect(
            tester
                .widget<BloatButton>(
                  find.widgetWithText(BloatButton, 'Forward'),
                )
                .onPressed,
            isNull,
          );
          await tester.enterText(find.byType(EditableText), '');
          await tester.pump();
          await tester.tap(find.textContaining('Second ·'));
          await tester.pump();
          controller.rooms.value = [firstRoom];
          await tester.pump();
          expect(
            find.textContaining('destination room is unencrypted'),
            findsNothing,
          );
          controller.rooms.value = [firstRoom, secondRoom];
          await tester.pump();
          await tester.tap(find.textContaining('Second ·'));
          await tester.pump();
          backend.forwardGate = Completer<void>();
          await tester.tap(find.text('Forward'));
          await tester.pump();
          var drained = false;
          final shutdown = controller.prepareWorkspaceShutdown().then(
            (_) => drained = true,
          );
          unawaited(
            showBloatDialog<void>(
              context: tester.element(find.text('Forward message')),
              builder: (_) => const BloatDialog(title: Text('Another dialog')),
            ),
          );
          await tester.pump();
          expect(drained, isFalse);
          backend.forwardGate!.complete();
          await tester.pumpAndSettle();
          await shutdown;
          expect(find.text('Another dialog'), findsOneWidget);
          expect(
            find.text('Forward message', skipOffstage: false),
            findsNothing,
          );
          controller.cancelWorkspaceShutdown();
          expect(backend.calls, [(firstRoom.id, 'stable-row', secondRoom.id)]);
        } else {
          expect(find.text('Alex · Earlier decision'), findsOneWidget);
          await tester.tap(find.text('Pin this message'));
          await tester.pumpAndSettle();
          expect(backend.pins, [r'$earlier', r'$source']);
        }
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.dispose);
      },
    );
  }
  genericTestWidgets(
    'unpinning keeps each preview and navigation on its own event',
    (tester) async {
      const remaining = r'$remaining';
      final backend = _Backend()..delayUnpinSync = true;
      backend.pins.add(remaining);
      backend.pendingPreviews[remaining] = Completer();
      final controller = ChatController(backend)..start();
      await controller.selectRoom(firstRoom);
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => BloatButton(
              onPressed: () => showRoomDetails(context, controller, firstRoom),
              child: const Text('Open details'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open details'));
      await tester.pumpAndSettle();
      final pins = find.byKey(const ValueKey('room-info-pins'));
      await tester.ensureVisible(pins);
      await tester.tap(pins);
      await tester.pumpAndSettle();
      expect(find.text('Alex · Earlier decision'), findsOneWidget);
      await tester.tap(find.byIcon(CupertinoIcons.pin_slash).first);
      await tester.pumpAndSettle();
      expect(find.text('Alex · Earlier decision'), findsNothing);
      expect(find.text('Loading message…'), findsOneWidget);
      backend.pendingPreviews[remaining]!.complete('Remaining pin');
      backend.timelines[controller.timelineGeneration]!.add(
        TimelineBatch(
          subscriptionId: controller.timelineGeneration,
          sequence: 1,
          messages: [
            ChatMessage(
              id: 'row',
              eventId: remaining,
              senderId: '@peer:test',
              senderName: 'Peer',
              body: 'Still pinned',
              timestamp: DateTime(2026),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remaining pin'));
      await tester.pumpAndSettle();
      expect(controller.messageReveal.value?.eventId, remaining);
      expect(find.text('Open details'), findsOneWidget);
      expect(pins, findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );
  genericTestWidgets(
    'Space membership follows sync while keeping a pending sync echo',
    (tester) async {
      final backend = _Backend()..manageChildren = true;
      final controller = ChatController(backend)..start();
      final space = ChatRoom(id: '!space:test', name: 'Space', isSpace: true);
      await controller.selectRoom(firstRoom);
      controller.rooms.value = [space, secondRoom];
      await tester.pumpWidget(
        BloatApplication(
          home: Builder(
            builder: (context) => BloatButton(
              onPressed: () => showConversationTool(
                context,
                controller,
                space,
                RoomTool.children,
              ),
              child: const Text('Manage'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Manage'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Second ·'));
      await tester.pumpAndSettle();
      expect(backend.calls, [(space.id, secondRoom.id, 'add')]);
      const external = '!external:test';
      controller.rooms.value = [
        ChatRoom(
          id: space.id,
          name: space.name,
          isSpace: true,
          spaceChildren: const [external],
        ),
        secondRoom,
      ];
      await tester.pump();
      expect(find.textContaining('✓  Second'), findsOneWidget);
      expect(find.textContaining('✓  !external:test'), findsOneWidget);
      controller.rooms.value = [space, secondRoom];
      await tester.pump();
      expect(find.textContaining(external), findsNothing);
      expect(find.textContaining('✓  Second'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.dispose);
    },
  );
}
