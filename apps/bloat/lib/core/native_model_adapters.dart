import 'dart:convert';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;

import 'account_backend.dart';
import 'event_navigation_backend.dart';
import 'maintenance_backend.dart';
import 'media_backend.dart';
import 'models.dart';
import 'call_backend.dart';
import 'room_directory_backend.dart';
import 'room_management_backend.dart';
import 'thread_backend.dart';

PendingChange appPendingChange(matrix.PendingChange value) => PendingChange(
  transactionId: value.transactionId,
  kind: value.kind,
  failed: value.failed,
  canRetry: value.canRetry,
);

ChatFailure chatFailure(matrix.CoreError error) => ChatFailure(
  error.message,
  kind: ChatFailureKind.values.byName(error.kind.name),
  retryable: error.retryable,
);

Future<T> coreCall<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on matrix.CoreError catch (error, stack) {
    Error.throwWithStackTrace(chatFailure(error), stack);
  }
}

Stream<T> mapCoreErrors<T>(Stream<T> source) =>
    source.handleError((Object error, StackTrace stack) {
      Error.throwWithStackTrace(chatFailure(error as matrix.CoreError), stack);
    }, test: (error) => error is matrix.CoreError);

// Keep stream adapters lazy and forward pause/cancel to the native stream.
// An async* + await-for wrapper cannot cancel while awaiting its next idle result.
Stream<CachedSearchSnapshot> mapCachedSearchSnapshots(
  Stream<matrix.CachedSearchBatch> source,
) => mapCoreErrors(source.map(toCachedSearchSnapshot));

CachedSearchSnapshot toCachedSearchSnapshot(matrix.CachedSearchBatch batch) =>
    CachedSearchSnapshot(
      results: List.unmodifiable(batch.results.map(toCachedMessageMatch)),
      scannedEvents: batch.scannedEvents,
      scannedRooms: batch.scannedRooms,
      complete: batch.complete,
      limited: batch.limited,
      searchId: batch.searchId,
      page: batch.page,
      pendingEvents: batch.pendingEvents,
      invalidated: batch.invalidated,
    );

CachedMessageMatch toCachedMessageMatch(matrix.CachedSearchResult result) =>
    CachedMessageMatch(
      orderKey: result.orderKey,
      threadRoot: result.threadRoot,
      authenticity: _authenticity(result.authenticity),
      roomId: result.roomId,
      roomName: result.roomName,
      eventId: result.eventId,
      senderId: result.senderId,
      body: result.body,
      timestamp: matrixTimestamp(result.timestampMs),
      sortTimestampMs: result.timestampMs,
      timestampKnown: isKnownMatrixTimestamp(result.timestampMs),
    );

ThreadOverviewPage toThreadOverviewPage(matrix.ThreadPage value) =>
    ThreadOverviewPage(
      List.unmodifiable(
        value.items.map(
          (item) => ThreadOverviewEntry(
            root: _threadPreview(item.root),
            latest: item.latest == null ? null : _threadPreview(item.latest!),
            replyCount: item.replyCount,
            unreadCount: item.readCounts?.unread,
            mentionCount: item.readCounts?.mentions,
          ),
        ),
      ),
      nextBatch: value.nextBatch,
    );

ThreadMessagePreview _threadPreview(matrix.ThreadPreview value) =>
    ThreadMessagePreview(
      authenticity: _authenticity(value.authenticity),
      eventId: value.eventId,
      senderId: value.senderId,
      senderName: value.senderName,
      body: value.body,
      timestamp: matrixTimestamp(value.timestampMs),
      timestampKnown: isKnownMatrixTimestamp(value.timestampMs),
      kind: _messageKind(value.kind),
    );

IncomingMessageNotification toIncomingNotification(
  matrix.IncomingNotification event,
) => IncomingMessageNotification(
  authenticity: _authenticity(event.authenticity),
  roomId: event.roomId,
  eventId: event.eventId,
  roomName: event.roomName,
  senderId: event.senderId,
  senderName: event.senderName,
  body: event.body,
  timestamp: matrixTimestamp(event.timestampMs),
  timestampKnown: isKnownMatrixTimestamp(event.timestampMs),
  noisy: event.noisy,
  highlighted: event.highlighted,
  threadRootId: event.threadRootId,
);

RoomDirectory toRoomDirectory(matrix.RoomDirectory value) => RoomDirectory(
  name: value.name,
  topic: value.topic,
  encrypted: value.encrypted,
  canInvite: value.canInvite,
  canSetName: value.canSetName,
  canSetTopic: value.canSetTopic,
  total: value.total,
  matched: value.matched,
  nextCursor: value.nextCursor,
  members: List.unmodifiable(
    value.members.map(
      (member) => RoomPerson(
        id: member.id,
        name: member.name,
        membership: member.membership,
      ),
    ),
  ),
);

MediaHistoryPage toMediaHistoryPage(matrix.RoomMediaPage page) =>
    MediaHistoryPage(
      nextBatch: page.nextBatch,
      scanned: page.scanned,
      missingKeys: page.missingKeys,
      skippedItems: page.skippedItems,
      items: page.items
          .map((item) {
            final attachment = _attachment(item.attachment);
            return ChatMessage(
              authenticity: _authenticity(item.authenticity),
              id: item.eventId,
              eventId: item.eventId,
              senderId: item.senderId,
              senderName: item.senderName,
              body: attachment.name,
              timestamp: matrixTimestamp(item.timestampMs),
              timestampKnown: isKnownMatrixTimestamp(item.timestampMs),
              threadRootId: item.threadRoot,
              attachment: attachment,
            );
          })
          .toList(growable: false),
    );

MediaStorageInfo toMediaStorageInfo(matrix.MediaStorageUsage value) =>
    MediaStorageInfo(bytes: value.bytes, known: value.known);

AccountDeviceInfo toAccountDeviceInfo(matrix.AccountDevice value) =>
    AccountDeviceInfo(
      id: value.id,
      name: value.name,
      current: value.current,
      trust: value.trust,
      lastSeen:
          value.lastSeenMs == null || !isKnownMatrixTimestamp(value.lastSeenMs!)
          ? null
          : matrixTimestamp(value.lastSeenMs!),
      lastSeenIp: value.lastSeenIp,
    );

SecurityInfo toSecurityInfo(matrix.AccountSecurity value) => SecurityInfo(
  deviceId: value.deviceId,
  verified: value.verified,
  recovery: value.recovery,
  backup: value.backup,
  hasIdentity: value.hasIdentity,
  canInitialize: value.canInitialize,
);

DeviceVerificationOffer toVerificationOffer(matrix.VerificationOffer value) =>
    DeviceVerificationOffer(
      id: value.id,
      userId: value.userId,
      deviceId: value.deviceId,
    );

VerificationState toVerificationState(matrix.VerificationUpdate value) =>
    VerificationState(
      stage: value.stage,
      deviceId: value.deviceId,
      emoji: value.emoji,
      labels: value.emojiLabels,
      decimals: value.decimals,
    );

ChatRoom toChatRoom(matrix.RoomSummary value) => ChatRoom(
  id: value.id,
  name: value.name,
  topic: value.topic,
  encrypted: value.encrypted,
  unreadCount: value.unreadCount,
  favourite: value.favourite,
  notificationCount: value.notificationCount,
  mentionCount: value.mentionCount,
  unreadThreads: value.unreadThreads,
  unreadThreadTotals: value.unreadThreadTotals,
  markedUnread: value.markedUnread,
  latestEventId: value.latestEventId,
  latestActivityMs: value.latestActivityMs,
  avatar: value.avatar,
  readEventId: value.readEventId,
  fullyReadEventId: value.fullyReadEventId,
  isSpace: value.isSpace,
  spaceChildren: value.spaceChildren,
  notificationMode: switch (value.notificationMode) {
    matrix.RoomNotificationMode.allMessages => RoomNotificationMode.allMessages,
    matrix.RoomNotificationMode.mentionsAndKeywords =>
      RoomNotificationMode.mentionsAndKeywords,
    matrix.RoomNotificationMode.muted => RoomNotificationMode.muted,
    null => null,
  },
);

RoomChange toRoomChange(matrix.RoomChange value) => RoomChange(
  revision: value.revision,
  room: value.room == null ? null : toChatRoom(value.room!),
);

PendingChange appSendIssue(matrix.RoomSendIssue issue) => PendingChange(
  transactionId: issue.transactionId,
  kind: issue.kind,
  failed: issue.failed,
  canRetry: issue.canRetry,
  reason: issue.reason,
  createdAtMs: issue.createdAtMs,
  reviewToken: issue.reviewToken,
  waitingOffset: issue.waitingOffset,
  waitingCount: issue.waitingCount,
  waiting: [
    for (final item in issue.waiting)
      (
        transactionId: item.transactionId,
        kind: item.kind,
        preview: item.preview,
        createdAtMs: item.createdAtMs,
      ),
  ],
);

RoomListUpdate toRoomListUpdate(matrix.RoomUpdate update) => RoomListUpdate(
  sendIssues: switch (update.sendIssues) {
    null => null,
    final issues => {
      for (final issue in issues) issue.roomId: appSendIssue(issue),
    },
  },
  rooms: update.rooms.map(toChatRoom).toList(growable: false),
  invitations: update.invitations
      .map(
        (invite) => RoomInvitation(
          id: invite.id,
          name: invite.name,
          inviterId: invite.inviterId,
          inviterName: invite.inviterName,
          encrypted: invite.encrypted,
          isDirect: invite.isDirect,
        ),
      )
      .toList(growable: false),
  actionRevision: update.actionRevision,
  sequence: update.sequence,
  status: switch (update.status) {
    matrix.SyncStatus.connecting => ConnectionStatus.connecting,
    matrix.SyncStatus.online => ConnectionStatus.online,
    matrix.SyncStatus.reconnecting => ConnectionStatus.reconnecting,
    matrix.SyncStatus.sessionExpired => ConnectionStatus.expired,
    matrix.SyncStatus.stopped => ConnectionStatus.stopped,
  },
);

Stream<TimelineBatch> mapTimelineUpdates(
  Stream<matrix.TimelineUpdate> updates, {
  required String userId,
}) => updates
    .map((update) => toTimelineBatch(update, userId: userId))
    .handleError((Object error, StackTrace stack) {
      Error.throwWithStackTrace(
        error is matrix.CoreError
            ? chatFailure(error)
            : const ChatFailure('Could not load this conversation.'),
        stack,
      );
    });

TimelineBatch toTimelineBatch(
  matrix.TimelineUpdate update, {
  required String userId,
}) => TimelineBatch(
  subscriptionId: update.subscriptionId,
  sequence: update.sequence,
  readEventId: update.readEventId,
  fullyReadEventId: update.fullyReadEventId,
  readStartKnown: update.readStartKnown,
  messages: update.messages
      .map((message) => _timelineMessage(message, userId: userId))
      .toList(growable: false),
  membershipChanges: [
    for (final change in update.membershipChanges)
      (
        messageIndex: change.messageIndex,
        notice: ChatMessage(
          id: change.id,
          senderId: change.userId,
          senderName: change.name,
          body: change.joined ? 'joined the room' : 'left the room',
          timestamp: matrixTimestamp(change.timestampMs),
          timestampKnown: isKnownMatrixTimestamp(change.timestampMs),
          kind: MessageKind.membership,
          isOwn: change.userId == userId,
          notifiable: false,
        ),
      ),
  ],
);

ChatMessage _timelineMessage(
  matrix.TimelineMessage message, {
  required String userId,
}) {
  final body = _attachmentBody(message.body, message.attachment);
  return ChatMessage(
    authenticity: _authenticity(message.authenticity),
    id: message.id,
    threadRootId: message.threadRootId,
    threadReplyCount: message.threadReplyCount,
    eventId: message.eventId,
    transactionId: message.transactionId,
    senderId: message.senderId,
    senderName: message.senderName,
    body: body,
    formattedBody: body == message.body ? message.formattedBody : null,
    poll: message.poll == null
        ? null
        : ChatPoll(
            question: message.poll!.question,
            answers: List.unmodifiable(
              message.poll!.answers.map(
                (a) => PollAnswer(
                  id: a.id,
                  text: a.text,
                  votes: a.votes,
                  selected: a.selected,
                ),
              ),
            ),
            maxSelections: message.poll!.maxSelections,
            totalVoters: message.poll!.totalVoters,
            closed: message.poll!.closed,
            resultsVisible: message.poll!.resultsVisible,
            canVote: message.poll!.canVote,
            canEnd: message.poll!.canEnd,
            edited: message.poll!.edited,
          ),
    timestamp: matrixTimestamp(message.timestampMs),
    timestampKnown: isKnownMatrixTimestamp(message.timestampMs),
    isOwn: message.isOwn,
    senderAvatar: message.senderAvatar,
    readers: [
      for (final reader in message.readers)
        if (reader.userId != userId)
          (
            userId: reader.userId,
            timestamp:
                reader.timestampMs != null &&
                    isKnownMatrixTimestamp(reader.timestampMs!)
                ? matrixTimestamp(reader.timestampMs!)
                : null,
          ),
    ],
    readerCount: message.readerCount,
    highlighted: message.highlighted,
    notifiable: message.notifiable,
    edited: message.edited,
    reply: message.reply == null ? null : _replyPreview(message.reply!),
    reactions: message.reactions
        .map(
          (value) => MessageReaction(
            key: value.key,
            count: value.count,
            senders: value.senders,
            selected: value.selected,
            pending: value.pending,
            failed: value.failed,
          ),
        )
        .toList(growable: false),
    canReply: message.canReply,
    canEdit: message.canEdit,
    canRedact: message.canRedact,
    canReact: message.canReact,
    pendingChanges: message.pendingChanges
        .map(appPendingChange)
        .toList(growable: false),
    attachment: message.attachment == null
        ? null
        : _attachment(message.attachment!),
    editStatus: _sendStatus(message.editStatus),
    redactionStatus: _sendStatus(message.redactionStatus),
    status: _sendStatus(message.status)!,
    kind: _messageKind(message.kind),
    emote: message.emote,
    deletedBody: message.deletedBody,
    deletedFormattedBody: message.deletedFormattedBody,
  );
}

ReplyPreview _replyPreview(matrix.ReplyPreview value) => ReplyPreview(
  authenticity: _authenticity(value.authenticity),
  eventId: value.eventId,
  senderId: value.senderId,
  senderName: value.senderName,
  body: _attachmentBody(value.body, value.image),
  unavailable: value.unavailable,
  image: value.image == null ? null : _attachment(value.image!),
  emote: value.emote,
);

final _filenameDirectionMarks = RegExp(
  r'[\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]',
);
final _filenameSeparators = RegExp(r'[\x00-\x1f\x7f-\x9f/\\]');

String _attachmentName(String name) {
  final clean = name
      .replaceAll(_filenameDirectionMarks, '')
      .replaceAll(_filenameSeparators, '_');
  if (clean.trim().isEmpty || clean == '.' || clean == '..') {
    return 'attachment';
  }
  final bytes = utf8.encode(clean);
  if (bytes.length <= 255) return clean;
  // A 255-byte UTF-8 basename also fits Windows' 255 UTF-16 code units.
  // Preserve the final extension and cut the stem on a scalar boundary.
  final dot = bytes.lastIndexOf(0x2e);
  final suffixLength = dot > 0 && bytes.length - dot <= 251
      ? bytes.length - dot
      : 0;
  var end = 255 - suffixLength;
  while ((bytes[end] & 0xc0) == 0x80) {
    end--;
  }
  return utf8.decode([
    ...bytes.take(end),
    ...bytes.skip(bytes.length - suffixLength),
  ]);
}

String _attachmentBody(String body, matrix.Attachment? media) {
  if (media == null) return body;
  if (body != media.name) {
    // Matrix also uses the body as the filename when there is no caption.
    // The native metadata has already bounded the name and replaced separators.
    final projected = String.fromCharCodes(body.runes.take(255))
        .replaceAll(_filenameSeparators, '_');
    if (projected != media.name) return body;
  }
  return _attachmentName(media.name);
}

Attachment _attachment(matrix.Attachment value) => Attachment(
  name: _attachmentName(value.name),
  mime: value.mime,
  size: value.size,
  image: value.image,
  encrypted: value.encrypted,
  contentRevision: value.contentRevision,
  transferred: value.transferred,
  total: value.total,
);

MessageLocation toMessageLocation(matrix.MessageLocation value) =>
    MessageLocation(roomId: value.roomId, eventId: value.eventId);

MessageAuthenticity _authenticity(matrix.MessageAuthenticity value) =>
    MessageAuthenticity.values[value.index];

MessageKind _messageKind(matrix.MessageKind value) => switch (value) {
  matrix.MessageKind.text => MessageKind.text,
  matrix.MessageKind.poll => MessageKind.poll,
  matrix.MessageKind.missingKeys => MessageKind.missingKeys,
  matrix.MessageKind.redacted => MessageKind.redacted,
  matrix.MessageKind.unsupported => MessageKind.unsupported,
  matrix.MessageKind.sticker => MessageKind.sticker,
};

SendStatus? _sendStatus(matrix.MessageStatus? value) => switch (value) {
  matrix.MessageStatus.pending => SendStatus.pending,
  matrix.MessageStatus.sent => SendStatus.sent,
  matrix.MessageStatus.failed => SendStatus.failed,
  null => null,
};

CallSnapshot toCallSnapshot(matrix.CallState state) => CallSnapshot(
  connection: switch (state.phase) {
    matrix.CallPhase.connecting => CallConnection.connecting,
    matrix.CallPhase.connected => CallConnection.connected,
    matrix.CallPhase.reconnecting => CallConnection.reconnecting,
    matrix.CallPhase.ended => CallConnection.ended,
  },
  microphone: state.microphone,
  camera: state.camera,
  screen: switch (state.screen) {
    matrix.ScreenShare.off => CallScreenShare.off,
    matrix.ScreenShare.preview => CallScreenShare.preview,
    matrix.ScreenShare.sharing => CallScreenShare.sharing,
  },
  speaking: state.speaking,
  participants: List.unmodifiable(
    state.members.map(
      (member) => CallParticipantView(
        userId: member.userId,
        deviceId: member.deviceId,
        connected: member.connected,
        speaking: member.speaking,
        microphone: member.microphone,
        camera: member.camera,
        screen: member.screen,
      ),
    ),
  ),
  notice: state.notice,
  endedReason: state.endedReason,
);
