import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'ffi/transport.dart';
import 'ffi/wire.dart';
import 'models.dart';
import 'room_features.dart';
import 'room_feature_wire.dart';

part 'account_profile.dart';
part 'client_room_features.dart';
part 'history.dart';
part 'archive.dart';
part 'calls.dart';
part 'media_transfer.dart';

class MatrixSdk {
  static Future<void> initialize() async {
    NativeTransport.instance;
  }
}

Future<String> coreVersion() =>
    NativeTransport.instance.call(0, 0, null, (r) => r.string());

class ChatSession extends NativeHandle {
  ChatSession._(super.id);

  final _deviceRemovals = <WeakReference<DeviceRemovalAttempt>>{};
  final _calls = <WeakReference<MatrixCall>>{};

  @override
  void dispose() {
    for (final reference in _deviceRemovals.toList()) {
      reference.target?.dispose();
    }
    _deviceRemovals.clear();
    for (final reference in _calls.toList()) {
      reference.target?.dispose();
    }
    _calls.clear();
    super.dispose();
  }

  /// Joins [roomId]'s call with the microphone on and the camera off. The
  /// call is returned at once, connecting; a join that fails ends it with
  /// the reason, and leaving it cancels a join still under way. Platforms
  /// without native calls fail with a reason.
  Future<MatrixCall> joinCall(String roomId) async {
    final call = await _call(
      230,
      WireWriter()..string(roomId),
      (r) => MatrixCall._(r.u64(), this),
    );
    // As with device removals: a call claimed just before disposal must not
    // outlive its closed session.
    if (isReleased(this)) {
      call.dispose();
      throw released;
    }
    _calls.removeWhere((reference) => reference.target == null);
    final reference = WeakReference(call);
    call._registration = reference;
    _calls.add(reference);
    return call;
  }

  /// The users in [roomId]'s call, oldest membership first, as it changes.
  Stream<List<String>> watchRoomCall(String roomId) =>
      _watch(234, WireWriter()..string(roomId), (r) => r.list(r.string));

  static Future<ChatSession> login({
    required String homeserver,
    required String username,
    required String password,
    required String dataPath,
    required String storeSecret,
  }) {
    final w = WireWriter();
    w.string(homeserver);
    w.string(username);
    w.string(password);
    w.string(dataPath);
    w.string(storeSecret);
    return NativeTransport.instance.call(
      1,
      0,
      w,
      (r) => ChatSession._(r.u64()),
    );
  }

  static Future<ChatSession> restore({
    required String homeserver,
    required String sessionJson,
    required String dataPath,
    required String storeSecret,
  }) {
    final w = WireWriter();
    w.string(homeserver);
    w.string(sessionJson);
    w.string(dataPath);
    w.string(storeSecret);
    return NativeTransport.instance.call(
      2,
      0,
      w,
      (r) => ChatSession._(r.u64()),
    );
  }

  /// Registers an event-ID-only HTTP pusher, or removes it when gateway is null.
  /// [payload] becomes the gateway's `default_payload`, with [accountScope]
  /// added as `bloat_account`; [deviceName] labels the pusher on the server.
  Future<void> configureMobilePush({
    required String appId,
    required String pushkey,
    required String accountScope,
    String? gateway,
    required String deviceName,
    Map<String, Object?> payload = const {},
  }) => _call(
    217,
    WireWriter()
      ..string(appId)
      ..string(pushkey)
      ..string(accountScope)
      ..optionalString(gateway)
      ..string(deviceName)
      ..string(jsonEncode(payload)),
    (_) {},
  );

  /// Of [events], at most 100, those that the room's cached timeline places
  /// at or before [readThrough], leaving out thread replies. An event this
  /// device has not synced is never returned, as it may be newer; while some
  /// are missing, up to two older pages are loaded. Nothing is returned when
  /// [readThrough] is not cached.
  Future<List<String>> mainEventsReadThrough(
    String roomId,
    String readThrough,
    List<String> events,
  ) {
    final w = WireWriter()
      ..string(roomId)
      ..string(readThrough)
      ..u32(events.length);
    for (final event in events) {
      w.string(event);
    }
    return _call(223, w, (r) => r.list(r.string));
  }

  Future<T> _call<T>(int op, WireWriter? w, T Function(WireReader) decode) =>
      isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          op,
          handleId(this),
          w,
          decode,
          owner: this,
        );
  Stream<T> _watch<T>(int op, WireWriter? w, T Function(WireReader) decode) =>
      isReleased(this)
      ? Stream.error(released)
      : NativeTransport.instance.watch(
          op,
          handleId(this),
          w,
          decode,
          owner: this,
        );

  /// Opens one independent side timeline, sharing this client's sync, crypto
  /// and durable queue. Its shutdown/dispose closes only that view. Account and
  /// sync operations are rejected; releasing the parent cancels the view too.
  Future<ChatSession> createTimelineView() =>
      _call(86, null, (r) => ChatSession._(r.u64()));

  Future<ThreadPage> listThreads(String roomId, {String? from}) => _call(
    87,
    WireWriter()
      ..string(roomId)
      ..optionalString(from),
    readThreadPage,
  );

  Stream<ThreadNameState> watchThreadName(String roomId, String rootEventId) =>
      _watch(
        173,
        WireWriter()
          ..string(roomId)
          ..string(rootEventId),
        readThreadNameState,
      );

  /// Keeps up to [rooms] live room timelines ready, so returning to one shows
  /// its history at once. Between 1 and 64.
  Future<void> setWarmRooms(int rooms) =>
      _call(224, WireWriter()..u32(rooms), (_) {});

  /// Every version of the message [eventId] in [roomId], oldest first: the
  /// original, then each edit by its sender.
  Future<List<MessageVersion>> editHistory(String roomId, String eventId) =>
      _call(
        225,
        WireWriter()
          ..string(roomId)
          ..string(eventId),
        (r) => r.list(() => readMessageVersion(r)),
      );

  /// Keeps, from now on, what messages showed when they are removed, and
  /// returns it with them. Turning it off erases everything kept.
  Future<void> setKeepDeletedMessages(bool keep) =>
      _call(226, WireWriter()..boolean(keep), (_) {});

  Future<void> setThreadName(String roomId, String rootEventId, String name) =>
      _call(
        174,
        WireWriter()
          ..string(roomId)
          ..string(rootEventId)
          ..string(name),
        (_) {},
      );

  Future<void> updateThreadNameSend(
    String roomId,
    String rootEventId, {
    required bool retry,
  }) => _call(
    175,
    WireWriter()
      ..string(roomId)
      ..string(rootEventId)
      ..boolean(retry),
    (_) {},
  );

  Future<MediaStorageUsage> mediaStorageUsage() =>
      _call(75, null, readMediaStorageUsage);

  Future<RoomMediaPage> roomMedia(String roomId, {String? from}) => _call(
    89,
    WireWriter()
      ..string(roomId)
      ..optionalString(from),
    readRoomMediaPage,
  );
  Future<MediaStorageUsage> clearDownloadedMedia() =>
      _call(76, null, readMediaStorageUsage);
  Future<List<AccountDevice>> accountDevices() =>
      _call(77, null, (r) => r.list(() => readAccountDevice(r)));
  Future<AccountDevicePage> accountDevicesPage({String? from}) =>
      _call(170, WireWriter()..optionalString(from), readAccountDevicePage);

  Future<ReactionDetailsPage> reactionDetails(
    String roomId,
    String rowId, {
    String? from,
  }) => _call(
    172,
    WireWriter()
      ..string(roomId)
      ..string(rowId)
      ..optionalString(from),
    readReactionDetailsPage,
  );

  /// Null means the device was removed without additional authentication.
  /// Dispose a returned attempt when its password dialog is cancelled.
  Future<DeviceRemovalAttempt?> beginDeviceRemoval(String id) async {
    final attempt = await _call(78, WireWriter()..string(id), (r) {
      final handle = r.u64();
      return handle == 0 ? null : DeviceRemovalAttempt._(handle, this);
    });
    // A reply can be claimed just before disposal, with this continuation still
    // queued. Do not let that newly claimed resource escape its closed owner.
    if (isReleased(this)) {
      attempt?.dispose();
      throw released;
    }
    if (attempt != null) {
      _deviceRemovals.removeWhere((reference) => reference.target == null);
      final reference = WeakReference(attempt);
      attempt._registration = reference;
      _deviceRemovals.add(reference);
    }
    return attempt;
  }

  Stream<CachedSearchBatch> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
    String? threadRoot,
  }) => _watch(
    80,
    WireWriter()
      ..string(query)
      ..optionalString(roomId)
      ..boolean(oldestFirst)
      ..optionalString(threadRoot),
    readCachedSearchBatch,
  );

  Future<void> nextCachedSearchPage(int searchId) =>
      _call(162, WireWriter()..u32(searchId), (_) {});

  Future<RoomDirectory> roomDirectory(String roomId, {String query = ''}) =>
      _call(
        81,
        WireWriter()
          ..string(roomId)
          ..string(query),
        readRoomDirectory,
      );
  Future<RoomDirectory> roomDirectoryPage(
    String roomId, {
    String query = '',
    String? from,
  }) => _call(
    171,
    WireWriter()
      ..string(roomId)
      ..string(query)
      ..optionalString(from),
    readRoomDirectory,
  );
  Future<RoomChange> createPrivateRoom(String name, String topic) => _call(
    82,
    WireWriter()
      ..string(name)
      ..string(topic),
    readRoomChange,
  );
  Future<void> inviteRoomMember(String roomId, String user) => _call(
    83,
    WireWriter()
      ..string(roomId)
      ..string(user),
    (r) {},
  );
  Future<void> setRoomName(String roomId, String name) => _call(
    84,
    WireWriter()
      ..string(roomId)
      ..string(name),
    (r) {},
  );
  Future<void> setRoomTopic(String roomId, String topic) => _call(
    85,
    WireWriter()
      ..string(roomId)
      ..string(topic),
    (r) {},
  );

  Future<SessionRecord> sessionRecord() => _call(3, null, readSessionRecord);

  Stream<bool> watchDeviceVerification() =>
      _watch(222, null, (r) => r.boolean());

  Stream<List<VerificationOffer>> watchVerificationOffers() =>
      _watch(72, null, (r) => r.list(() => readVerificationOffer(r)));
  Future<DeviceVerification> acceptVerificationOffer(String id) =>
      _call(73, WireWriter()..string(id), (r) => DeviceVerification._(r.u64()));

  /// Request SAS verification of another joined room member's identity.
  /// The SDK reuses or creates a direct conversation for the request.
  /// This device must be verified and hold the account's cross-signing keys.
  Future<DeviceVerification> requestUserVerification(String userId) => _call(
    97,
    WireWriter()..string(userId),
    (r) => DeviceVerification._(r.u64()),
  );
  Future<void> rejectVerificationOffer(String id) =>
      _call(74, WireWriter()..string(id), (r) {});

  /// Current background indexing status, followed by changes for this account.
  Stream<SearchIndexStatus> watchSearchIndex() =>
      _watch(207, null, readSearchIndexStatus);

  Stream<RoomUpdate> watchRooms() => _watch(4, null, readRoomUpdate);

  /// Subscription IDs increase within this owner. A newer selection supersedes
  /// older streams, which may finish without emitting updates. Opening can
  /// still fail before supersession is observed.
  ///
  /// Cancelling stops forwarding updates. Recently selected live-room initial
  /// loads can finish in the bounded native cache until eviction or session
  /// closure, allowing a quick return to reuse the same SDK timeline.
  Stream<TimelineUpdate> watchTimeline({
    required String roomId,
    required int subscriptionId,
    String? eventId,
    String? threadRootId,
  }) {
    final w = WireWriter();
    w.string(roomId);
    w.u32(subscriptionId);
    w.optionalString(eventId);
    w.optionalString(threadRootId);
    return _watch(5, w, readTimelineUpdate);
  }

  Future<void> closeTimeline({required int subscriptionId}) {
    final w = WireWriter();
    w.u32(subscriptionId);
    return _call(6, w, (r) {});
  }

  Future<bool> loadEarlier({required int subscriptionId}) {
    final w = WireWriter();
    w.u32(subscriptionId);
    return _call(7, w, (r) => r.boolean());
  }

  Future<bool> loadNewer({required int subscriptionId}) {
    final w = WireWriter()..u32(subscriptionId);
    return _call(43, w, (r) => r.boolean());
  }

  Future<({String? eventId, String? next})> latestEditPage(
    String roomId, {
    String? threadRoot,
    String? from,
  }) => _call(
    45,
    WireWriter()
      ..string(roomId)
      ..optionalString(threadRoot)
      ..optionalString(from),
    readLatestEditPage,
  );

  Future<MessageLocation> resolveMessageLink(String link) {
    final w = WireWriter()..string(link);
    return _call(44, w, readMessageLocation);
  }

  Future<void> sendText({required String roomId, required String body}) {
    final w = WireWriter();
    w.string(roomId);
    w.string(body);
    return _call(8, w, (r) {});
  }

  Future<void> sendThreadAttachment({
    required String roomId,
    required String rootEventId,
    required String name,
    required String mime,
    required Uint8List bytes,
  }) => _call(
    88,
    WireWriter()
      ..string(roomId)
      ..string(rootEventId)
      ..string(name)
      ..string(mime)
      ..payload(bytes),
    (r) {},
  );

  Future<void> sendThreadText({
    required String roomId,
    required String rootEventId,
    required String body,
  }) {
    final w = WireWriter()
      ..string(roomId)
      ..string(rootEventId)
      ..string(body);
    return _call(70, w, (r) {});
  }

  Future<void> markThreadRead({
    required String roomId,
    required String rootEventId,
    required String eventId,
    required bool public,
  }) {
    final w = WireWriter()
      ..string(roomId)
      ..string(rootEventId)
      ..string(eventId)
      ..boolean(public);
    return _call(71, w, (r) {});
  }

  Future<RoomSendIssue?> failedRoomSend(String roomId, {int offset = 0}) =>
      _call(
        218,
        WireWriter()
          ..string(roomId)
          ..u32(
            RangeError.checkValueInInterval(offset, 0, 0xffffffff, 'offset'),
          ),
        (r) => r.optional(() => readRoomSendIssue(r)),
      );

  /// False means the queue changed and the caller must refresh the review.
  Future<bool> recoverRoomSend({
    required String roomId,
    required String transactionId,
    required SendRecoveryAction action,
    required String reviewToken,
  }) => _call(
    238,
    WireWriter()
      ..string(roomId)
      ..string(transactionId)
      ..u32(action.index)
      ..string(reviewToken),
    (r) => r.boolean(),
  );

  Future<void> retryMessage({
    required String roomId,
    required String transactionId,
  }) {
    final w = WireWriter();
    w.string(roomId);
    w.string(transactionId);
    return _call(9, w, (r) {});
  }

  Future<void> _messageAction(
    int op,
    String roomId,
    String id, [
    String? value,
  ]) {
    final w = WireWriter()
      ..string(roomId)
      ..string(id);
    if (value != null) w.string(value);
    return _call(op, w, (r) {});
  }

  /// [messageId] is the stable row ID from the current timeline, not a Matrix
  /// event ID. Native code resolves it after local-echo acknowledgement races.
  Future<void> replyMessage({
    required String roomId,
    required String messageId,
    required String body,
  }) => _messageAction(26, roomId, messageId, body);
  Future<void> editMessage({
    required String roomId,
    required String messageId,
    required String body,
  }) => _messageAction(27, roomId, messageId, body);
  Future<void> toggleReaction({
    required String roomId,
    required String messageId,
    required String key,
  }) => _messageAction(28, roomId, messageId, key);
  Future<void> redactMessage({
    required String roomId,
    required String messageId,
  }) => _messageAction(29, roomId, messageId);
  Future<void> cancelMessage({
    required String roomId,
    required String transactionId,
  }) => _messageAction(34, roomId, transactionId);
  Future<void> fetchReplyDetails({
    required String roomId,
    required String messageId,
  }) => _messageAction(35, roomId, messageId);

  Future<void> createPoll({
    required String roomId,
    required String question,
    required List<String> answers,
    int maxSelections = 1,
    bool hideResults = false,
    String? threadRootId,
  }) {
    final w = WireWriter()
      ..string(roomId)
      ..string(question)
      ..u32(answers.length);
    for (final answer in answers) {
      w.string(answer);
    }
    w
      ..u32(maxSelections)
      ..boolean(hideResults)
      ..optionalString(threadRootId);
    return _call(94, w, (r) {});
  }

  Future<void> votePoll({
    required String roomId,
    required String messageId,
    required List<String> answers,
  }) {
    final w = WireWriter()
      ..string(roomId)
      ..string(messageId)
      ..u32(answers.length);
    for (final answer in answers) {
      w.string(answer);
    }
    return _call(95, w, (r) {});
  }

  Future<void> endPoll({required String roomId, required String messageId}) =>
      _messageAction(96, roomId, messageId);

  /// Sticker packs offered in [roomId]: image packs from synced account data
  /// and state, plus packs published by the user's Element sticker widget.
  Future<StickerCatalog> stickerPacks(String roomId) =>
      _call(219, WireWriter()..string(roomId), readStickerCatalog);

  /// A bounded preview of a sticker that one of [roomId]'s packs offers.
  Future<Uint8List?> stickerThumbnail(String roomId, String url) => _call(
    220,
    WireWriter()
      ..string(roomId)
      ..string(url),
    (r) => r.optional(r.payload),
  );

  /// Queues the sticker named by [packId] and [shortcode]. The core resolves
  /// the selection again and verifies its media URI before queuing the event.
  Future<void> sendSticker({
    required String roomId,
    required String packId,
    required String shortcode,
    required String expectedUrl,
    String? threadRootId,
  }) => _call(
    221,
    WireWriter()
      ..string(roomId)
      ..string(packId)
      ..string(shortcode)
      ..string(expectedUrl)
      ..optionalString(threadRootId),
    (r) {},
  );

  Future<void> sendAttachment({
    required String roomId,
    required String name,
    required String mime,
    required Uint8List bytes,
  }) => _call(
    36,
    WireWriter()
      ..string(roomId)
      ..string(name)
      ..string(mime)
      ..payload(bytes),
    (r) {},
  );

  Future<Uint8List?> replyImageThumbnail(
    String roomId,
    String eventId,
    String revision,
  ) => _call(
    216,
    WireWriter()
      ..string(roomId)
      ..string(eventId)
      ..string(revision),
    (r) => r.optional(r.payload),
  );

  Future<Uint8List> downloadAttachment({
    required String roomId,
    required String messageId,
    String? contentRevision,
  }) => _call(
    37,
    WireWriter()
      ..string(roomId)
      ..string(messageId)
      ..optionalString(contentRevision),
    (r) => r.payload(),
  );

  /// Freeze SDK refresh and return a stable final record for secure persistence.
  /// Call cancelShutdown on save failure, or shutdown after a successful save.
  Future<SessionRecord> prepareShutdown() => _call(90, null, readSessionRecord);
  Future<void> cancelShutdown() => _call(91, null, (r) {});

  Future<void> shutdown() => _call(10, null, (r) {});

  Future<void> logout() => _call(11, null, (r) {});

  Stream<IncomingNotification> watchNotifications() =>
      _watch(12, null, readIncomingNotification);

  Future<void> markRoomRead({required String roomId, required String eventId}) {
    final w = WireWriter();
    w.string(roomId);
    w.string(eventId);
    return _call(13, w, (r) {});
  }

  Future<RoomChange> advanceReadState({
    required String roomId,
    required String seenEventId,
    String? fullyReadEventId,
    bool sharePublic = false,
  }) => _call(
    24,
    WireWriter()
      ..string(roomId)
      ..string(seenEventId)
      ..optionalString(fullyReadEventId)
      ..boolean(sharePublic),
    readRoomChange,
  );
  Future<RoomChange> setRoomUnread({
    required String roomId,
    required bool unread,
  }) => _call(
    25,
    WireWriter()
      ..string(roomId)
      ..boolean(unread),
    readRoomChange,
  );

  Future<AccountSecurity> securityStatus() =>
      _call(14, null, readAccountSecurity);

  Future<DeviceVerification> requestDeviceVerification() =>
      _call(15, null, (r) => DeviceVerification._(r.u64()));

  Future<void> recoverKeys({required String recoveryKey}) {
    final w = WireWriter();
    w.string(recoveryKey);
    return _call(16, w, (r) {});
  }

  Future<String> enableKeyRecovery() => _call(17, null, (r) => r.string());

  Stream<SessionRecord> watchSessionRecords() =>
      _watch(18, null, readSessionRecord);

  Future<RoomChange> startDirectMessage({required String user}) {
    final w = WireWriter();
    w.string(user);
    return _call(19, w, readRoomChange);
  }

  Future<RoomChange> joinRoom({required String target}) {
    final w = WireWriter();
    w.string(target);
    return _call(20, w, readRoomChange);
  }

  Future<RoomChange> acceptInvitation({required String roomId}) {
    final w = WireWriter();
    w.string(roomId);
    return _call(21, w, readRoomChange);
  }

  Future<RoomChange> declineInvitation({required String roomId}) {
    final w = WireWriter();
    w.string(roomId);
    return _call(22, w, readRoomChange);
  }

  Future<RoomChange> leaveRoom({required String roomId}) {
    final w = WireWriter();
    w.string(roomId);
    return _call(23, w, readRoomChange);
  }

  Future<RoomChange> setRoomMuted({
    required String roomId,
    required bool muted,
  }) => _call(
    93,
    WireWriter()
      ..string(roomId)
      ..boolean(muted),
    readRoomChange,
  );
}

/// One device-removal challenge. Every submission consumes it, including a
/// rejected password; retry by beginning a fresh attempt on the account owner.
class DeviceRemovalAttempt extends NativeHandle {
  DeviceRemovalAttempt._(super.id, this._parent);
  ChatSession? _parent;
  WeakReference<DeviceRemovalAttempt>? _registration;
  bool _submitted = false;

  Future<void> submitPassword(String password) {
    if (_submitted || isReleased(this)) return Future.error(released);
    // Reject a duplicate before entering the first call's disposal scope.
    _submitted = true;
    return _submitPassword(password);
  }

  Future<void> _submitPassword(String password) async {
    try {
      await NativeTransport.instance.call<void>(
        92,
        handleId(this),
        WireWriter()..string(password),
        (r) {},
        owner: this,
      );
    } finally {
      dispose();
    }
  }

  @override
  void dispose() {
    _parent?._deviceRemovals.remove(_registration);
    _parent = null;
    _registration = null;
    super.dispose();
  }
}

class BrowserSignIn extends NativeHandle {
  BrowserSignIn._(super.id);
  static Future<BrowserSignIn> begin({
    required String homeserver,
    required String dataPath,
    required String storeSecret,
    String? clientId,
  }) {
    final w = WireWriter()
      ..string(homeserver)
      ..string(dataPath)
      ..string(storeSecret)
      ..optionalString(clientId);
    return NativeTransport.instance.call(
      30,
      0,
      w,
      (r) => BrowserSignIn._(r.u64()),
    );
  }

  Future<String> authorizationUrl() => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          31,
          handleId(this),
          null,
          (r) => r.string(),
          owner: this,
        );
  Future<ChatSession> finish({required String callbackUrl}) => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          32,
          handleId(this),
          WireWriter()..string(callbackUrl),
          (r) => ChatSession._(r.u64()),
          owner: this,
        );
  Future<void> cancel() => isReleased(this)
      ? Future.value()
      : NativeTransport.instance.call(
          33,
          handleId(this),
          null,
          (r) {},
          owner: this,
        );
}

class DeviceVerification extends NativeHandle {
  DeviceVerification._(super.id);
  Stream<VerificationUpdate> watch() => isReleased(this)
      ? Stream.error(released)
      : NativeTransport.instance.watch(
          40,
          handleId(this),
          null,
          readVerificationUpdate,
          owner: this,
        );
  Future<void> confirm() => isReleased(this)
      ? Future.error(released)
      : NativeTransport.instance.call(
          41,
          handleId(this),
          null,
          (r) {},
          owner: this,
        );
  Future<void> cancel({required bool mismatch}) => isReleased(this)
      ? Future.value()
      : NativeTransport.instance.call(
          42,
          handleId(this),
          WireWriter()..boolean(mismatch),
          (r) {},
          owner: this,
        );
}
