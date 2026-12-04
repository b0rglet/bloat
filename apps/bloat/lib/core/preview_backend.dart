import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'chat_backend.dart';
import 'conversation_tools_backend.dart';
import 'media_backend.dart';
import 'maintenance_backend.dart';
import 'models.dart';
import 'message_actions_backend.dart';
import 'thread_backend.dart';

class _PreviewThread {
  _PreviewThread(this.root);
  ChatMessage root;
  final replies = <ChatMessage>[];
  String? readEventId;
}

class _PreviewData {
  final updates = StreamController<String>.broadcast(sync: true);
  final roomUpdates = StreamController<void>.broadcast(sync: true);
  final latestActivity = <String, DateTime>{};
  final outgoing = <String, List<ChatMessage>>{};
  final overrides = <String, ChatMessage>{};
  final threads = <(String, String), _PreviewThread>{};
  final pins = <String, Set<String>>{};
  int nextId = 0;
  Future<Directory>? mediaDirectory;
  int nextFile = 0;

  Future<Directory> openMediaDirectory() => mediaDirectory ??= Directory
      .systemTemp
      .createTemp('bloat-preview-')
      .onError((Object error, StackTrace trace) {
        mediaDirectory = null;
        Error.throwWithStackTrace(error, trace);
      });
}

class _PreviewAttachment extends Attachment {
  _PreviewAttachment(
    this.file, {
    required super.name,
    required super.mime,
    required super.size,
    required super.contentRevision,
  }) : super(image: mime.startsWith('image/'), encrypted: false);

  final File file;

  Future<void> discard() async {
    try {
      await file.delete();
    } on FileSystemException {
      // The file may already be gone or still open in a viewer. Closing the
      // preview account also removes its temporary directory.
    }
  }
}

/// Deterministic development fixture. No account or network access is involved.
class PreviewBackend implements ChatBackend, MessageActionsBackend {
  PreviewBackend({this.roomCount = 8, this.historySize = 24, this.historyText})
    : _data = _PreviewData(),
      _ownsData = true;

  PreviewBackend._view(PreviewBackend owner)
    : roomCount = owner.roomCount,
      historySize = owner.historySize,
      historyText = owner.historyText,
      _data = owner._data,
      _ownsData = false;

  final int roomCount;
  final int historySize;

  /// Replaces the text of the history message at `index` in every room, or
  /// keeps the generated text when it returns null. A workload such as a
  /// profile uses it to vary what the conversations contain.
  final ({String body, String? formattedBody})? Function(int index)?
  historyText;

  final _PreviewData _data;
  final bool _ownsData;
  final _subscriptions = <int, ({String room, String? root})>{};
  final Map<String, int> _loaded = {};

  static final _startTime = DateTime(2026, 10, 28, 9);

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
  Stream<RoomListUpdate> watchRooms() => Stream.multi((controller) {
    void publish() => controller.add(
      RoomListUpdate(status: ConnectionStatus.online, rooms: _rooms),
    );
    final subscription = _data.roomUpdates.stream.listen(
      (_) => publish(),
      onDone: controller.close,
    );
    controller.onCancel = subscription.cancel;
    publish();
  });

  List<ChatRoom> get _rooms => List.generate(roomCount, (i) {
    final id = '!preview-$i:local.preview';
    final latest =
        _data.latestActivity[id] ??
        (historySize > 0
            ? _startTime.add(Duration(minutes: historySize - 1))
            : null);
    return ChatRoom(
      id: id,
      name: i < _names.length ? _names[i] : 'Conversation ${i + 1}',
      topic: i == 0
          ? 'Good conversations, at your own pace.'
          : 'A place for ${i < _names.length ? _names[i].toLowerCase() : 'conversation'}.',
      // Preview must never imply actual end-to-end encryption.
      latestActivityMs: latest?.millisecondsSinceEpoch,
      favourite: i == 0,
      notificationMode: i == 7 ? RoomNotificationMode.muted : null,
      unreadCount: i == 1
          ? 3
          : i == 4
          ? 1
          : 0,
    );
  });

  ChatMessage _historyMessage(String roomId, int i) {
    final text = historyText?.call(i);
    return ChatMessage(
      id: '$roomId-$i',
      eventId: '\$preview-$roomId-$i',
      canReply: true,
      canReact: true,
      senderId: i % 3 == 0 ? '@maya:local.preview' : '@leo:local.preview',
      senderName: i % 3 == 0 ? 'Maya' : 'Leo',
      body: text?.body ?? _bodies[i % _bodies.length],
      formattedBody: text?.formattedBody,
      timestamp: _startTime.add(Duration(minutes: i)),
    );
  }

  List<ChatMessage> _messages(String roomId, [String? root]) {
    final loaded = _loaded[roomId] ?? 30;
    final start = (historySize - loaded).clamp(0, historySize);
    final thread = root == null ? null : _data.threads[(roomId, root)];
    final rows = thread == null
        ? [
            for (var i = start; i < historySize; i++)
              _historyMessage(roomId, i),
            ...?_data.outgoing[roomId],
          ]
        : [thread.root, ...thread.replies];
    final messages = rows.map((row) {
      final message = _data.overrides[row.id] ?? row;
      final count = _data.threads[(roomId, message.eventId)]?.replies.length;
      return count == null
          ? message
          : message.copyWith(threadReplyCount: count);
    }).toList();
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
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      _watch(roomId, subscriptionId, null);

  _PreviewThread _thread(String room, String root) => _data.threads.putIfAbsent(
    (room, root),
    () => _PreviewThread(
      _messages(room).firstWhere(
        (message) => message.eventId == root,
        orElse: () => throw const ChatFailure(
          'This thread is outside the preview window.',
        ),
      ),
    ),
  );

  String? _activeThread(String room) =>
      _subscriptions.values.where((s) => s.room == room).lastOrNull?.root;

  Stream<TimelineBatch> _watch(
    String roomId,
    int subscriptionId,
    String? root,
  ) {
    _subscriptions[subscriptionId] = (room: roomId, root: root);
    var sequence = 0;
    late StreamController<TimelineBatch> controller;
    StreamSubscription<String>? subscription;
    void publish() {
      final read = root != null
          ? _data.threads[(roomId, root)]?.readEventId
          : historySize == 0
          ? null
          : '\$preview-$roomId-${historySize - 1}';
      controller.add(
        TimelineBatch(
          subscriptionId: subscriptionId,
          sequence: sequence++,
          messages: _messages(roomId, root),
          readEventId: read,
          fullyReadEventId: read,
        ),
      );
    }

    controller = StreamController<TimelineBatch>(
      onListen: () {
        subscription = _data.updates.stream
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
    String? threadRoot,
    Attachment? attachment,
  }) async {
    final id = 'local-${_data.nextId++}';
    final message = ChatMessage(
      id: id,
      transactionId: id,
      canEdit: true,
      reply: reply,
      threadRootId: threadRoot,
      attachment: attachment,
      senderId: userId,
      senderName: 'You',
      body: body,
      timestamp: DateTime.now(),
      isOwn: true,
      status: SendStatus.pending,
    );
    final outgoing = threadRoot == null
        ? _data.outgoing.putIfAbsent(roomId, () => [])
        : _thread(roomId, threadRoot).replies;
    outgoing.add(message);
    final removed = outgoing.length > (threadRoot == null ? 500 : 499)
        ? outgoing.removeAt(0)
        : null;
    _data.updates.add(roomId);
    // Simulate acknowledgement while preserving the local row identity.
    unawaited(
      Future<void>.delayed(const Duration(milliseconds: 180), () {
        if (_data.updates.isClosed) return;
        final index = outgoing.indexWhere((item) => item.id == message.id);
        if (index < 0) return; // A cancelled local echo must stay cancelled.
        outgoing[index] = outgoing[index].copyWith(
          status: SendStatus.sent,
          eventId: '\$preview-$id',
          canReply: true,
          canRedact: true,
          canReact: true,
        );
        _data.latestActivity[roomId] = message.timestamp;
        _data.roomUpdates.add(null);
        _data.updates.add(roomId);
      }),
    );
    if (removed?.attachment case final _PreviewAttachment file
        when !_data.threads.containsKey((roomId, removed!.eventId))) {
      await file.discard();
    }
  }

  ChatMessage _message(String room, String id) =>
      _messages(
        room,
        _activeThread(room),
      ).where((m) => m.id == id || m.eventId == id).firstOrNull ??
      (throw const ChatFailure('This message is outside the preview window.'));
  void _replace(String room, ChatMessage message) {
    final thread = _data.threads[(room, message.eventId)];
    if (thread != null) thread.root = message;
    final outgoing = message.threadRootId == null
        ? _data.outgoing[room]
        : _data.threads[(room, message.threadRootId)]?.replies;
    final index = outgoing?.indexWhere((m) => m.id == message.id) ?? -1;
    if (index >= 0) {
      outgoing![index] = message;
    } else {
      _data.overrides[message.id] = message;
    }
    _data.updates.add(room);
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
      threadRoot: _activeThread(roomId),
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
    if (target.attachment case final _PreviewAttachment file) {
      await file.discard();
    }
  }

  @override
  Future<void> cancelMessage(String roomId, String transactionId) async {
    final root = _activeThread(roomId);
    final outgoing = root == null
        ? _data.outgoing[roomId]
        : _data.threads[(roomId, root)]?.replies;
    final index =
        outgoing?.indexWhere(
          (message) =>
              message.transactionId == transactionId &&
              message.status != SendStatus.sent,
        ) ??
        -1;
    final removed = index < 0 ? null : outgoing!.removeAt(index);
    _data.updates.add(roomId);
    if (removed?.attachment case final _PreviewAttachment file) {
      await file.discard();
    }
  }

  @override
  Future<void> fetchReplyDetails(String roomId, String messageId) async {}

  @override
  Future<void> retryMessage(String roomId, String transactionId) async {}

  @override
  Future<bool> loadEarlier(int subscriptionId) async {
    final subscription = _subscriptions[subscriptionId];
    if (subscription == null || subscription.root != null) return true;
    final roomId = subscription.room;
    _loaded[roomId] = ((_loaded[roomId] ?? 30) + 50).clamp(0, 500);
    _data.updates.add(roomId);
    return _loaded[roomId]! >= historySize;
  }

  @override
  Future<void> logout() => shutdown();

  @override
  Future<void> shutdown() async {
    _subscriptions.clear();
    if (_ownsData && !_data.updates.isClosed) {
      await _data.updates.close();
      await _data.roomUpdates.close();
      final directory = await _data.mediaDirectory;
      if (directory != null) await directory.delete(recursive: true);
    }
  }
}

/// The interactive offline tour shares one in-memory account between the room
/// and thread panes. Each pane owns its subscription IDs and scrollback.
class ThreadedPreviewBackend extends PreviewBackend
    implements
        MessageForwardingBackend,
        RoomPinsBackend,
        ThreadBackend,
        ConcurrentTimelineBackend,
        ThreadOverviewBackend,
        CachedSearchBackend,
        MediaBackend,
        ThreadMediaBackend,
        MediaTransferBackend {
  ThreadedPreviewBackend() {
    _seedPhotoWalk();
  }
  ThreadedPreviewBackend._view(super.owner) : super._view();

  Iterable<ChatMessage> _roomHistory(String room) => [
    for (var i = 0; i < historySize; i++) _historyMessage(room, i),
    ...?_data.outgoing[room],
    for (final entry in _data.threads.entries)
      if (entry.key.$1 == room) ...entry.value.replies,
  ].map((row) => _data.overrides[row.id] ?? row);

  bool _hasRoom(String id) =>
      _rooms.any((room) => room.id == id && !room.isSpace);

  @override
  Future<void> forwardMessage(
    String room,
    String row,
    String destination,
  ) async {
    if (!_hasRoom(room) || !_hasRoom(destination)) {
      throw const ChatFailure(
        'This conversation is unavailable for forwarding.',
      );
    }
    final message = _message(room, row);
    if (message.eventId == null || message.kind != MessageKind.text) {
      throw const ChatFailure('This message cannot be forwarded.');
    }
    if (message.attachment case final _PreviewAttachment file) {
      await sendAttachmentStream(
        destination,
        file.name,
        file.mime,
        file.size,
        file.file.openRead().map(Uint8List.fromList),
        caption: message.body,
      );
    } else {
      await _enqueue(destination, message.body);
    }
  }

  @override
  Future<bool> canPinMessages(String room) async => _hasRoom(room);

  @override
  Future<List<String>> pinnedMessages(String room) async => [
    ...?_data.pins[room],
  ];

  @override
  Future<String?> messagePreview(String room, String event) async {
    final row = _roomHistory(room)
        .where((row) => row.eventId == event)
        .firstOrNull;
    return row == null ? null : '${row.senderName} · ${row.body}';
  }

  @override
  Future<void> setMessagePin(String room, String event, bool pin) async {
    if (!_hasRoom(room)) throw const ChatFailure('This room is unavailable.');
    if (pin) {
      if (!_roomHistory(room).any((row) => row.eventId == event)) {
        throw const ChatFailure('This message is unavailable in this room.');
      }
      _data.pins.putIfAbsent(room, () => {}).add(event);
    } else {
      _data.pins[room]?.remove(event);
    }
  }

  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) async* {
    final needle = query.trim().toLowerCase();
    final matches = <CachedMessageMatch>[];
    var events = 0, searchedRooms = 0;
    for (final room in _rooms) {
      if (room.isSpace || (roomId != null && room.id != roomId)) continue;
      searchedRooms++;
      for (final message in _roomHistory(room.id)) {
        if (message.eventId == null || message.kind != MessageKind.text) {
          continue;
        }
        events++;
        if (needle.isEmpty || !message.body.toLowerCase().contains(needle)) {
          continue;
        }
        matches.add(
          CachedMessageMatch(
            roomId: room.id,
            roomName: room.name,
            eventId: message.eventId!,
            senderId: message.senderId,
            body: message.body,
            timestamp: message.timestamp,
            threadRoot: message.threadRootId,
            authenticity: message.authenticity,
          ),
        );
      }
    }
    matches.sort((a, b) {
      final time = a.timestamp.compareTo(b.timestamp);
      final order = time == 0 ? a.eventId.compareTo(b.eventId) : time;
      return oldestFirst ? order : -order;
    });
    yield CachedSearchSnapshot(
      results: matches,
      scannedEvents: events,
      scannedRooms: searchedRooms,
      complete: true,
      limited: false,
    );
  }

  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) => sendAttachmentStream(
    roomId,
    name,
    mime,
    bytes.length,
    Stream.value(bytes),
    caption: caption,
  );

  @override
  Future<void> sendThreadAttachment(
    String roomId,
    String rootEventId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) => sendAttachmentStream(
    roomId,
    name,
    mime,
    bytes.length,
    Stream.value(bytes),
    threadRoot: rootEventId,
    caption: caption,
  );

  @override
  Future<void> sendAttachmentStream(
    String roomId,
    String name,
    String mime,
    int size,
    Stream<Uint8List> chunks, {
    String? threadRoot,
    String? caption,
  }) async {
    if (_data.updates.isClosed) {
      throw const ChatFailure('The preview is closed.');
    }
    final directory = await _data.openMediaDirectory();
    final revision = 'media-${_data.nextFile++}';
    final media = _PreviewAttachment(
      File.fromUri(directory.uri.resolve(revision)),
      name: name,
      mime: mime,
      size: size,
      contentRevision: revision,
    );
    try {
      final sink = media.file.openWrite();
      try {
        await sink.addStream(chunks);
      } finally {
        await sink.close();
      }
      if (await media.file.length() != size) {
        throw const ChatFailure('The selected file changed. Select it again.');
      }
      if (_data.updates.isClosed) {
        throw const ChatFailure('The preview is closed.');
      }
      await _enqueue(
        roomId,
        caption ?? name,
        threadRoot: threadRoot,
        attachment: media,
      );
    } catch (_) {
      await media.discard();
      rethrow;
    }
  }

  _PreviewAttachment _media(String roomId, String messageId) {
    // An image viewer can download from the account while its thread pane
    // owns a different timeline subscription.
    final messages = (_data.outgoing[roomId] ?? const <ChatMessage>[])
        .followedBy(
          _data.threads.entries
              .where((entry) => entry.key.$1 == roomId)
              .expand(
                (entry) => [entry.value.root].followedBy(entry.value.replies),
              ),
        );
    for (final message in messages) {
      if ((message.id == messageId || message.eventId == messageId) &&
          message.kind != MessageKind.redacted) {
        if (message.attachment case final _PreviewAttachment file) return file;
      }
    }
    throw const ChatFailure('This preview attachment is unavailable.');
  }

  @override
  Future<Uint8List> downloadAttachment(String roomId, String messageId) async =>
      _media(roomId, messageId).file.readAsBytes();

  @override
  Stream<Uint8List> downloadAttachmentStream(
    String roomId,
    String messageId,
    String contentRevision,
  ) async* {
    final media = _media(roomId, messageId);
    if (media.contentRevision != contentRevision) {
      throw const ChatFailure('The attachment changed.');
    }
    yield* media.file.openRead().map(Uint8List.fromList);
  }

  @override
  List<ChatRoom> get _rooms => [
    ...super._rooms,
    const ChatRoom(
      id: '!preview-creative:local.preview',
      name: 'Creative studio',
      isSpace: true,
      spaceChildren: ['!preview-1:local.preview', '!preview-6:local.preview'],
    ),
    const ChatRoom(
      id: '!preview-social:local.preview',
      name: 'Community',
      isSpace: true,
      spaceChildren: [
        '!preview-0:local.preview',
        '!preview-2:local.preview',
        '!preview-4:local.preview',
        '!preview-5:local.preview',
      ],
    ),
  ];

  void _seedPhotoWalk() {
    const general = '!preview-0:local.preview';
    final root = _historyMessage(
      general,
      historySize - 1,
    ).copyWith(body: 'Saturday photo walk — where should we meet?');
    _data.overrides[root.id] = root;
    _data.pins[general] = {root.eventId!};
    final thread = _PreviewThread(root);
    _data.threads[(general, root.eventId!)] = thread;
    for (final (name, body) in const [
      ('Maya', 'Meet at the west entrance to the park?'),
      ('Leo', 'Ten works for me. I’ll bring my camera.'),
      ('Maya', 'See you there! The river path should have great light.'),
    ]) {
      final index = thread.replies.length + 1;
      final event = '\$preview-walk-$index';
      thread.replies.add(
        ChatMessage(
          id: event,
          eventId: event,
          threadRootId: root.eventId,
          senderId: '@${name.toLowerCase()}:local.preview',
          senderName: name,
          body: body,
          timestamp: root.timestamp.add(Duration(minutes: index)),
          canReply: true,
          canReact: true,
        ),
      );
    }
    thread.readEventId = thread.replies.last.eventId;
    _data.latestActivity[general] = thread.replies.last.timestamp;
  }

  @override
  Future<ChatBackend> createTimelineView() async =>
      ThreadedPreviewBackend._view(this);

  @override
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String rootEventId, {
    String? eventId,
  }) {
    _thread(roomId, rootEventId);
    return _watch(roomId, subscriptionId, rootEventId);
  }

  @override
  Future<void> sendThreadText(String roomId, String rootEventId, String body) =>
      _enqueue(roomId, body, threadRoot: rootEventId);

  @override
  Future<void> markThreadRead(
    String roomId,
    String rootEventId,
    String eventId,
    bool public,
  ) async {
    _thread(roomId, rootEventId).readEventId = eventId;
  }

  @override
  Future<ThreadOverviewPage> listThreads(String roomId, {String? from}) async {
    if (from != null) return const ThreadOverviewPage([]);
    final entries = <ThreadOverviewEntry>[];
    for (final entry in _data.threads.entries) {
      final thread = entry.value;
      if (entry.key.$1 != roomId || thread.replies.isEmpty) continue;
      final latest = thread.replies.where((m) => m.eventId != null).lastOrNull;
      entries.add(
        ThreadOverviewEntry(
          root: ThreadMessagePreview.fromMessage(thread.root),
          replyCount: thread.replies.length,
          latest: latest == null
              ? null
              : ThreadMessagePreview.fromMessage(latest),
        ),
      );
    }
    return ThreadOverviewPage(entries);
  }
}
