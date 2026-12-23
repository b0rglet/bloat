import 'package:flutter/foundation.dart';

import 'thread_backend.dart';

enum ConnectionStatus { connecting, online, reconnecting, expired, stopped }

enum SendStatus { pending, sent, failed }

enum RoomNotificationMode { allMessages, mentionsAndKeywords, muted }

enum MessageAuthenticity {
  unknown,
  verified,
  sentInClear,
  authenticityNotGuaranteed,
  unknownDevice,
  unsignedDevice,
  unverifiedIdentity,
  verificationViolation,
  mismatchedSender,
}

extension MessageAuthenticityPresentation on MessageAuthenticity {
  String? get warning => switch (this) {
    // The SDK records a never-verified identity separately from a changed one.
    MessageAuthenticity.unknown ||
    MessageAuthenticity.verified ||
    MessageAuthenticity.unverifiedIdentity => null,
    MessageAuthenticity.sentInClear =>
      'Unencrypted message in an encrypted conversation',
    MessageAuthenticity.authenticityNotGuaranteed =>
      'Message authenticity cannot be confirmed',
    MessageAuthenticity.unknownDevice =>
      'Message sent by an unknown or deleted device',
    MessageAuthenticity.unsignedDevice =>
      'Sending device is not verified by its owner',
    MessageAuthenticity.verificationViolation =>
      'Previously verified sender identity has changed',
    MessageAuthenticity.mismatchedSender =>
      'Message sender does not match its encryption identity',
  };
}

enum MessageKind {
  text,
  missingKeys,
  redacted,
  unsupported,
  poll,
  sticker,
  membership,
}

typedef SearchResultTarget = ({
  String roomId,
  String eventId,
  String? threadRoot,
});

/// A deliberate local reveal. Identity allows repeating the same request.
class MessageRevealRequest {
  const MessageRevealRequest(this.eventId);
  final String eventId;
}

class NotificationRevealRequest extends MessageRevealRequest {
  const NotificationRevealRequest(super.eventId, {this.preview});
  final String? preview;
}

typedef UnreadThread = ({
  String root,
  int unread,
  int notifications,
  int mentions,
});

/// Every unread thread in a room, including any beyond the bounded list.
typedef UnreadThreadTotals = ({int threads, int notifications, int mentions});

@immutable
class ChatRoom {
  const ChatRoom({
    required this.id,
    required this.name,
    this.topic = '',
    this.encrypted = false,
    this.unreadCount = 0,
    this.notificationCount = 0,
    this.mentionCount = 0,
    this.unreadThreads = const [],
    this.markedUnread = false,
    this.latestEventId,
    this.latestActivityMs,
    this.avatar,
    this.readEventId,
    this.fullyReadEventId,
    this.isSpace = false,
    this.spaceChildren = const [],
    this.notificationMode,
    this.favourite = false,
    this.unreadThreadTotals,
  });

  final String id;
  final String name;
  final String topic;
  final bool encrypted;
  final bool isSpace;
  final List<String> spaceChildren;
  final int unreadCount, notificationCount, mentionCount;

  /// A bounded list; [unreadThreadTotals] counts every unread thread.
  final List<UnreadThread> unreadThreads;

  /// `null` when [unreadThreads] lists every unread thread.
  final UnreadThreadTotals? unreadThreadTotals;
  int get unreadThreadCount =>
      unreadThreadTotals?.threads ?? unreadThreads.length;
  int get threadNotificationCount =>
      unreadThreadTotals?.notifications ??
      unreadThreads.fold(0, (sum, thread) => sum + thread.notifications);
  int get threadMentionCount =>
      unreadThreadTotals?.mentions ??
      unreadThreads.fold(0, (sum, thread) => sum + thread.mentions);
  final bool markedUnread;
  final String? latestEventId, readEventId, fullyReadEventId;
  final int? latestActivityMs;
  final String? avatar;
  final RoomNotificationMode? notificationMode;
  final bool favourite;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ChatRoom &&
          id == other.id &&
          name == other.name &&
          topic == other.topic &&
          encrypted == other.encrypted &&
          isSpace == other.isSpace &&
          unreadCount == other.unreadCount &&
          notificationCount == other.notificationCount &&
          mentionCount == other.mentionCount &&
          listEquals(unreadThreads, other.unreadThreads) &&
          unreadThreadTotals == other.unreadThreadTotals &&
          markedUnread == other.markedUnread &&
          latestEventId == other.latestEventId &&
          latestActivityMs == other.latestActivityMs &&
          readEventId == other.readEventId &&
          fullyReadEventId == other.fullyReadEventId &&
          avatar == other.avatar &&
          notificationMode == other.notificationMode &&
          favourite == other.favourite &&
          listEquals(spaceChildren, other.spaceChildren);

  @override
  int get hashCode => Object.hash(
    id,
    name,
    topic,
    encrypted,
    isSpace,
    unreadCount,
    notificationCount,
    mentionCount,
    markedUnread,
    latestEventId,
    latestActivityMs,
    readEventId,
    fullyReadEventId,
    avatar,
    notificationMode,
    favourite,
    Object.hashAll(spaceChildren),
    Object.hashAll(unreadThreads),
    unreadThreadTotals,
  );

  ChatRoom withReadCounts({
    required int unread,
    required int notifications,
    required int mentions,
    required bool reminder,
  }) => ChatRoom(
    id: id,
    name: name,
    topic: topic,
    encrypted: encrypted,
    unreadCount: unread,
    notificationCount: notifications,
    mentionCount: mentions,
    unreadThreads: unreadThreads,
    unreadThreadTotals: unreadThreadTotals,
    markedUnread: reminder,
    latestEventId: latestEventId,
    latestActivityMs: latestActivityMs,
    avatar: avatar,
    readEventId: readEventId,
    fullyReadEventId: fullyReadEventId,
    isSpace: isSpace,
    spaceChildren: spaceChildren,
    notificationMode: notificationMode,
    favourite: favourite,
  );
}

class ReplyPreview {
  const ReplyPreview({
    this.image,
    this.authenticity = MessageAuthenticity.unknown,
    required this.eventId,
    required this.senderId,
    required this.senderName,
    required this.body,
    required this.unavailable,
    this.emote = false,
  });
  final MessageAuthenticity authenticity;
  final String eventId, senderId, senderName, body;
  final bool unavailable;
  final Attachment? image;

  /// The quoted message is an action, as written with /me.
  final bool emote;
}

class MessageReaction {
  const MessageReaction({
    required this.key,
    required this.count,
    this.senders = const [],
    this.selected = false,
    this.pending = false,
    this.failed = false,
  });
  final String key;
  final int count;
  final List<String> senders;
  final bool selected, pending, failed;
}

typedef WaitingSend = ({
  String transactionId,
  String kind,
  int? createdAtMs,
  String preview,
});

class PendingChange {
  const PendingChange({
    required this.transactionId,
    required this.kind,
    required this.failed,
    required this.canRetry,
    this.reason,
    this.createdAtMs,
    this.reviewToken,
    this.waitingOffset = 0,
    this.waitingCount = 0,
    this.waiting = const [],
  });
  final String? reason;
  final int? createdAtMs;
  final String? reviewToken;
  final int waitingOffset, waitingCount;
  final List<WaitingSend> waiting;
  final String transactionId, kind;
  final bool failed, canRetry;
}

@immutable
class PollAnswer {
  const PollAnswer({
    required this.id,
    required this.text,
    required this.votes,
    required this.selected,
  });
  final String id, text;
  final int votes;
  final bool selected;
}

@immutable
class ChatPoll {
  const ChatPoll({
    required this.question,
    required this.answers,
    required this.maxSelections,
    required this.totalVoters,
    required this.closed,
    required this.resultsVisible,
    required this.canVote,
    required this.canEnd,
    this.edited = false,
  });
  final String question;
  final List<PollAnswer> answers;
  final int maxSelections, totalVoters;
  final bool closed, resultsVisible, canVote, canEnd, edited;
}

typedef MessageReader = ({String userId, DateTime? timestamp});

String concealedPreview(String body, String? formattedBody) =>
    formattedBody?.toLowerCase().contains('data-mx-spoiler') == true
    ? 'Spoiler'
    : body;

@immutable
class ChatMessage {
  const ChatMessage({
    this.poll,
    this.authenticity = MessageAuthenticity.unknown,
    required this.id,
    required this.senderId,
    required this.senderName,
    required this.body,
    this.formattedBody,
    required this.timestamp,
    this.timestampKnown = true,
    this.isOwn = false,
    this.status = SendStatus.sent,
    this.kind = MessageKind.text,
    this.transactionId,
    this.eventId,
    this.readers = const [],
    this.readerCount,
    this.senderAvatar,
    this.highlighted = false,
    this.notifiable = true,
    this.edited = false,
    this.reply,
    this.reactions = const [],
    this.canReply = false,
    this.canEdit = false,
    this.canRedact = false,
    this.canReact = false,
    this.pendingChanges = const [],
    this.editStatus,
    this.redactionStatus,
    this.attachment,
    this.threadRootId,
    this.threadReplyCount = 0,
    this.emote = false,
    this.deletedBody,
    this.deletedFormattedBody,
  });

  final ChatPoll? poll;

  /// An action, as written with /me or /slap: shown as the sender doing it.
  final bool emote;

  /// What a removed message said, kept on this device while Show deleted
  /// messages is on: plain text and optional HTML.
  final String? deletedBody, deletedFormattedBody;
  final MessageAuthenticity authenticity;
  final String id;
  final String? threadRootId;
  final int threadReplyCount;
  final String senderId;
  final String senderName;
  final String body;
  final String? formattedBody;
  String get previewBody => concealedPreview(body, formattedBody);
  final DateTime timestamp;
  final bool timestampKnown;
  final bool isOwn;
  final SendStatus status;
  final MessageKind kind;
  final String? transactionId;
  final String? eventId;

  /// A bounded list; [readerTotal] counts everyone who read this far.
  final List<MessageReader> readers;

  /// `null` when [readers] lists everyone.
  final int? readerCount;
  int get readerTotal => readerCount ?? readers.length;
  final String? senderAvatar;
  final bool highlighted, notifiable;
  final bool edited, canReply, canEdit, canRedact, canReact;
  final ReplyPreview? reply;
  final List<MessageReaction> reactions;
  final List<PendingChange> pendingChanges;
  final SendStatus? editStatus, redactionStatus;
  final Attachment? attachment;

  ChatMessage withStatus(SendStatus value) => copyWith(status: value);

  ChatMessage copyWith({
    String? id,
    String? body,
    SendStatus? status,
    MessageKind? kind,
    String? eventId,
    bool? edited,
    ReplyPreview? reply,
    List<MessageReaction>? reactions,
    bool? canReply,
    bool? canEdit,
    bool? canRedact,
    bool? canReact,
    int? threadReplyCount,
    List<PendingChange>? pendingChanges,
    SendStatus? editStatus,
    SendStatus? redactionStatus,
    bool clearReply = false,
    ChatPoll? poll,
  }) => ChatMessage(
    poll: kind != null && kind != MessageKind.poll ? null : poll ?? this.poll,
    authenticity: authenticity,
    timestampKnown: timestampKnown,
    id: id ?? this.id,
    senderId: senderId,
    senderName: senderName,
    body: body ?? this.body,
    formattedBody: body == null && (kind == null || kind == MessageKind.text)
        ? formattedBody
        : null,
    timestamp: timestamp,
    isOwn: isOwn,
    status: status ?? this.status,
    kind: kind ?? this.kind,
    transactionId: transactionId,
    eventId: eventId ?? this.eventId,
    readers: readers,
    readerCount: readerCount,
    senderAvatar: senderAvatar,
    highlighted: highlighted,
    notifiable: notifiable,
    edited: edited ?? this.edited,
    reply: clearReply ? null : reply ?? this.reply,
    reactions: reactions ?? this.reactions,
    canReply: canReply ?? this.canReply,
    canEdit: canEdit ?? this.canEdit,
    canRedact: canRedact ?? this.canRedact,
    canReact: canReact ?? this.canReact,
    pendingChanges: pendingChanges ?? this.pendingChanges,
    editStatus: editStatus ?? this.editStatus,
    redactionStatus: redactionStatus ?? this.redactionStatus,
    attachment: kind == MessageKind.redacted ? null : attachment,
    threadRootId: threadRootId,
    threadReplyCount: threadReplyCount ?? this.threadReplyCount,
    // A removed or replaced action is no longer one.
    emote: emote && (kind == null || kind == MessageKind.text),
    deletedBody: kind == null ? deletedBody : null,
    deletedFormattedBody: kind == null ? deletedFormattedBody : null,
  );
}

@immutable
class RoomListUpdate {
  /// An unreadable queue leaves the last known indicators in place.
  final Map<String, PendingChange>? sendIssues;
  const RoomListUpdate({
    this.sendIssues = const {},
    required this.rooms,
    required this.status,
    this.invitations = const [],
    this.actionRevision = 0,
    this.sequence,
  });

  final List<ChatRoom> rooms;
  final ConnectionStatus status;
  final List<RoomInvitation> invitations;
  final int actionRevision;
  final int? sequence;
}

@immutable
class RoomInvitation {
  const RoomInvitation({
    required this.id,
    required this.name,
    required this.inviterId,
    required this.inviterName,
    this.encrypted = false,
    this.isDirect = false,
  });
  final String id, name, inviterId, inviterName;
  final bool encrypted, isDirect;

  @override
  bool operator ==(Object other) =>
      other is RoomInvitation &&
      id == other.id &&
      name == other.name &&
      inviterId == other.inviterId &&
      inviterName == other.inviterName &&
      encrypted == other.encrypted &&
      isDirect == other.isDirect;

  @override
  int get hashCode =>
      Object.hash(id, name, inviterId, inviterName, encrypted, isDirect);
}

@immutable
class TimelineBatch {
  const TimelineBatch({
    required this.subscriptionId,
    required this.sequence,
    required this.messages,
    this.membershipChanges = const [],
    this.readEventId,
    this.fullyReadEventId,
    this.readStartKnown = false,
  });

  final int subscriptionId;
  final int sequence;
  final List<ChatMessage> messages;
  final List<({int messageIndex, ChatMessage notice})> membershipChanges;
  final String? readEventId, fullyReadEventId;
  final bool readStartKnown;

  /// Merge before removing thread replies, since indices count the entire
  /// SDK message window. Multiple notices can share the same position.
  Iterable<ChatMessage> get withMembership sync* {
    var start = 0;
    for (final change in membershipChanges) {
      yield* messages.getRange(start, change.messageIndex);
      yield change.notice;
      start = change.messageIndex;
    }
    yield* messages.skip(start);
  }
}

@immutable
class TimelineState {
  const TimelineState({
    this.room,
    this.messages = const [],
    this.messagesWithMembership,
    this.loading = false,
    this.loadingEarlier = false,
    this.loadingNewer = false,
    this.canLoadEarlier = true,
    this.canLoadNewer = false,
    this.preservePosition = false,
    this.awaitingHistory = false,
    this.focusEventId,
    this.threadRootId,
    this.navigationId = 0,
    this.error,
    this.readEventId,
    this.fullyReadEventId,
    this.readStartKnown = false,
  });

  final ChatRoom? room;
  final List<ChatMessage> messages;

  /// Optional display rows. Reads, actions and paging use [messages] only.
  final List<ChatMessage>? messagesWithMembership;
  final bool loading,
      loadingEarlier,
      loadingNewer,
      canLoadEarlier,
      canLoadNewer;
  final String? error, focusEventId, readEventId, fullyReadEventId;
  final int navigationId;
  final bool readStartKnown;
  final String? threadRootId;
  bool get isThread => threadRootId != null;
  final bool preservePosition, awaitingHistory;
  bool get isReadContext => isHistorical || isThread;
  String get draftKey => conversationKey(room?.id ?? '', threadRootId);
  bool get isHistorical => focusEventId != null;

  TimelineState copyWith({
    ChatRoom? room,
    List<ChatMessage>? messages,
    bool? loading,
    bool? loadingEarlier,
    bool? loadingNewer,
    bool? awaitingHistory,
    bool? canLoadEarlier,
    bool? canLoadNewer,
    String? error,
  }) => TimelineState(
    room: room ?? this.room,
    messages: messages ?? this.messages,
    messagesWithMembership: messages == null ? messagesWithMembership : null,
    loading: loading ?? this.loading,
    loadingEarlier: loadingEarlier ?? this.loadingEarlier,
    loadingNewer: loadingNewer ?? this.loadingNewer,
    canLoadEarlier: canLoadEarlier ?? this.canLoadEarlier,
    canLoadNewer: canLoadNewer ?? this.canLoadNewer,
    preservePosition: preservePosition,
    awaitingHistory: awaitingHistory ?? this.awaitingHistory,
    focusEventId: focusEventId,
    threadRootId: threadRootId,
    navigationId: navigationId,
    error: error,
    readEventId: readEventId,
    fullyReadEventId: fullyReadEventId,
    readStartKnown: readStartKnown,
  );
  TimelineState withRoom(ChatRoom value) => copyWith(room: value, error: error);
}

enum ChatFailureKind {
  unknown,
  invalidInput,
  authentication,
  storage,
  network,
  sessionExpired,
  roomUnavailable,
  closed,
}

class ChatFailure implements Exception {
  const ChatFailure(
    this.message, {
    this.kind = ChatFailureKind.unknown,
    this.retryable = false,
  });
  final String message;
  final ChatFailureKind kind;
  final bool retryable;

  @override
  String toString() => message;
}

class Attachment {
  const Attachment({
    required this.name,
    required this.mime,
    required this.size,
    required this.image,
    required this.encrypted,
    this.transferred = 0,
    this.total = 0,
    this.contentRevision = '',
  });
  final String name, mime, contentRevision;
  final int size, transferred, total;
  final bool image, encrypted;
}

/// Matrix permits timestamps beyond Dart's DateTime range. One hostile event
/// must not abort a whole snapshot. Identity/order remain SDK-owned.
bool isKnownMatrixTimestamp(int value) =>
    value >= -8640000000000000 && value <= 8640000000000000;
DateTime matrixTimestamp(int value) => DateTime.fromMillisecondsSinceEpoch(
  isKnownMatrixTimestamp(value) ? value : 0,
);
