import 'dart:convert';
import 'dart:typed_data';

import '../models.dart';

const nativeAbiVersion = 50;

void validateNativeAbi({
  required int libraryVersion,
  required int dartApiMajor,
}) {
  if (dartApiMajor != 2 || libraryVersion != nativeAbiVersion) {
    throw StateError('Unsupported Matrix native ABI.');
  }
}

WireReader readNativeFrame(Uint8List? bytes) {
  if (bytes == null || bytes.isEmpty || bytes[0] != nativeAbiVersion) {
    throw const FormatException('Invalid native frame.');
  }
  return WireReader(Uint8List.sublistView(bytes, 1));
}

class WireReader {
  WireReader(this.bytes) : data = ByteData.sublistView(bytes);
  final Uint8List bytes;
  final ByteData data;
  int offset = 0;
  int u32() {
    final v = data.getUint32(offset, Endian.little);
    offset += 4;
    return v;
  }

  int u64() {
    final v = data.getUint64(offset, Endian.little);
    offset += 8;
    return v;
  }

  int i64() {
    final v = data.getInt64(offset, Endian.little);
    offset += 8;
    return v;
  }

  int u16() {
    final v = data.getUint16(offset, Endian.little);
    offset += 2;
    return v;
  }

  bool boolean() {
    final v = u32();
    if (v > 1) throw const FormatException('Invalid boolean.');
    return v == 1;
  }

  Uint8List payload() {
    final length = u32();
    if (length > 16 * 1024 * 1024 || offset + length > bytes.length) {
      throw const FormatException('Invalid media payload length.');
    }
    final value = Uint8List.fromList(
      Uint8List.sublistView(bytes, offset, offset + length),
    );
    offset += length;
    return value;
  }

  String string() {
    final n = u32();
    final end = offset + n;
    if (end > bytes.length) throw const FormatException('Truncated string.');
    final s = utf8.decode(Uint8List.sublistView(bytes, offset, end));
    offset = end;
    return s;
  }

  T? optional<T>(T Function() read) {
    final tag = u32();
    if (tag > 1) throw const FormatException('Invalid optional.');
    return tag == 0 ? null : read();
  }

  List<T> list<T>(T Function() read) {
    final n = u32();
    if (n > 100000) throw const FormatException('Too many elements.');
    return List.unmodifiable(List.generate(n, (_) => read()));
  }

  void finish() {
    if (offset != bytes.length) {
      throw const FormatException('Unexpected trailing data.');
    }
  }
}

class WireWriter {
  final bytes = BytesBuilder(copy: false);
  void u64(int v) {
    if (v < 0) {
      throw ArgumentError.value(v, 'v', 'Expected a nonnegative integer');
    }
    final b = ByteData(8)..setUint64(0, v, Endian.little);
    bytes.add(b.buffer.asUint8List());
  }

  void u32(int v) {
    final b = ByteData(4)..setUint32(0, v, Endian.little);
    bytes.add(b.buffer.asUint8List());
  }

  void boolean(bool v) => u32(v ? 1 : 0);
  void string(String v) {
    final b = utf8.encode(v);
    u32(b.length);
    bytes.add(b);
  }

  void payload(Uint8List value) {
    if (value.length > 16 * 1024 * 1024) {
      throw ArgumentError('Attachment exceeds 16 MiB.');
    }
    u32(value.length);
    bytes.add(value);
  }

  void optionalString(String? v) {
    u32(v == null ? 0 : 1);
    if (v != null) string(v);
  }

  Uint8List finish() => bytes.takeBytes();
}

AccountSecurity readAccountSecurity(WireReader r) => AccountSecurity(
  deviceId: r.string(),
  verified: r.boolean(),
  recovery: r.string(),
  backup: r.string(),
  hasIdentity: r.boolean(),
  canInitialize: r.boolean(),
);
CoreError readCoreError(WireReader r) => CoreError(
  kind: CoreErrorKind.values[r.u32()],
  message: r.string(),
  retryable: r.boolean(),
);
IncomingNotification readIncomingNotification(WireReader r) =>
    IncomingNotification(
      roomId: r.string(),
      eventId: r.string(),
      roomName: r.string(),
      senderId: r.string(),
      senderName: r.string(),
      body: r.optional(r.string),
      timestampMs: r.i64(),
      noisy: r.boolean(),
      highlighted: r.boolean(),
      authenticity: MessageAuthenticity.values[r.u32()],
      threadRootId: r.optional(r.string),
    );
RoomChange readRoomChange(WireReader r) =>
    RoomChange(revision: r.u32(), room: r.optional(() => readRoomSummary(r)));
RoomInvitation readRoomInvitation(WireReader r) => RoomInvitation(
  id: r.string(),
  name: r.string(),
  inviterId: r.string(),
  inviterName: r.string(),
  encrypted: r.boolean(),
  isDirect: r.boolean(),
);
RoomSummary readRoomSummary(WireReader r) => RoomSummary(
  id: r.string(),
  name: r.string(),
  topic: r.string(),
  encrypted: r.boolean(),
  unreadCount: r.u32(),
  notificationCount: r.u32(),
  mentionCount: r.u32(),
  markedUnread: r.boolean(),
  latestEventId: r.optional(r.string),
  readEventId: r.optional(r.string),
  fullyReadEventId: r.optional(r.string),
  isSpace: r.boolean(),
  spaceChildren: r.list(r.string),
  notificationMode: r.optional(() => RoomNotificationMode.values[r.u32()]),
  favourite: r.boolean(),
  latestActivityMs: r.optional(r.u64),
  avatar: r.optional(r.string),
  unreadThreads: r.list(
    () => (
      root: r.string(),
      unread: r.u64(),
      notifications: r.u64(),
      mentions: r.u64(),
    ),
  ),
  unreadThreadTotals: (
    threads: r.u64(),
    notifications: r.u64(),
    mentions: r.u64(),
  ),
);
RoomUpdate readRoomUpdate(WireReader r) => RoomUpdate(
  sequence: r.u32(),
  status: SyncStatus.values[r.u32()],
  rooms: r.list(() => readRoomSummary(r)),
  invitations: r.list(() => readRoomInvitation(r)),
  actionRevision: r.u32(),
  sendIssues: r.optional(() => r.list(() => readRoomSendIssue(r))),
);

RoomSendIssue readRoomSendIssue(WireReader r) => RoomSendIssue(
  roomId: r.string(),
  transactionId: r.string(),
  kind: r.string(),
  createdAtMs: r.optional(r.u64),
  reason: r.string(),
  canRetry: r.boolean(),
  retrying: r.boolean(),
  reviewToken: r.optional(r.string),
  waitingOffset: r.u32(),
  waitingCount: r.u32(),
  waiting: r.list(
    () => QueuedSend(
      transactionId: r.string(),
      kind: r.string(),
      createdAtMs: r.optional(r.u64),
      preview: r.string(),
    ),
  ),
);
SessionRecord readSessionRecord(WireReader r) => SessionRecord(
  homeserver: r.string(),
  userId: r.string(),
  deviceId: r.string(),
  sessionJson: r.string(),
);
StickerPack readStickerPack(WireReader r) => StickerPack(
  id: r.string(),
  name: r.string(),
  stickers: r.list(
    () => StickerItem(shortcode: r.string(), body: r.string(), url: r.string()),
  ),
);
StickerCatalog readStickerCatalog(WireReader r) => StickerCatalog(
  packs: r.list(() => readStickerPack(r)),
  notices: r.list(r.string),
);
Poll readPoll(WireReader r) => Poll(
  question: r.string(),
  answers: r.list(
    () => PollAnswer(
      id: r.string(),
      text: r.string(),
      votes: r.u32(),
      selected: r.boolean(),
    ),
  ),
  maxSelections: r.u32(),
  totalVoters: r.u32(),
  closed: r.boolean(),
  resultsVisible: r.boolean(),
  canVote: r.boolean(),
  canEnd: r.boolean(),
  edited: r.boolean(),
);

TimelineMessage readTimelineMessage(WireReader r) => TimelineMessage(
  id: r.string(),
  eventId: r.optional(r.string),
  transactionId: r.optional(r.string),
  senderId: r.string(),
  senderName: r.string(),
  body: r.string(),
  timestampMs: r.i64(),
  isOwn: r.boolean(),
  status: MessageStatus.values[r.u32()],
  kind: MessageKind.values[r.u32()],
  readers: r.list(() => (userId: r.string(), timestampMs: r.optional(r.u64))),
  readerCount: r.u32(),
  highlighted: r.boolean(),
  notifiable: r.boolean(),
  edited: r.boolean(),
  reply: r.optional(() => readReplyPreview(r)),
  reactions: r.list(() => readMessageReaction(r)),
  canReply: r.boolean(),
  canEdit: r.boolean(),
  canRedact: r.boolean(),
  canReact: r.boolean(),
  pendingChanges: r.list(() => readPendingChange(r)),
  editStatus: r.optional(() => MessageStatus.values[r.u32()]),
  redactionStatus: r.optional(() => MessageStatus.values[r.u32()]),
  attachment: r.optional(() => readAttachment(r)),
  threadRootId: r.optional(r.string),
  threadReplyCount: r.u32(),
  authenticity: MessageAuthenticity.values[r.u32()],
  poll: r.optional(() => readPoll(r)),
  formattedBody: r.optional(r.string),
  senderAvatar: r.optional(r.string),
  emote: r.boolean(),
  deletedBody: r.optional(r.string),
  deletedFormattedBody: r.optional(r.string),
);
MessageVersion readMessageVersion(WireReader r) => MessageVersion(
  body: r.string(),
  formattedBody: r.optional(r.string),
  timestampMs: r.u64(),
);
TimelineUpdate readTimelineUpdate(WireReader r) => TimelineUpdate(
  subscriptionId: r.u32(),
  sequence: r.u32(),
  messages: r.list(() => readTimelineMessage(r)),
  readEventId: r.optional(r.string),
  fullyReadEventId: r.optional(r.string),
  readStartKnown: r.boolean(),
  membershipChanges: r.list(
    () => TimelineMembership(
      messageIndex: r.u32(),
      id: r.string(),
      userId: r.string(),
      name: r.string(),
      timestampMs: r.i64(),
      joined: r.boolean(),
    ),
  ),
);
VerificationOffer readVerificationOffer(WireReader r) =>
    VerificationOffer(id: r.string(), userId: r.string(), deviceId: r.string());
VerificationUpdate readVerificationUpdate(WireReader r) => VerificationUpdate(
  stage: r.string(),
  deviceId: r.string(),
  emoji: r.list(r.string),
  emojiLabels: r.list(r.string),
  decimals: r.list(r.u16),
);

ReplyPreview readReplyPreview(WireReader r) => ReplyPreview(
  eventId: r.string(),
  senderId: r.string(),
  senderName: r.string(),
  body: r.string(),
  unavailable: r.boolean(),
  authenticity: MessageAuthenticity.values[r.u32()],
  image: r.optional(() => readAttachment(r)),
  emote: r.boolean(),
);
MessageReaction readMessageReaction(WireReader r) => MessageReaction(
  key: r.string(),
  count: r.u32(),
  senders: r.list(r.string),
  selected: r.boolean(),
  pending: r.boolean(),
  failed: r.boolean(),
);
PendingChange readPendingChange(WireReader r) => PendingChange(
  transactionId: r.string(),
  kind: r.string(),
  failed: r.boolean(),
  canRetry: r.boolean(),
);

Attachment readAttachment(WireReader r) => Attachment(
  name: r.string(),
  mime: r.string(),
  size: r.u64(),
  image: r.boolean(),
  encrypted: r.boolean(),
  transferred: r.u64(),
  total: r.u64(),
  contentRevision: r.string(),
);

MediaStorageUsage readMediaStorageUsage(WireReader r) =>
    MediaStorageUsage(bytes: r.u64(), known: r.boolean());
SearchIndexStatus readSearchIndexStatus(WireReader r) =>
    SearchIndexStatus.values[r.u32()];
MessageLocation readMessageLocation(WireReader r) =>
    MessageLocation(roomId: r.string(), eventId: r.optional(r.string));
({String? eventId, String? next}) readLatestEditPage(WireReader r) =>
    (eventId: r.optional(r.string), next: r.optional(r.string));
MemberProfile readMemberProfile(WireReader r) =>
    (name: r.string(), avatarKey: r.optional(r.string));
RoomMediaPage readRoomMediaPage(WireReader r) => RoomMediaPage(
  items: r.list(
    () => RoomMediaItem(
      eventId: r.string(),
      senderId: r.string(),
      senderName: r.string(),
      timestampMs: r.i64(),
      attachment: readAttachment(r),
      threadRoot: r.optional(r.string),
      authenticity: MessageAuthenticity.values[r.u32()],
    ),
  ),
  nextBatch: r.optional(r.string),
  scanned: r.u32(),
  missingKeys: r.u32(),
  skippedItems: r.u32(),
);
AccountDevice readAccountDevice(WireReader r) => AccountDevice(
  id: r.string(),
  name: r.string(),
  current: r.boolean(),
  trust: r.string(),
  lastSeenMs: r.optional(r.i64),
  lastSeenIp: r.optional(r.string),
);
CachedSearchResult readCachedSearchResult(WireReader r) => CachedSearchResult(
  orderKey: r.u64(),
  threadRoot: r.optional(r.string),
  roomId: r.string(),
  roomName: r.string(),
  eventId: r.string(),
  senderId: r.string(),
  body: r.string(),
  timestampMs: r.i64(),
  authenticity: MessageAuthenticity.values[r.u32()],
);
CachedSearchBatch readCachedSearchBatch(WireReader r) => CachedSearchBatch(
  results: r.list(() => readCachedSearchResult(r)),
  scannedEvents: r.u64(),
  scannedRooms: r.u32(),
  complete: r.boolean(),
  limited: r.boolean(),
  searchId: r.u32(),
  page: r.u32(),
  pendingEvents: r.u64(),
  invalidated: r.boolean(),
);

RoomDirectory readRoomDirectory(WireReader r) => RoomDirectory(
  name: r.string(),
  topic: r.string(),
  encrypted: r.boolean(),
  canInvite: r.boolean(),
  canSetName: r.boolean(),
  canSetTopic: r.boolean(),
  total: r.u32(),
  matched: r.u32(),
  members: r.list(
    () => RoomPerson(id: r.string(), name: r.string(), membership: r.string()),
  ),
  nextCursor: r.optional(r.string),
);

AccountDevicePage readAccountDevicePage(WireReader r) => AccountDevicePage(
  devices: r.list(() => readAccountDevice(r)),
  total: r.u32(),
  nextCursor: r.optional(r.string),
);

ReactionDetailsPage readReactionDetailsPage(WireReader r) =>
    ReactionDetailsPage(
      participants: r.list(
        () => ReactionParticipant(key: r.string(), senderId: r.string()),
      ),
      total: r.u32(),
      nextCursor: r.optional(r.string),
    );

ThreadPreview readThreadPreview(WireReader r) => ThreadPreview(
  eventId: r.string(),
  senderId: r.string(),
  senderName: r.string(),
  body: r.string(),
  timestampMs: r.i64(),
  kind: MessageKind.values[r.u32()],
  authenticity: MessageAuthenticity.values[r.u32()],
);

ThreadNameState readThreadNameState(WireReader r) => ThreadNameState(
  name: r.optional(r.string),
  canRename: r.boolean(),
  pendingName: r.optional(r.string),
  sendFailed: r.boolean(),
  error: r.optional(r.string),
);
ThreadPage readThreadPage(WireReader r) => ThreadPage(
  items: r.list(
    () => ThreadSummary(
      root: readThreadPreview(r),
      latest: r.optional(() => readThreadPreview(r)),
      replyCount: r.u32(),
      readCounts: r.optional(
        () => ThreadReadCounts(unread: r.u64(), mentions: r.u64()),
      ),
    ),
  ),
  nextBatch: r.optional(r.string),
);
