// Package-owned values; no binding or SDK handles cross this API.

enum CoreErrorKind {
  invalidInput,
  authentication,
  storage,
  network,
  sessionExpired,
  roomUnavailable,
  closed,
}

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

enum MessageKind { text, missingKeys, redacted, unsupported, poll, sticker }

/// One sticker from an image pack. [url] is a plain `mxc://` URI used only to
/// request its preview from the native core.
class StickerItem {
  const StickerItem({
    required this.shortcode,
    required this.body,
    required this.url,
  });
  final String shortcode, body, url;
}

/// A sticker pack available in a room. [id] is opaque.
class StickerPack {
  const StickerPack({
    required this.id,
    required this.name,
    required this.stickers,
  });
  final String id, name;
  final List<StickerItem> stickers;
}

/// Packs offered in a room, plus reasons any source could not be read.
class StickerCatalog {
  const StickerCatalog({required this.packs, required this.notices});
  final List<StickerPack> packs;
  final List<String> notices;
}

enum MessageStatus { pending, sent, failed }

enum SearchIndexStatus { ready, indexing, retrying }

enum SyncStatus { connecting, online, reconnecting, sessionExpired, stopped }

class AccountSecurity {
  const AccountSecurity({
    required this.deviceId,
    required this.verified,
    required this.recovery,
    required this.backup,
    required this.hasIdentity,
    this.canInitialize = false,
  });
  final String deviceId;
  final bool verified;
  final String recovery;
  final String backup;
  final bool hasIdentity;
  final bool canInitialize;
}

class CoreError implements Exception {
  const CoreError({
    required this.kind,
    required this.message,
    required this.retryable,
  });
  final CoreErrorKind kind;
  final String message;
  final bool retryable;
  @override
  String toString() => message;
}

class IncomingNotification {
  const IncomingNotification({
    this.authenticity = MessageAuthenticity.unknown,
    required this.roomId,
    required this.eventId,
    required this.roomName,
    required this.senderId,
    required this.senderName,
    this.body,
    required this.timestampMs,
    required this.noisy,
    required this.highlighted,
    this.threadRootId,
  });
  final MessageAuthenticity authenticity;
  final String roomId;
  final String eventId;
  final String roomName;
  final String senderId;
  final String senderName;
  final String? body;
  final int timestampMs;
  final bool noisy;
  final bool highlighted;

  /// The validated thread relation, available even when [body] cannot decrypt.
  /// Null identifies the main conversation.
  final String? threadRootId;
}

class RoomChange {
  const RoomChange({required this.revision, this.room});
  final int revision;
  final RoomSummary? room;
}

class RoomInvitation {
  const RoomInvitation({
    required this.id,
    required this.name,
    required this.inviterId,
    required this.inviterName,
    required this.encrypted,
    required this.isDirect,
  });
  final String id;
  final String name;
  final String inviterId;
  final String inviterName;
  final bool encrypted;
  final bool isDirect;
}

enum RoomNotificationMode { allMessages, mentionsAndKeywords, muted }

typedef UnreadThread = ({
  String root,
  int unread,
  int notifications,
  int mentions,
});

/// Every unread thread in a room, including any beyond the bounded
/// [RoomSummary.unreadThreads] list.
typedef UnreadThreadTotals = ({int threads, int notifications, int mentions});

class RoomSummary {
  const RoomSummary({
    required this.id,
    required this.name,
    required this.topic,
    required this.encrypted,
    required this.unreadCount,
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
  final int unreadCount;
  final int notificationCount, mentionCount;
  final List<UnreadThread> unreadThreads;

  /// `null` when [unreadThreads] lists every unread thread.
  final UnreadThreadTotals? unreadThreadTotals;
  final bool markedUnread;
  final String? latestEventId, readEventId, fullyReadEventId;
  final int? latestActivityMs;
  final String? avatar;
  final RoomNotificationMode? notificationMode;
  final bool favourite;
}

class QueuedSend {
  const QueuedSend({
    required this.transactionId,
    required this.kind,
    required this.createdAtMs,
    required this.preview,
  });
  final String transactionId, kind, preview;
  final int? createdAtMs;
}

enum SendRecoveryAction { retry, discard, cancelWaiting }

class RoomSendIssue {
  const RoomSendIssue({
    required this.roomId,
    required this.transactionId,
    required this.kind,
    required this.createdAtMs,
    required this.reason,
    required this.canRetry,
    required this.retrying,
    required this.reviewToken,
    required this.waitingOffset,
    required this.waitingCount,
    required this.waiting,
  });
  final String roomId, transactionId, kind, reason;
  final int? createdAtMs;
  final bool canRetry, retrying;
  bool get failed => !retrying;
  final String? reviewToken;
  final int waitingOffset, waitingCount;
  final List<QueuedSend> waiting;
}

class RoomUpdate {
  /// Null when the queue could not be read. An empty list clears all issues.
  final List<RoomSendIssue>? sendIssues;
  const RoomUpdate({
    this.sendIssues = const [],
    required this.sequence,
    required this.status,
    required this.rooms,
    required this.invitations,
    required this.actionRevision,
  });
  final int sequence;
  final SyncStatus status;
  final List<RoomSummary> rooms;
  final List<RoomInvitation> invitations;
  final int actionRevision;
}

class SessionRecord {
  const SessionRecord({
    required this.homeserver,
    required this.userId,
    required this.deviceId,
    required this.sessionJson,
  });
  final String homeserver;
  final String userId;
  final String deviceId;
  final String sessionJson;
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

class ReactionParticipant {
  const ReactionParticipant({required this.key, required this.senderId});
  final String key, senderId;
}

class ReactionDetailsPage {
  const ReactionDetailsPage({
    required this.participants,
    required this.total,
    this.nextCursor,
  });
  final List<ReactionParticipant> participants;
  final int total;
  final String? nextCursor;
}

class AccountDevicePage {
  const AccountDevicePage({
    required this.devices,
    required this.total,
    this.nextCursor,
  });
  final List<AccountDevice> devices;
  final int total;
  final String? nextCursor;
}

class PendingChange {
  const PendingChange({
    required this.transactionId,
    required this.kind,
    required this.failed,
    required this.canRetry,
  });
  final String transactionId, kind;
  final bool failed, canRetry;
}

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

class Poll {
  const Poll({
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

typedef MessageReader = ({String userId, int? timestampMs});
typedef MemberProfile = ({String name, String? avatarKey});

class TimelineMessage {
  const TimelineMessage({
    this.poll,
    this.authenticity = MessageAuthenticity.unknown,
    required this.id,
    this.eventId,
    this.transactionId,
    required this.senderId,
    required this.senderName,
    required this.body,
    this.formattedBody,
    required this.timestampMs,
    required this.isOwn,
    required this.status,
    required this.kind,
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
  final Poll? poll;

  /// An action, as written with /me or /slap.
  final bool emote;

  /// What a removed message showed, kept on this device while the user asks
  /// to see deleted messages: plain text and optional HTML.
  final String? deletedBody, deletedFormattedBody;
  final MessageAuthenticity authenticity;
  final String id;
  final String? threadRootId;
  final int threadReplyCount;
  final String? eventId;
  final String? transactionId;
  final String senderId;
  final String senderName;
  final String body;
  final String? formattedBody;
  final int timestampMs;
  final bool isOwn;
  final MessageStatus status;
  final MessageKind kind;
  final List<MessageReader> readers;

  /// Everyone who read up to this message, including any beyond the bounded
  /// [readers] list; `null` when [readers] lists them all.
  final int? readerCount;
  final String? senderAvatar;
  final bool highlighted, notifiable;
  final bool edited, canReply, canEdit, canRedact, canReact;
  final ReplyPreview? reply;
  final List<MessageReaction> reactions;
  final List<PendingChange> pendingChanges;
  final MessageStatus? editStatus, redactionStatus;
  final Attachment? attachment;
}

class RoomMediaItem {
  const RoomMediaItem({
    this.authenticity = MessageAuthenticity.unknown,
    required this.eventId,
    required this.senderId,
    required this.senderName,
    required this.timestampMs,
    required this.attachment,
    this.threadRoot,
  });
  final MessageAuthenticity authenticity;
  final String eventId, senderId, senderName;
  final int timestampMs;
  final Attachment attachment;
  final String? threadRoot;
}

class RoomMediaPage {
  const RoomMediaPage({
    required this.items,
    this.nextBatch,
    required this.scanned,
    required this.missingKeys,
    this.skippedItems = 0,
  });
  final List<RoomMediaItem> items;
  final String? nextBatch;
  final int scanned, missingKeys, skippedItems;
}

/// A join or voluntary departure, ordered by the SDK alongside messages.
class TimelineMembership {
  const TimelineMembership({
    required this.messageIndex,
    required this.id,
    required this.userId,
    required this.name,
    required this.timestampMs,
    required this.joined,
  });

  /// Number of messages preceding this change in the same update.
  final int messageIndex;
  final String id, userId, name;
  final int timestampMs;
  final bool joined;
}

class TimelineUpdate {
  const TimelineUpdate({
    required this.subscriptionId,
    required this.sequence,
    required this.messages,
    this.readEventId,
    this.fullyReadEventId,
    this.readStartKnown = false,
    this.membershipChanges = const [],
  });
  final int subscriptionId;
  final int sequence;
  final List<TimelineMessage> messages;
  final String? readEventId, fullyReadEventId;
  final bool readStartKnown;
  final List<TimelineMembership> membershipChanges;
}

class VerificationUpdate {
  const VerificationUpdate({
    required this.stage,
    required this.deviceId,
    required this.emoji,
    required this.emojiLabels,
    required this.decimals,
  });
  final String stage;
  final String deviceId;
  final List<String> emoji;
  final List<String> emojiLabels;
  final List<int> decimals;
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

class MessageLocation {
  const MessageLocation({required this.roomId, this.eventId});
  final String roomId;
  final String? eventId;
}

class VerificationOffer {
  const VerificationOffer({
    required this.id,
    required this.userId,
    required this.deviceId,
  });
  final String id, userId, deviceId;
}

class MediaStorageUsage {
  const MediaStorageUsage({required this.bytes, required this.known});
  final int bytes;
  final bool known;
}

class AccountDevice {
  const AccountDevice({
    required this.id,
    required this.name,
    required this.current,
    required this.trust,
    this.lastSeenMs,
    this.lastSeenIp,
  });
  final String id, name, trust;
  final bool current;
  final int? lastSeenMs;
  final String? lastSeenIp;
}

class CachedSearchResult {
  const CachedSearchResult({
    this.orderKey = 0,
    this.threadRoot,
    this.authenticity = MessageAuthenticity.unknown,
    required this.roomId,
    required this.roomName,
    required this.eventId,
    required this.senderId,
    required this.body,
    required this.timestampMs,
  });
  final MessageAuthenticity authenticity;
  final int orderKey;
  final String roomId, roomName, eventId, senderId, body;
  final String? threadRoot;
  final int timestampMs;
}

class CachedSearchBatch {
  const CachedSearchBatch({
    required this.results,
    required this.scannedEvents,
    required this.scannedRooms,
    required this.complete,
    required this.limited,
    this.searchId = 0,
    this.page = 0,
    this.pendingEvents = 0,
    this.invalidated = false,
  });
  final List<CachedSearchResult> results;
  final int scannedEvents, scannedRooms;
  final bool complete, limited;
  final int searchId, page, pendingEvents;
  final bool invalidated;
}

class RoomPerson {
  const RoomPerson({
    required this.id,
    required this.name,
    required this.membership,
  });
  final String id, name, membership;
}

class RoomDirectory {
  const RoomDirectory({
    required this.name,
    required this.topic,
    required this.encrypted,
    required this.canInvite,
    required this.canSetName,
    required this.canSetTopic,
    required this.total,
    required this.matched,
    required this.members,
    this.nextCursor,
  });
  final String name, topic;
  final bool encrypted, canInvite, canSetName, canSetTopic;
  final int total, matched;
  final List<RoomPerson> members;
  final String? nextCursor;
}

class ThreadPreview {
  const ThreadPreview({
    this.authenticity = MessageAuthenticity.unknown,
    required this.eventId,
    required this.senderId,
    required this.senderName,
    required this.body,
    required this.timestampMs,
    required this.kind,
  });
  final MessageAuthenticity authenticity;
  final String eventId, senderId, senderName, body;
  final int timestampMs;
  final MessageKind kind;
}

class ThreadReadCounts {
  const ThreadReadCounts({required this.unread, required this.mentions});
  final int unread, mentions;
}

class ThreadSummary {
  const ThreadSummary({
    required this.root,
    required this.latest,
    required this.replyCount,
    this.readCounts,
  });
  final ThreadReadCounts? readCounts;
  final ThreadPreview root;
  final ThreadPreview? latest;
  final int replyCount;
}

class ThreadPage {
  const ThreadPage({required this.items, required this.nextBatch});
  final List<ThreadSummary> items;
  final String? nextBatch;
}

/// Experimental MSC4558 metadata; null names use the thread's original preview.
class ThreadNameState {
  const ThreadNameState({
    this.name,
    this.canRename = false,
    this.pendingName,
    this.sendFailed = false,
    this.error,
  });
  final String? name, pendingName, error;
  final bool canRename, sendFailed;
}

/// One version of an edited message, oldest first: the original, then each
/// edit by its sender.
class MessageVersion {
  const MessageVersion({
    required this.body,
    this.formattedBody,
    required this.timestampMs,
  });
  final String body;
  final String? formattedBody;
  final int timestampMs;
}
