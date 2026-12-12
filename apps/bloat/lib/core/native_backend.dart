import 'dart:async';
import 'dart:io';

import 'media_backend.dart';
import 'mobile_push.dart';
import 'maintenance_backend.dart';

import 'package:flutter/foundation.dart';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;

import '../platform/session_vault.dart';
import '../platform/account_registry.dart';
import '../platform/session_persistence.dart';
import '../platform/secure_storage_help.dart';
import '../platform/logout_intent.dart';
import '../platform/desktop_services.dart';
import '../platform/workspace_store.dart';
import 'account_backend.dart';
import 'account_lifecycle.dart';
import 'call_backend.dart';
import 'chat_backend.dart';
import 'thread_backend.dart';
import 'warm_rooms_backend.dart';
import 'message_history_backend.dart';
import 'thread_names.dart';
import 'event_navigation_backend.dart';
import 'models.dart';
import 'native_model_adapters.dart';
import 'native_account_opening.dart';
import 'workspace.dart';
import 'room_management_backend.dart';
import 'room_notification_backend.dart';
import 'room_directory_backend.dart';
import 'read_state.dart';
import 'message_actions_backend.dart';
import 'reaction_details_backend.dart';
import 'poll_backend.dart';
import 'sticker_backend.dart';
import 'native_account_profile.dart';
import 'native_room_features.dart';
import 'native_history.dart';
import 'profile_time_zones.dart';

class NativeBackend
    with NativeAccountProfile, NativeRoomFeatures, NativeHistory
    implements
        ChatBackend,
        AccountBackend,
        DeviceVerificationUpdates,
        UserVerificationBackend,
        SessionPersistenceBackend,
        CheckedShutdownBackend,
        ProcessExitBackend,
        SignOutIntentBackend,
        NotificationBackend,
        MobilePushBackend,
        WorkspaceBackend,
        RoomManagementBackend,
        RoomNotificationBackend,
        RoomDirectoryBackend,
        PagedRoomDirectoryBackend,
        PagedDevicesBackend,
        ReactionDetailsBackend,
        ReadStateBackend,
        MessageActionsBackend,
        LatestEditBackend,
        PollBackend,
        StickerBackend,
        MediaBackend,
        MediaTransferBackend,
        RevisionedMediaBackend,
        ImageThumbnailBackend,
        EventNavigationBackend,
        ThreadBackend,
        ThreadNamesBackend,
        ThreadOverviewBackend,
        ConcurrentTimelineBackend,
        WarmRoomsBackend,
        EditHistoryBackend,
        DeletedMessagesBackend,
        PresenceBackend,
        ProfileTimeZoneBackend,
        ThreadMediaBackend,
        MediaHistoryBackend,
        IncomingVerificationBackend,
        MaintenanceBackend,
        SearchIndexStatusBackend,
        PagedCachedSearchBackend,
        ThreadCachedSearchBackend,
        CallBackend {
  NativeBackend._(
    this._session,
    this._account,
    this._vault,
    this._workspaceStore,
    this.initialWorkspace, {
    bool timelineOnly = false,
  }) : _timelineOnly = timelineOnly,
       _persistence = SessionPersistence(_account, _vault) {
    if (!timelineOnly) _watchSession();
  }

  @override
  Future<ThreadOverviewPage> listThreads(String roomId, {String? from}) =>
      coreCall(
        () async => toThreadOverviewPage(
          await _session.listThreads(roomId, from: from),
        ),
      );

  @override
  Stream<ThreadName> watchThreadName(String roomId, String rootEventId) =>
      _session
          .watchThreadName(roomId, rootEventId)
          .map(
            (value) => ThreadName(
              name: value.name,
              canRename: value.canRename,
              pendingName: value.pendingName,
              sendFailed: value.sendFailed,
              error: value.error,
            ),
          );

  @override
  Future<void> setThreadName(String roomId, String rootEventId, String name) =>
      coreCall(() => _session.setThreadName(roomId, rootEventId, name));

  @override
  Future<void> updateThreadNameSend(
    String roomId,
    String rootEventId, {
    required bool retry,
  }) => coreCall(
    () => _session.updateThreadNameSend(roomId, rootEventId, retry: retry),
  );

  int? _warmRooms;

  /// Native calls exist on macOS so far; iOS follows once it has been tested
  /// in the simulator. Timeline views share their account's call instead of
  /// joining.
  @override
  bool get canJoinCalls =>
      !_timelineOnly && (Platform.isMacOS || Platform.isIOS);

  @override
  Stream<List<String>> watchRoomCall(String roomId) =>
      mapCoreErrors(_session.watchRoomCall(roomId));

  @override
  Future<JoinedCall> joinCall(String roomId) => coreCall(
    () async => _NativeJoinedCall(
      await _session.joinCall(roomId),
      _account.userId,
      _account.deviceId,
    ),
  );

  @override
  Future<void> setWarmRooms(int rooms) async {
    // A thread pane's view keeps its own small cache.
    if (_timelineOnly || rooms == _warmRooms) return;
    await coreCall(() => _session.setWarmRooms(rooms));
    _warmRooms = rooms;
  }

  @override
  Future<List<MessageVersion>> editHistory(String roomId, String eventId) =>
      coreCall(() async {
        final versions = await _session.editHistory(roomId, eventId);
        return [
          for (final version in versions)
            MessageVersion(
              body: version.body,
              formattedBody: version.formattedBody,
              // A hostile server can send any time; it must not stop the
              // other versions from showing.
              timestamp: matrixTimestamp(version.timestampMs),
            ),
        ];
      });

  bool? _keepDeleted;

  @override
  Future<String?> profileTimeZone(String userId) =>
      coreCall(() => _session.profileTimeZone(userId));

  @override
  Future<void> setProfileTimeZone(String? zone) =>
      coreCall(() => _session.setProfileTimeZone(zone));

  @override
  Future<void> setKeepDeletedMessages(bool keep) async {
    // The account's thread pane views share its setting.
    if (_timelineOnly || keep == _keepDeleted) return;
    // Turning it off stops keeping before erasing, so a failed erase has
    // still changed it: unknown until a call succeeds, the next one is sent.
    _keepDeleted = null;
    await coreCall(() => _session.setKeepDeletedMessages(keep));
    _keepDeleted = keep;
  }

  bool? _sharePresence;

  @override
  Future<void> setSharePresence(bool share) async {
    if (_timelineOnly || share == _sharePresence) return;
    await coreCall(() => _session.setSharePresence(share));
    _sharePresence = share;
  }

  @override
  Future<ChatBackend> createTimelineView() => coreCall(
    () async => NativeBackend._(
      await _session.createTimelineView(),
      _account,
      _vault,
      _workspaceStore,
      initialWorkspace,
      timelineOnly: true,
    ),
  );

  final matrix.ChatSession _session;
  @override
  matrix.ChatSession get profileSession => _session;
  @override
  matrix.ChatSession get roomFeatureSession => _session;
  @override
  matrix.ChatSession get historySession => _session;
  final StoredAccount _account;
  final SessionVault _vault;
  final WorkspaceStore _workspaceStore;
  @override
  final WorkspaceSnapshot initialWorkspace;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) =>
      _workspaceStore.write(value);
  final SessionPersistence _persistence;
  final bool _timelineOnly;
  StreamSubscription<matrix.SessionRecord>? _records;
  bool _closed = false;
  bool _loggingOut = false;
  bool _shutdownPrepared = false;
  bool _shutdownCommitted = false;
  bool _preparingShutdown = false;
  int _recordGeneration = 0;
  Future<void>? _shutdownPreparation;
  Future<void>? _shutdown;
  Future<void>? _processExitPreparation;
  bool _processExitPrepared = false, _processExitCommitted = false;
  LogoutCleanup? _logoutCleanup;

  void _saveRecord(matrix.SessionRecord record) {
    _persistence.update(
      StoredAccount(
        storeId: _account.storeId,
        storeSecret: _account.storeSecret,
        homeserver: record.homeserver,
        userId: record.userId,
        deviceId: record.deviceId,
        sessionJson: record.sessionJson,
      ),
    );
  }

  void _watchSession() {
    if (_timelineOnly || _closed) return;
    final generation = ++_recordGeneration;
    _records = _session.watchSessionRecords().listen(
      (record) {
        if (!_closed &&
            !_loggingOut &&
            !_preparingShutdown &&
            generation == _recordGeneration) {
          _saveRecord(record);
        }
      },
      onError: (Object _) {
        if (_closed ||
            _loggingOut ||
            _preparingShutdown ||
            generation != _recordGeneration) {
          return;
        }
        _persistence.warning.value =
            'Session updates could not be saved. $secureStorageRecovery and check your connection.';
      },
    );
  }

  @override
  Future<void> flushSessionChecked() => _persistence.flushChecked();

  @override
  Future<void> prepareProcessExit() => _processExitPreparation ??=
      _prepareProcessExit().whenComplete(() => _processExitPreparation = null);

  Future<void> _prepareProcessExit() async {
    if (_timelineOnly) {
      throw const ChatFailure('Only the account owner may prepare exit.');
    }
    if (_closed || _processExitPrepared) return;
    _preparingShutdown = true;
    _recordGeneration++;
    final records = _records;
    _records = null;
    try {
      // Drop buffered older records before taking the current SDK snapshot.
      // sessionRecord reads local state; prepareShutdown would wait for refresh.
      await records?.cancel();
      _saveRecord(await _session.sessionRecord());
      await _persistence.flushChecked();
      _processExitPrepared = true;
    } catch (error) {
      // Logout/full teardown can finish while the snapshot request is in
      // flight. There is then no live session left to prepare for process exit.
      if (_closed) return;
      await cancelProcessExit();
      if (error is matrix.CoreError) throw chatFailure(error);
      rethrow;
    }
  }

  @override
  void commitProcessExit() {
    if (_closed) return;
    if (!_processExitPrepared) {
      throw StateError('Process exit requires a checked local session save.');
    }
    // QuitCoordinator starts full shutdown as cleanup without awaiting it.
    // A rotation still in flight is deliberately not an exit dependency.
    _processExitCommitted = true;
  }

  @override
  Future<void> cancelProcessExit() async {
    if (_closed || _processExitCommitted || !_preparingShutdown) return;
    _processExitPrepared = false;
    _preparingShutdown = false;
    _watchSession();
  }

  @override
  Future<void> prepareShutdownChecked() => _shutdownPreparation ??=
      _prepareShutdown().whenComplete(() => _shutdownPreparation = null);

  Future<void> _prepareShutdown() async {
    if (_timelineOnly) {
      throw const ChatFailure('Only the account owner may prepare shutdown.');
    }
    if (_closed || _shutdownPrepared) return;
    _preparingShutdown = true;
    _recordGeneration++;
    final records = _records;
    _records = null;
    try {
      // Ignore/cancel older buffered records before obtaining the SDK barrier.
      await records?.cancel();
      _saveRecord(await _session.prepareShutdown());
      await _persistence.flushChecked();
      _shutdownPrepared = true;
    } catch (error) {
      await cancelShutdown();
      if (error is matrix.CoreError) throw chatFailure(error);
      rethrow;
    }
  }

  @override
  Future<void> cancelShutdown() async {
    if (_closed || _shutdownCommitted || !_preparingShutdown) return;
    try {
      await _session.cancelShutdown();
    } on matrix.CoreError catch (error) {
      throw chatFailure(error);
    } finally {
      _shutdownPrepared = false;
      _preparingShutdown = false;
      if (!_closed) _watchSession();
    }
  }

  @override
  Future<void> commitShutdown() async {
    if (_closed || _shutdownCommitted) return;
    await prepareShutdownChecked();
    try {
      // Release the committed SDK barrier before read/coordinator disposal:
      // pending SDK requests must wake rather than block ownership cleanup.
      await _session.shutdown();
      _shutdownCommitted = true;
    } on matrix.CoreError catch (error) {
      throw chatFailure(error);
    }
  }

  @override
  ValueListenable<String?> get accountWarning => _persistence.warning;

  @override
  String get notificationAccountId => _account.storeId;

  @override
  Future<void> configurePush(
    String appId,
    String key,
    String? gateway, {
    String deviceName = 'Bloat',
    Map<String, Object?> payload = const {},
  }) => coreCall(
    () => _session.configureMobilePush(
      appId: appId,
      pushkey: key,
      accountScope: notificationAccountId,
      gateway: gateway,
      deviceName: deviceName,
      payload: payload,
    ),
  );

  @override
  Future<List<String>> mainEventsReadThrough(
    String room,
    String readThrough,
    List<String> events,
  ) =>
      coreCall(() => _session.mainEventsReadThrough(room, readThrough, events));

  @override
  Stream<IncomingMessageNotification> watchNotifications() =>
      _session.watchNotifications().map(toIncomingNotification);

  @override
  Future<RoomDirectory> roomDirectory(String roomId, {String query = ''}) =>
      coreCall(
        () async =>
            toRoomDirectory(await _session.roomDirectory(roomId, query: query)),
      );
  @override
  Future<RoomDirectory> roomDirectoryPage(
    String roomId, {
    String query = '',
    String? from,
  }) => coreCall(
    () async => toRoomDirectory(
      await _session.roomDirectoryPage(roomId, query: query, from: from),
    ),
  );
  @override
  Future<ReactionDetailsPage> reactionDetails(
    String roomId,
    String rowId, {
    String? from,
  }) => coreCall(() async {
    final page = await _session.reactionDetails(roomId, rowId, from: from);
    return ReactionDetailsPage(
      participants: List.unmodifiable(
        page.participants.map(
          (entry) =>
              ReactionParticipant(key: entry.key, senderId: entry.senderId),
        ),
      ),
      total: page.total,
      nextCursor: page.nextCursor,
    );
  });
  @override
  Future<RoomChange> createPrivateRoom(String name, String topic) =>
      _roomChange(() => _session.createPrivateRoom(name, topic));
  @override
  Future<void> inviteRoomMember(String roomId, String user) =>
      coreCall(() => _session.inviteRoomMember(roomId, user));
  @override
  Future<void> setRoomName(String roomId, String name) =>
      coreCall(() => _session.setRoomName(roomId, name));
  @override
  Future<void> setRoomTopic(String roomId, String topic) =>
      coreCall(() => _session.setRoomTopic(roomId, topic));

  @override
  Future<void> sendAttachmentStream(
    String roomId,
    String name,
    String mime,
    int size,
    Stream<Uint8List> chunks, {
    String? threadRoot,
    String? caption,
  }) => coreCall(
    () => _session.sendAttachmentStream(
      roomId: roomId,
      name: name,
      mime: mime,
      size: size,
      chunks: chunks,
      threadRoot: threadRoot,
      caption: caption,
    ),
  );

  @override
  Stream<Uint8List> downloadAttachmentStream(
    String roomId,
    String messageId,
    String contentRevision,
  ) => mapCoreErrors(
    _session.downloadAttachmentStream(
      roomId: roomId,
      messageId: messageId,
      contentRevision: contentRevision,
    ),
  );

  @override
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) => caption == null
      ? coreCall(
          () => _session.sendAttachment(
            roomId: roomId,
            name: name,
            mime: mime,
            bytes: bytes,
          ),
        )
      : sendAttachmentStream(
          roomId,
          name,
          mime,
          bytes.length,
          Stream.value(bytes),
          caption: caption,
        );
  @override
  Future<Uint8List> downloadAttachment(String roomId, String messageId) =>
      coreCall(
        () => _session.downloadAttachment(roomId: roomId, messageId: messageId),
      );

  @override
  Future<Uint8List?> replyImageThumbnail(
    String roomId,
    String eventId,
    String revision,
  ) => coreCall(() => _session.replyImageThumbnail(roomId, eventId, revision));

  @override
  Future<Uint8List> downloadAttachmentRevision(
    String roomId,
    String messageId,
    String contentRevision,
  ) => coreCall(
    () => _session.downloadAttachment(
      roomId: roomId,
      messageId: messageId,
      contentRevision: contentRevision,
    ),
  );

  @override
  Future<MediaHistoryPage> roomMedia(String roomId, {String? from}) => coreCall(
    () async =>
        toMediaHistoryPage(await _session.roomMedia(roomId, from: from)),
  );

  @override
  Future<void> markRoomRead(String roomId, String eventId) =>
      _session.markRoomRead(roomId: roomId, eventId: eventId);

  @override
  Future<MediaStorageInfo> mediaStorageUsage() => coreCall(
    () async => toMediaStorageInfo(await _session.mediaStorageUsage()),
  );
  @override
  Future<MediaStorageInfo> clearDownloadedMedia() => coreCall(
    () async => toMediaStorageInfo(await _session.clearDownloadedMedia()),
  );
  @override
  Future<List<AccountDeviceInfo>> accountDevices() => coreCall(
    () async => List.unmodifiable(
      (await _session.accountDevices()).map(toAccountDeviceInfo),
    ),
  );
  @override
  Future<AccountDevicePage> accountDevicesPage({String? from}) =>
      coreCall(() async {
        final page = await _session.accountDevicesPage(from: from);
        return AccountDevicePage(
          devices: List.unmodifiable(page.devices.map(toAccountDeviceInfo)),
          total: page.total,
          nextCursor: page.nextCursor,
        );
      });
  @override
  Future<DeviceRemovalAttempt?> beginDeviceRemoval(String id) =>
      coreCall(() async {
        final attempt = await _session.beginDeviceRemoval(id);
        return attempt == null ? null : _NativeDeviceRemovalAttempt(attempt);
      });
  @override
  Stream<SearchIndexStatus> watchSearchIndex() =>
      mapCoreErrors(_session.watchSearchIndex()).map(
        (status) => switch (status) {
          matrix.SearchIndexStatus.ready => SearchIndexStatus.ready,
          matrix.SearchIndexStatus.indexing => SearchIndexStatus.indexing,
          matrix.SearchIndexStatus.retrying => SearchIndexStatus.retrying,
        },
      );

  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
    bool oldestFirst = false,
  }) => mapCachedSearchSnapshots(
    _session.searchCachedMessages(
      query,
      roomId: roomId,
      oldestFirst: oldestFirst,
    ),
  );

  @override
  Stream<CachedSearchSnapshot> searchCachedThread(
    String query,
    String room,
    String root, {
    bool oldestFirst = false,
  }) => mapCachedSearchSnapshots(
    _session.searchCachedMessages(
      query,
      roomId: room,
      threadRoot: root,
      oldestFirst: oldestFirst,
    ),
  );

  @override
  Future<void> nextCachedSearchPage(int searchId) =>
      coreCall(() => _session.nextCachedSearchPage(searchId));

  @override
  Stream<bool> watchDeviceVerification() =>
      mapCoreErrors(_session.watchDeviceVerification());

  @override
  Future<SecurityInfo> securityStatus() =>
      coreCall(() async => toSecurityInfo(await _session.securityStatus()));
  @override
  Stream<List<DeviceVerificationOffer>> watchVerificationOffers() => _session
      .watchVerificationOffers()
      .map((offers) => List.unmodifiable(offers.map(toVerificationOffer)));
  @override
  Future<VerificationSession> acceptVerificationOffer(String id) => coreCall(
    () async => _NativeVerification(await _session.acceptVerificationOffer(id)),
  );
  @override
  Future<void> rejectVerificationOffer(String id) =>
      coreCall(() => _session.rejectVerificationOffer(id));

  @override
  Future<VerificationSession> requestVerification() => coreCall(
    () async => _NativeVerification(await _session.requestDeviceVerification()),
  );
  @override
  Future<VerificationSession> requestUserVerification(String userId) =>
      coreCall(
        () async =>
            _NativeVerification(await _session.requestUserVerification(userId)),
      );
  @override
  Future<void> recoverKeys(String key) =>
      coreCall(() => _session.recoverKeys(recoveryKey: key));
  @override
  Future<String> enableRecovery() => coreCall(_session.enableKeyRecovery);

  static Future<void> initialize() => NativeAccountOpening.initialize();

  static Future<void> removeSavedSignIn({
    required SessionVault vault,
    String? storageRoot,
  }) => NativeAccountOpening.removeSavedSignIn(
    vault: vault,
    storageRoot: storageRoot,
  );

  static Future<NativeBackend> _adopt(OpenedNativeAccount opened) =>
      coreCall(() async {
        try {
          return NativeBackend._(
            opened.session,
            opened.account,
            opened.vault,
            opened.workspaceStore,
            opened.initialWorkspace,
          );
        } catch (_) {
          await opened.closeAfterFailedAdoption();
          rethrow;
        }
      });

  static Future<NativeBackend?> restore({
    SessionVault? vault,
    AccountRegistry registry = const AccountRegistry(),
    String? storageRoot,
  }) async {
    final opened = await NativeAccountOpening.restore(
      vault: vault,
      registry: registry,
      storageRoot: storageRoot,
    );
    return opened == null ? null : await _adopt(opened);
  }

  static Future<NativeBackend> login({
    required String homeserver,
    required String username,
    required String password,
    SessionVault? vault,
    AccountRegistry registry = const AccountRegistry(),
    String? storageRoot,
  }) async => _adopt(
    await NativeAccountOpening.login(
      homeserver: homeserver,
      username: username,
      password: password,
      vault: vault,
      registry: registry,
      storageRoot: storageRoot,
    ),
  );

  @override
  String get userId => _account.userId;
  @override
  bool get isPreview => false;

  Future<RoomChange> _roomChange(Future<matrix.RoomChange> Function() action) =>
      coreCall(() async => toRoomChange(await action()));

  @override
  Future<RoomChange> advanceReadState(
    String roomId,
    String seenEventId,
    String? fullyReadEventId,
    bool sharePublic,
  ) => _roomChange(
    () => _session.advanceReadState(
      roomId: roomId,
      seenEventId: seenEventId,
      fullyReadEventId: fullyReadEventId,
      sharePublic: sharePublic,
    ),
  );
  @override
  Future<RoomChange> setRoomUnread(String roomId, bool unread) =>
      _roomChange(() => _session.setRoomUnread(roomId: roomId, unread: unread));

  @override
  Future<RoomChange> setRoomMuted(String roomId, bool muted) =>
      _roomChange(() => _session.setRoomMuted(roomId: roomId, muted: muted));

  @override
  Future<RoomChange> startDirectMessage(String user) =>
      _roomChange(() => _session.startDirectMessage(user: user));
  @override
  Future<RoomChange> joinRoom(String target) =>
      _roomChange(() => _session.joinRoom(target: target));
  @override
  Future<RoomChange> acceptInvitation(String roomId) =>
      _roomChange(() => _session.acceptInvitation(roomId: roomId));
  @override
  Future<RoomChange> declineInvitation(String roomId) =>
      _roomChange(() => _session.declineInvitation(roomId: roomId));
  @override
  Future<RoomChange> leaveRoom(String roomId) =>
      _roomChange(() => _session.leaveRoom(roomId: roomId));

  @override
  Stream<RoomListUpdate> watchRooms() =>
      mapCoreErrors(_session.watchRooms()).map(toRoomListUpdate);

  @override
  Stream<TimelineBatch> watchThread(
    String roomId,
    int subscriptionId,
    String rootEventId, {
    String? eventId,
  }) => _mapTimeline(
    _session.watchTimeline(
      roomId: roomId,
      subscriptionId: subscriptionId,
      threadRootId: rootEventId,
      eventId: eventId,
    ),
  );

  @override
  Future<void> sendThreadAttachment(
    String roomId,
    String rootEventId,
    String name,
    String mime,
    Uint8List bytes, {
    String? caption,
  }) => caption == null
      ? coreCall(
          () => _session.sendThreadAttachment(
            roomId: roomId,
            rootEventId: rootEventId,
            name: name,
            mime: mime,
            bytes: bytes,
          ),
        )
      : sendAttachmentStream(
          roomId,
          name,
          mime,
          bytes.length,
          Stream.value(bytes),
          threadRoot: rootEventId,
          caption: caption,
        );

  @override
  Future<void> sendThreadText(String roomId, String rootEventId, String body) =>
      coreCall(
        () => _session.sendThreadText(
          roomId: roomId,
          rootEventId: rootEventId,
          body: body,
        ),
      );

  @override
  Future<void> markThreadRead(
    String roomId,
    String rootEventId,
    String eventId,
    bool public,
  ) => coreCall(
    () => _session.markThreadRead(
      roomId: roomId,
      rootEventId: rootEventId,
      eventId: eventId,
      public: public,
    ),
  );

  @override
  Stream<TimelineBatch> watchTimeline(String roomId, int subscriptionId) =>
      _mapTimeline(
        _session.watchTimeline(roomId: roomId, subscriptionId: subscriptionId),
      );

  @override
  Stream<TimelineBatch> watchEvent(
    String roomId,
    int subscriptionId,
    String eventId,
  ) => _mapTimeline(
    _session.watchTimeline(
      roomId: roomId,
      subscriptionId: subscriptionId,
      eventId: eventId,
    ),
  );

  Stream<TimelineBatch> _mapTimeline(Stream<matrix.TimelineUpdate> updates) =>
      mapTimelineUpdates(updates, userId: userId);

  @override
  Future<void> closeTimeline(int subscriptionId) =>
      coreCall(() => _session.closeTimeline(subscriptionId: subscriptionId));

  @override
  Future<bool> loadEarlier(int subscriptionId) =>
      coreCall(() => _session.loadEarlier(subscriptionId: subscriptionId));

  @override
  Future<bool> loadNewer(int subscriptionId) =>
      coreCall(() => _session.loadNewer(subscriptionId: subscriptionId));

  @override
  Future<({String? eventId, String? next})> latestEditPage(
    String room, {
    String? threadRoot,
    String? from,
  }) => coreCall(
    () => _session.latestEditPage(room, threadRoot: threadRoot, from: from),
  );

  @override
  Future<MessageLocation> resolveMessageLink(String link) => coreCall(
    () async => toMessageLocation(await _session.resolveMessageLink(link)),
  );

  @override
  Future<void> createPoll(
    String roomId,
    String question,
    List<String> answers, {
    int maxSelections = 1,
    bool hideResults = false,
    String? threadRootId,
  }) => coreCall(
    () => _session.createPoll(
      roomId: roomId,
      question: question,
      answers: answers,
      maxSelections: maxSelections,
      hideResults: hideResults,
      threadRootId: threadRootId,
    ),
  );

  @override
  Future<void> votePoll(
    String roomId,
    String messageId,
    List<String> answers,
  ) => coreCall(
    () => _session.votePoll(
      roomId: roomId,
      messageId: messageId,
      answers: answers,
    ),
  );

  @override
  Future<void> endPoll(String roomId, String messageId) =>
      coreCall(() => _session.endPoll(roomId: roomId, messageId: messageId));

  @override
  Future<StickerCatalogChoice> stickerPacks(String roomId) =>
      coreCall(() async {
        final catalog = await _session.stickerPacks(roomId);
        return (
          packs: [
            for (final pack in catalog.packs)
              StickerPackChoice(
                id: pack.id,
                name: pack.name,
                stickers: [
                  for (final sticker in pack.stickers)
                    StickerChoice(
                      shortcode: sticker.shortcode,
                      body: sticker.body,
                      url: sticker.url,
                    ),
                ],
              ),
          ],
          notices: catalog.notices,
        );
      });

  @override
  Future<Uint8List?> stickerThumbnail(String roomId, String url) =>
      coreCall(() => _session.stickerThumbnail(roomId, url));

  @override
  Future<void> sendSticker(
    String roomId,
    String packId,
    String shortcode, {
    required String expectedUrl,
    String? threadRootId,
  }) => coreCall(
    () => _session.sendSticker(
      roomId: roomId,
      packId: packId,
      shortcode: shortcode,
      expectedUrl: expectedUrl,
      threadRootId: threadRootId,
    ),
  );

  @override
  Future<void> sendText(String roomId, String body) =>
      coreCall(() => _session.sendText(roomId: roomId, body: body));

  @override
  Future<void> retryMessage(String roomId, String transactionId) => coreCall(
    () => _session.retryMessage(roomId: roomId, transactionId: transactionId),
  );

  @override
  Future<void> replyMessage(String roomId, String messageId, String body) =>
      coreCall(
        () => _session.replyMessage(
          roomId: roomId,
          messageId: messageId,
          body: body,
        ),
      );
  @override
  Future<void> editMessage(String roomId, String messageId, String body) =>
      coreCall(
        () => _session.editMessage(
          roomId: roomId,
          messageId: messageId,
          body: body,
        ),
      );
  @override
  Future<void> toggleReaction(String roomId, String messageId, String key) =>
      coreCall(
        () => _session.toggleReaction(
          roomId: roomId,
          messageId: messageId,
          key: key,
        ),
      );
  @override
  Future<void> redactMessage(String roomId, String messageId) => coreCall(
    () => _session.redactMessage(roomId: roomId, messageId: messageId),
  );
  @override
  Future<void> cancelMessage(String roomId, String transactionId) => coreCall(
    () => _session.cancelMessage(roomId: roomId, transactionId: transactionId),
  );
  @override
  Future<void> fetchReplyDetails(String roomId, String messageId) => coreCall(
    () => _session.fetchReplyDetails(roomId: roomId, messageId: messageId),
  );

  @override
  Future<void> markSignOutIntent() =>
      LogoutIntent(File('${_workspaceStore.file.parent.path}/logout.intent.v1'))
          .begin();

  @override
  Future<void> logout() async {
    if (_closed) {
      if (_logoutCleanup case final cleanup?) {
        await cleanup.run();
      } else {
        await _vault.delete();
      }
      return;
    }
    final intent = LogoutIntent(
      File('${_workspaceStore.file.parent.path}/logout.intent.v1'),
    );
    // Record the user's decision before Keychain or network work can stall.
    // Restart may finish revocation, but must never reopen chat automatically.
    await markSignOutIntent();
    _loggingOut = true;
    try {
      await _vault.preserveStoreKey(_account);
      await _persistence.flushChecked();
      await _session.logout();
    } catch (_) {
      _loggingOut = false;
      // A refresh may have rotated tokens while logout was in flight. Retain the
      // live session on failure; the original stream is still subscribed.
      try {
        _saveRecord(await _session.sessionRecord());
      } catch (_) {
        // The token stream remains subscribed if its current snapshot is unavailable.
      }
      throw const PendingSignOutFailure();
    }
    // Native logout cancels the owner. Awaiting this stream first would wait
    // indefinitely when no token update arrives.
    _closed = true;
    final cleanup = LogoutCleanup([
      intent.revoked,
      () async {
        await _records?.cancel();
      },
      () async {
        _session.dispose();
      },
      () async {
        await _persistence.discard();
        await _vault.delete();
      },
    ], onComplete: intent.clear);
    _logoutCleanup = cleanup;
    await cleanup.run();
    // Retain the crypto store and its archived key until export/cache controls
    // are implemented. The active login token is removed.
  }

  @override
  Future<void> shutdown() =>
      _shutdown ??= _shutdownOnce().whenComplete(() => _shutdown = null);

  Future<void> _shutdownOnce() async {
    if (_closed) return;
    if (_timelineOnly) {
      _closed = true;
      try {
        await _session.shutdown();
      } finally {
        await _persistence.discard();
        _session.dispose();
      }
      return;
    }
    if (_processExitCommitted) {
      // Process quit does not await this future. A reopen after commit does,
      // preserving single ownership of the existing encrypted store.
      await _session.shutdown();
      _shutdownCommitted = true;
      // Preserve rotations completed during cleanup if a reopen kept us alive.
      _saveRecord(await _session.sessionRecord());
    } else {
      await commitShutdown();
    }
    // A failure preserves the pending writer and is retryable. On the normal
    // exit path native rotation is already sealed, so no later token can race.
    await _persistence.close();
    _closed = true;
    try {
      await _records?.cancel();
    } finally {
      _session.dispose();
    }
  }
}

class _NativeJoinedCall implements JoinedCall {
  _NativeJoinedCall(this._call, this._userId, this._deviceId);
  final matrix.MatrixCall _call;
  final String _userId, _deviceId;

  @override
  Stream<CallSnapshot> get updates =>
      mapCoreErrors(_call.watch().map(toCallSnapshot));

  @override
  Future<void> setMicrophone(bool on) =>
      coreCall(() => _call.setMicrophone(on));

  @override
  Future<void> setCamera(bool on) => coreCall(() => _call.setCamera(on));

  @override
  Stream<CallVideoSize> showVideo({
    required String userId,
    required String deviceId,
    required CallVideoSource source,
    required int sinkAddress,
  }) => mapCoreErrors(
    _call
        .showVideo(
          userId: userId,
          deviceId: deviceId,
          source: switch (source) {
            CallVideoSource.camera => matrix.VideoSource.camera,
            CallVideoSource.screen => matrix.VideoSource.screen,
          },
          sinkAddress: sinkAddress,
        )
        .map((size) => CallVideoSize(size.width, size.height, size.rotation)),
  );

  @override
  Stream<CallVideoSize> showOwnCamera(int sinkAddress) => showVideo(
    userId: _userId,
    deviceId: _deviceId,
    source: CallVideoSource.camera,
    sinkAddress: sinkAddress,
  );

  @override
  Future<bool> previewScreen() => coreCall(_call.previewScreen);

  @override
  Future<void> shareScreen() => coreCall(_call.shareScreen);

  @override
  Future<void> stopScreen() => coreCall(_call.stopScreen);

  @override
  Stream<CallVideoSize> showOwnScreen(int sinkAddress) => showVideo(
    userId: _userId,
    deviceId: _deviceId,
    source: CallVideoSource.screen,
    sinkAddress: sinkAddress,
  );

  @override
  Future<void> leave() => coreCall(_call.leave);

  @override
  void dispose() => _call.dispose();
}

class _NativeDeviceRemovalAttempt implements DeviceRemovalAttempt {
  _NativeDeviceRemovalAttempt(this._attempt);
  final matrix.DeviceRemovalAttempt _attempt;

  @override
  Future<void> submitPassword(String password) =>
      coreCall(() => _attempt.submitPassword(password));

  @override
  void dispose() => _attempt.dispose();
}

class _NativeVerification implements VerificationSession {
  _NativeVerification(this.session);
  final matrix.DeviceVerification session;
  @override
  Stream<VerificationState> watch() =>
      mapCoreErrors(session.watch().map(toVerificationState));
  @override
  Future<void> confirm() => coreCall(session.confirm);

  @override
  Future<void> cancel({bool mismatch = false}) =>
      coreCall(() => session.cancel(mismatch: mismatch));
}

class BrowserLoginAttempt {
  BrowserLoginAttempt({
    DesktopServices desktop = const DesktopServices(),
    String? storageRoot,
    SessionVault? vault,
    AccountRegistry registry = const AccountRegistry(),
  }) : _attempt = NativeBrowserLoginAttempt(
         desktop: desktop,
         storageRoot: storageRoot,
         vault: vault,
         registry: registry,
       );

  final NativeBrowserLoginAttempt _attempt;
  DesktopServices get desktop => _attempt.desktop;
  String? get storageRoot => _attempt.storageRoot;
  SessionVault get vault => _attempt.vault;
  ValueListenable<bool> get canCancel => _attempt.canCancel;
  Future<void> cancel() => _attempt.cancel();
  void dispose() => _attempt.dispose();

  Future<NativeBackend> start({
    required String homeserver,
    String? clientId,
    bool privateBrowser = false,
  }) async => NativeBackend._adopt(
    await _attempt.start(
      homeserver: homeserver,
      clientId: clientId,
      privateBrowser: privateBrowser,
    ),
  );
}
