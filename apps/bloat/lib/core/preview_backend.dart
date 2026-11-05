import 'dart:async';

import 'chat_backend.dart';
import 'models.dart';
import 'message_actions_backend.dart';

/// Deterministic development fixture. No account or network access is involved.
class PreviewBackend implements ChatBackend, MessageActionsBackend {
  PreviewBackend({this.roomCount = 8, this.historySize = 24});

  final int roomCount;
  final int historySize;
  final _updates = StreamController<String>.broadcast(sync: true);
  final Map<String, List<ChatMessage>> _outgoing = {};
  final Map<int, String> _subscriptions = {};
  final Map<String, int> _loaded = {};
  int _nextId = 0;
  final _overrides = <String, ChatMessage>{};
  bool _closed = false;

  @override
  String get userId => '@you:local.preview';
  @override
  bool get isPreview => true;

  static const _names = [
    'General',
    'Design studio',
    'Weekend plans',
    'Flutter',
    'Music exchange',
    'Reading room',
    'Photography',
    'Small victories',
  ];
  static const _bodies = [
    'A little place to keep the conversation going.',
    'Morning! What is everyone working on today?',
    'Taking a slower start. Coffee first, then a walk.',
    'That sounds like a pretty good plan.',
    'I finally sorted through the photos from the weekend.',
    'The light in the evening was incredible.',
    'Send a few over when you get a chance.',
    'Will do. There are a couple I think you’ll like.',
    'Also, are we still meeting on Saturday?',
    'Absolutely. Same place, around ten?',
    'Perfect. See you there 🌿',
    'I’ll bring the good coffee this time.',
  ];

  @override
  Stream<RoomListUpdate> watchRooms() => Stream.value(
    RoomListUpdate(
      status: ConnectionStatus.online,
      rooms: List.generate(
        roomCount,
        (i) => ChatRoom(
          id: '!preview-$i:local.preview',
          name: i < _names.length ? _names[i] : 'Conversation ${i + 1}',
          topic: i == 0
              ? 'Good conversations, at your own pace.'
              : 'A place for ${i < _names.length ? _names[i].toLowerCase() : 'conversation'}.',
          // Preview must never imply actual end-to-end encryption.
          unreadCount: i == 1
              ? 3
              : i == 4
              ? 1
              : 0,
        ),
      ),
    ),
  );

  List<ChatMessage> _messages(String roomId) {
    final loaded = _loaded[roomId] ?? 30;
    final start = (historySize - loaded).clamp(0, historySize);
    final base = DateTime(2026, 10, 28, 9);
    final messages = [
      for (var i = start; i < historySize; i++)
        ChatMessage(
          id: '$roomId-$i',
          eventId: '\$preview-$roomId-$i',
          canReply: true,
          canReact: true,
          senderId: i % 3 == 0 ? '@maya:local.preview' : '@leo:local.preview',
          senderName: i % 3 == 0 ? 'Maya' : 'Leo',
          body: _bodies[i % _bodies.length],
          timestamp: base.add(Duration(minutes: i)),
        ),
      ...?_outgoing[roomId],
    ].map((message) => _overrides[message.id] ?? message).toList();
    final events = {
      for (final message in messages)
        if (message.eventId != null) message.eventId!: message,
    };
    return messages.skip((messages.length - 500).clamp(0, messages.length)).map(
      (message) {
        final target = events[message.reply?.eventId];
        return target == null
            ? message
            : message.copyWith(
                reply: ReplyPreview(
                  eventId: target.eventId!,
                  senderId: target.senderId,
                  senderName: target.senderName,
                  body: target.body,
                  unavailable: false,
                ),
              );
      },
    ).toList();
  }

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) {
    _subscriptions[subscriptionId] = roomId;
    var sequence = 0;
    late StreamController<TimelineBatch> controller;
    StreamSubscription<String>? subscription;
    void publish() => controller.add(
      TimelineBatch(
        subscriptionId: subscriptionId,
        sequence: sequence++,
        messages: _messages(roomId),
        readEventId: historySize == 0
            ? null
            : '\$preview-$roomId-${historySize - 1}',
        fullyReadEventId: historySize == 0
            ? null
            : '\$preview-$roomId-${historySize - 1}',
      ),
    );
    controller = StreamController<TimelineBatch>(
      onListen: () {
        subscription = _updates.stream
            .where((id) => id == roomId)
            .listen((_) => publish());
        publish();
      },
      onCancel: () async {
        await subscription?.cancel();
      },
    );
    return controller.stream;
  }

  @override
  Future<void> closeTimeline(int subscriptionId) async {
    _subscriptions.remove(subscriptionId);
  }

  @override
  Future<void> sendText(String roomId, String body) => _enqueue(roomId, body);

  Future<void> _enqueue(
    String roomId,
    String body, {
    ReplyPreview? reply,
  }) async {
    final id = 'local-${_nextId++}';
    final message = ChatMessage(
      id: id,
      transactionId: id,
      canEdit: true,
      reply: reply,
      senderId: userId,
      senderName: 'You',
      body: body,
      timestamp: DateTime.now(),
      isOwn: true,
      status: SendStatus.pending,
    );
    final outgoing = _outgoing.putIfAbsent(roomId, () => []);
    outgoing.add(message);
    if (outgoing.length > 500) outgoing.removeAt(0);
    _updates.add(roomId);
    // Simulate acknowledgement while preserving the local row identity.
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 180), () {
        if (_closed) return;
        final index = outgoing.indexWhere((item) => item.id == message.id);
        if (index < 0) return; // A cancelled local echo must stay cancelled.
        outgoing[index] = outgoing[index].copyWith(
          status: SendStatus.sent,
          eventId: '\$preview-$id',
          canReply: true,
          canRedact: true,
          canReact: true,
        );
        _updates.add(roomId);
      }),
    );
  }

  ChatMessage _message(String room, String id) =>
      _messages(room).where((m) => m.id == id).firstOrNull ??
      (throw const ChatFailure('This message is outside the preview window.'));
  void _replace(String room, ChatMessage message) {
    final outgoing = _outgoing[room];
    final index = outgoing?.indexWhere((m) => m.id == message.id) ?? -1;
    if (index >= 0) {
      outgoing![index] = message;
    } else {
      _overrides[message.id] = message;
    }
    _updates.add(room);
  }

  @override
  Future<void> replyMessage(
    String roomId,
    String messageId,
    String body,
  ) async {
    final target = _message(roomId, messageId);
    if (!target.canReply) {
      throw const ChatFailure('This message cannot be replied to.');
    }
    await _enqueue(
      roomId,
      body,
      reply: ReplyPreview(
        eventId: target.eventId!,
        senderId: target.senderId,
        senderName: target.senderName,
        body: target.body,
        unavailable: false,
      ),
    );
  }

  @override
  Future<void> editMessage(String roomId, String messageId, String body) async {
    final target = _message(roomId, messageId);
    if (!target.canEdit) {
      throw const ChatFailure('Only your own text can be edited.');
    }
    _replace(
      roomId,
      target.copyWith(body: body, edited: target.status == SendStatus.sent),
    );
  }

  @override
  Future<void> toggleReaction(
    String roomId,
    String messageId,
    String key,
  ) async {
    final target = _message(roomId, messageId);
    final reactions = [...target.reactions];
    final index = reactions.indexWhere((reaction) => reaction.key == key);
    if (index >= 0 && reactions[index].selected) {
      final old = reactions.removeAt(index);
      if (old.count > 1) {
        reactions.insert(
          index,
          MessageReaction(
            key: key,
            count: old.count - 1,
            senders: old.senders.where((id) => id != userId).toList(),
          ),
        );
      }
    } else if (index >= 0) {
      final old = reactions[index];
      reactions[index] = MessageReaction(
        key: key,
        count: old.count + 1,
        senders: [...old.senders, userId],
        selected: true,
      );
    } else {
      reactions.add(
        MessageReaction(key: key, count: 1, senders: [userId], selected: true),
      );
    }
    _replace(roomId, target.copyWith(reactions: reactions));
  }

  @override
  Future<void> redactMessage(String roomId, String messageId) async {
    final target = _message(roomId, messageId);
    if (!target.canRedact) {
      throw const ChatFailure('Only your own messages can be removed.');
    }
    _replace(
      roomId,
      target.copyWith(
        body: 'Message removed',
        kind: MessageKind.redacted,
        canEdit: false,
        canReply: false,
        canReact: false,
        canRedact: false,
        edited: false,
        clearReply: true,
        reactions: const [],
      ),
    );
  }

  @override
  Future<void> cancelMessage(String roomId, String transactionId) async {
    final outgoing = _outgoing[roomId];
    outgoing?.removeWhere(
      (message) =>
          message.transactionId == transactionId &&
          message.status != SendStatus.sent,
    );
    _updates.add(roomId);
  }

  @override
  Future<void> fetchReplyDetails(String roomId, String messageId) async {}

  @override
  Future<void> retryMessage(String roomId, String transactionId) async {}

  @override
  Future<bool> loadEarlier(int subscriptionId) async {
    final roomId = _subscriptions[subscriptionId];
    if (roomId == null) return true;
    _loaded[roomId] = ((_loaded[roomId] ?? 30) + 50).clamp(0, 500);
    _updates.add(roomId);
    return _loaded[roomId]! >= historySize;
  }

  @override
  Future<void> logout() => shutdown();

  @override
  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    await _updates.close();
  }
}
