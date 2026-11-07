import 'dart:async';
import 'dart:io';

import 'media_backend.dart';
import 'maintenance_backend.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:path_provider/path_provider.dart';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;

import '../platform/session_vault.dart';
import '../platform/session_persistence.dart';
import '../platform/logout_intent.dart';
import '../platform/desktop_services.dart';
import '../platform/workspace_store.dart';
import 'account_backend.dart';
import 'account_lifecycle.dart';
import 'chat_backend.dart';
import 'thread_backend.dart';
import 'event_navigation_backend.dart';
import 'models.dart';
import 'native_model_adapters.dart';
import 'workspace.dart';
import 'room_management_backend.dart';
import 'room_directory_backend.dart';
import 'read_state.dart';
import 'message_actions_backend.dart';

class NativeBackend
    implements
        ChatBackend,
        AccountBackend,
        SessionPersistenceBackend,
        CheckedShutdownBackend,
        ProcessExitBackend,
        SignOutIntentBackend,
        NotificationBackend,
        WorkspaceBackend,
        RoomManagementBackend,
        RoomDirectoryBackend,
        ReadStateBackend,
        MessageActionsBackend,
        MediaBackend,
        RevisionedMediaBackend,
        EventNavigationBackend,
        ThreadBackend,
        ThreadOverviewBackend,
        ConcurrentTimelineBackend,
        ThreadMediaBackend,
        MediaHistoryBackend,
        IncomingVerificationBackend,
        MaintenanceBackend,
        CachedSearchBackend {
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
        _persistence.warning.value = 'Session updates could not be saved. Keep Bloat open and check your connection and Keychain.';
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
  Stream<IncomingMessageNotification> watchNotifications() =>
      _session.watchNotifications().map(toIncomingNotification);

  @override
  Future<RoomDirectory> roomDirectory(String roomId, {String query = ''}) =>
      coreCall(
        () async =>
            toRoomDirectory(await _session.roomDirectory(roomId, query: query)),
      );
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
  Future<void> sendAttachment(
    String roomId,
    String name,
    String mime,
    Uint8List bytes,
  ) => coreCall(
    () => _session.sendAttachment(
      roomId: roomId,
      name: name,
      mime: mime,
      bytes: bytes,
    ),
  );
  @override
  Future<Uint8List> downloadAttachment(String roomId, String messageId) =>
      coreCall(
        () => _session.downloadAttachment(roomId: roomId, messageId: messageId),
      );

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
  Future<DeviceRemovalAttempt?> beginDeviceRemoval(String id) =>
      coreCall(() async {
        final attempt = await _session.beginDeviceRemoval(id);
        return attempt == null ? null : _NativeDeviceRemovalAttempt(attempt);
      });
  @override
  Stream<CachedSearchSnapshot> searchCachedMessages(
    String query, {
    String? roomId,
  }) => mapCachedSearchSnapshots(
    _session.searchCachedMessages(query, roomId: roomId),
  );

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
  Future<void> recoverKeys(String key) =>
      coreCall(() => _session.recoverKeys(recoveryKey: key));
  @override
  Future<String> enableRecovery() => coreCall(_session.enableKeyRecovery);

  static Future<void>? _initialization;

  static Future<void> initialize() async {
    try {
      await (_initialization ??= matrix.MatrixSdk.initialize());
    } catch (_) {
      _initialization = null;
      rethrow;
    }
  }

  static Future<String> _dataPath(String storeId, {String? storageRoot}) async {
    final root = storageRoot ?? (await getApplicationSupportDirectory()).path;
    return '$root${Platform.pathSeparator}accounts${Platform.pathSeparator}$storeId';
  }

  static Future<void> _discardUncommittedStore(String path) async {
    try {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      }
    } catch (_) {
      // Preserve the original failure; an undeletable store stays protected.
    }
  }

  static Future<NativeBackend> _open(
    matrix.ChatSession session,
    StoredAccount account,
    SessionVault vault, {
    String? storageRoot,
  }) async {
    final store = WorkspaceStore(
      file: File(
        '${await _dataPath(account.storeId, storageRoot: storageRoot)}/workspace.v1.enc',
      ),
      accountId: account.storeId,
      storeSecret: account.storeSecret,
    );
    try {
      return NativeBackend._(
        session,
        account,
        vault,
        store,
        await store.read(),
      );
    } catch (error, stack) {
      try {
        await session.shutdown();
      } catch (_) {
        // Preserve the original workspace/storage failure.
      } finally {
        session.dispose();
      }
      Error.throwWithStackTrace(error, stack);
    }
  }

  static Future<NativeBackend?> restore({
    SessionVault vault = const SessionVault(),
    String? storageRoot,
  }) async {
    final account = await vault.read();
    if (account == null) return null;
    final path = await _dataPath(account.storeId, storageRoot: storageRoot);
    final intent = LogoutIntent(File('$path/logout.intent.v1'));
    if (await intent.exists) {
      Future<void> finishLogout() async {
        await intent.resume(
          revoke: () async {
            await initialize();
            final session = await matrix.ChatSession.restore(
              homeserver: account.homeserver,
              sessionJson: account.sessionJson,
              dataPath: path,
              storeSecret: account.storeSecret,
            );
            try {
              await session.logout();
            } finally {
              try {
                await session.shutdown();
              } finally {
                session.dispose();
              }
            }
          },
          deleteCredentials: () async {
            // Quit may have interrupted sign-out before its archive write.
            // Retain the local store key before removing its last active copy;
            // a failed archive leaves this cleanup retryable and signed out.
            await vault.preserveStoreKey(account);
            await vault.delete();
          },
        );
      }

      try {
        await finishLogout();
      } catch (_) {
        throw LogoutCleanupFailure(retryCleanup: finishLogout);
      }
      return null;
    }
    await initialize();
    try {
      final session = await matrix.ChatSession.restore(
        homeserver: account.homeserver,
        sessionJson: account.sessionJson,
        dataPath: path,
        storeSecret: account.storeSecret,
      );
      return await _open(session, account, vault, storageRoot: storageRoot);
    } on matrix.CoreError catch (error) {
      throw chatFailure(error);
    }
  }

  static Future<NativeBackend> login({
    required String homeserver,
    required String username,
    required String password,
    SessionVault vault = const SessionVault(),
    String? storageRoot,
  }) async {
    await vault.checkAvailable();
    await initialize();
    final storeId = secureRandomHex(16);
    final secret = secureRandomHex(32);
    matrix.ChatSession? session;
    var persistingAccount = false;
    final path = await _dataPath(storeId, storageRoot: storageRoot);
    try {
      session = await matrix.ChatSession.login(
        homeserver: homeserver,
        username: username,
        password: password,
        dataPath: path,
        storeSecret: secret,
      );
      final record = await session.sessionRecord();
      final account = StoredAccount(
        storeId: storeId,
        storeSecret: secret,
        homeserver: record.homeserver,
        userId: record.userId,
        deviceId: record.deviceId,
        sessionJson: record.sessionJson,
      );
      persistingAccount = true;
      await vault.write(account);
      return await _open(session, account, vault, storageRoot: storageRoot);
    } catch (error) {
      try {
        await session?.shutdown();
      } catch (_) {
        // Preserve the original authentication or storage failure.
      } finally {
        session?.dispose();
      }
      // This path is fresh and random. Before any Keychain write can refer
      // to it, a failed attempt has no user workspace or durable sends to keep.
      if (!persistingAccount) await _discardUncommittedStore(path);
      if (error is matrix.CoreError) throw chatFailure(error);
      rethrow;
    }
  }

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
    Uint8List bytes,
  ) => coreCall(
    () => _session.sendThreadAttachment(
      roomId: roomId,
      rootEventId: rootEventId,
      name: name,
      mime: mime,
      bytes: bytes,
    ),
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
  Future<MessageLocation> resolveMessageLink(String link) => coreCall(
    () async => toMessageLocation(await _session.resolveMessageLink(link)),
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
    await _vault.preserveStoreKey(_account);
    _loggingOut = true;
    try {
      await _persistence.flushChecked();
      await _session.logout();
    } catch (error) {
      _loggingOut = false;
      // A refresh may have rotated tokens while logout was in flight. Retain the
      // live session on failure; the original stream is still subscribed.
      _saveRecord(await _session.sessionRecord());
      if (error is matrix.CoreError) throw chatFailure(error);
      rethrow;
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
  Stream<VerificationState> watch() => session.watch().map(toVerificationState);
  @override
  Future<void> confirm() => coreCall(session.confirm);

  @override
  Future<void> cancel({bool mismatch = false}) =>
      coreCall(() => session.cancel(mismatch: mismatch));
}

class BrowserLoginAttempt {
  BrowserLoginAttempt({
    this.desktop = const DesktopServices(),
    this.storageRoot,
    this.vault = const SessionVault(),
  });
  final DesktopServices desktop;
  final String? storageRoot;
  final SessionVault vault;
  matrix.BrowserSignIn? _auth;
  final _cancellation = SignInCancellation();
  ValueListenable<bool> get canCancel => _cancellation.canCancel;
  void _check() => _cancellation.check();
  void dispose() => _cancellation.dispose();

  Future<void> cancel() async {
    if (!_cancellation.cancel()) return;
    try {
      try {
        await desktop.invoke<void>('cancelAuthentication');
      } finally {
        await _auth?.cancel();
      }
    } catch (_) {
      _cancellation.allowCancellationRetry();
      rethrow;
    }
  }

  Future<NativeBackend> start({
    required String homeserver,
    String? clientId,
  }) async {
    _check();
    await vault.checkAvailable();
    _check();
    await NativeBackend.initialize();
    final storeId = secureRandomHex(16), secret = secureRandomHex(32);
    matrix.ChatSession? session;
    var persistingAccount = false;
    final path = await NativeBackend._dataPath(
      storeId,
      storageRoot: storageRoot,
    );
    try {
      _check();
      _auth = await matrix.BrowserSignIn.begin(
        homeserver: homeserver,
        dataPath: path,
        storeSecret: secret,
        clientId: clientId,
      );
      _check();
      final url = await _auth!.authorizationUrl();
      _check();
      final callback = await desktop.authenticate(url);
      _check();
      return await _cancellation.commit(() async {
        // The callback exchange can already create an authenticated server
        // device. Disabling Cancel only at the later Keychain write loses it.
        session = await _auth!.finish(callbackUrl: callback);
        final record = await session!.sessionRecord();
        final account = StoredAccount(
          storeId: storeId,
          storeSecret: secret,
          homeserver: record.homeserver,
          userId: record.userId,
          deviceId: record.deviceId,
          sessionJson: record.sessionJson,
        );
        persistingAccount = true;
        await vault.write(account);
        return NativeBackend._open(
          session!,
          account,
          vault,
          storageRoot: storageRoot,
        );
      });
    } catch (error) {
      try {
        await session?.shutdown();
      } catch (_) {
        // Preserve the sign-in failure while releasing the native owner.
      } finally {
        session?.dispose();
      }
      if (error is matrix.CoreError) throw chatFailure(error);
      if (error is PlatformException) {
        throw ChatFailure(error.message ?? 'Browser sign-in failed.');
      }
      rethrow;
    } finally {
      _cancellation.finish();
      try {
        await _auth?.cancel();
      } catch (_) {
        // The result/failure above owns the outcome; cancellation is cleanup.
      } finally {
        _auth?.dispose();
        _auth = null;
        if (!persistingAccount) {
          await NativeBackend._discardUncommittedStore(path);
        }
      }
    }
  }
}
