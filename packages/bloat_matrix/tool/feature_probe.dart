// New feature workflows through the production ABI. Only fresh loopback
// accounts/stores are accepted; credentials arrive through the private pipe.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

class _Failure implements Exception {
  const _Failure(this.check);
  final String check;
}

void _check(bool condition, String check) {
  if (!condition) throw _Failure(check);
}

void _report(Map<String, Object?> value) =>
    writeProbeRecord('bloat_features', value);

class _Observed {
  _Observed(this.session) {
    _rooms = session.watchRooms().listen((value) {
      status = value.status;
      rooms = value.rooms;
    }, onError: (Object value) => error = value);
  }
  final ChatSession session;
  late final StreamSubscription<RoomUpdate> _rooms;
  StreamSubscription<TimelineUpdate>? _timeline;
  SyncStatus? status;
  List<RoomSummary> rooms = [];
  List<TimelineMessage> messages = [];
  Object? error;

  void watch(String room) {
    _timeline = session
        .watchTimeline(roomId: room, subscriptionId: 1)
        .listen(
          (value) => messages = value.messages,
          onError: (Object value) => error = value,
        );
  }

  Future<void> close() async {
    try {
      await _timeline?.cancel();
      await _rooms.cancel();
    } finally {
      try {
        await session.shutdown().timeout(const Duration(seconds: 15));
      } finally {
        session.dispose();
      }
    }
  }
}

Future<void> main() async {
  final input = StreamIterator(probeInputLines());
  final sessions = <_Observed>[];
  var passed = false;
  Future<Map<String, dynamic>> read(String check) async {
    _check(await input.moveNext().timeout(const Duration(seconds: 60)), check);
    return jsonDecode(input.current) as Map<String, dynamic>;
  }

  Future<void> until(bool Function() ready, String check) => waitForProbe(
    ready,
    timeout: const Duration(seconds: 60),
    interval: const Duration(milliseconds: 30),
    failed: () => sessions.any((session) => session.error != null),
    failure: () => _Failure(check),
  );

  Future<void> eventually(Future<bool> Function() ready, String check) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!await ready()) {
      _check(DateTime.now().isBefore(deadline), check);
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<void> invalid(Future<Object?> Function() action, String check) async {
    try {
      await action().timeout(const Duration(seconds: 15));
    } on CoreError catch (error) {
      _check(error.kind == CoreErrorKind.invalidInput, check);
      return;
    }
    throw _Failure(check);
  }

  try {
    final c = await read('configuration');
    for (final key in [
      'server',
      'freshServer',
      'ownerServer',
      'partialServer',
    ]) {
      final uri = Uri.parse(c[key] as String);
      _check(uri.scheme == 'http' && uri.host == '127.0.0.1', 'loopback_only');
    }
    for (final key in ['path', 'freshPath', 'partialPath']) {
      _check(!await Directory(c[key] as String).exists(), 'fresh_stores');
    }
    final password = c['password'] as String;
    Future<_Observed> login(
      String user,
      String path,
      String secret, {
      String? server,
    }) async {
      final observed = _Observed(
        await ChatSession.login(
          homeserver: server ?? c['server'] as String,
          username: user,
          password: password,
          dataPath: c[path] as String,
          storeSecret: c[secret] as String,
        ),
      );
      sessions.add(observed);
      await until(() => observed.status == SyncStatus.online, '${user}_online');
      return observed;
    }

    _report({'stage': 'fresh_account_profile'});
    var fresh = await login(
      'fresh',
      'freshPath',
      'freshSecret',
      server: c['freshServer'] as String,
    );
    var security = await fresh.session.securityStatus();
    _check(
      !security.hasIdentity && security.canInitialize,
      'fresh_setup_available',
    );
    await fresh.session.setProfileName('Feature probe display name');
    await fresh.session.setDeviceName('Feature probe device');
    await fresh.session.setProfileAvatar(
      'image/png',
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGPQmjABAAIyAUs9rAI+AAAAAElFTkSuQmCC',
      ),
    );
    final profile = await fresh.session.accountProfile();
    _check(
      profile.displayName == 'Feature probe display name' &&
          profile.deviceName == 'Feature probe device' &&
          profile.hasAvatar,
      'profile_updates',
    );
    _report({'stage': 'set_space_avatar'});
    _check((await read('space_avatar_set'))['set'] == true, 'space_avatar_set');
    await fresh.session.setProfileAvatar('', Uint8List(0));
    _check(!(await fresh.session.accountProfile()).hasAvatar, 'remove_avatar');
    _report({'stage': 'fresh_encryption_setup'});
    final initialized = await fresh.session.initializeEncryption();
    _check(
      !initialized || c['requirePasswordUiaa'] != true,
      'simulated_uiaa_requires_password',
    );
    if (!initialized) {
      security = await fresh.session.securityStatus();
      _check(
        !security.hasIdentity && security.canInitialize,
        'cancelled_setup_remains_available',
      );
      final saved = await fresh.session.sessionRecord();
      sessions.remove(fresh);
      await fresh.close();
      fresh = _Observed(
        await ChatSession.restore(
          homeserver: c['freshServer'] as String,
          sessionJson: saved.sessionJson,
          dataPath: c['freshPath'] as String,
          storeSecret: c['freshSecret'] as String,
        ),
      );
      sessions.add(fresh);
      await until(() => fresh.status == SyncStatus.online, 'fresh_restored');
      security = await fresh.session.securityStatus();
      _check(
        !security.hasIdentity && security.canInitialize,
        'cancelled_setup_reopens',
      );
      var rejected = false;
      try {
        await fresh.session.initializeEncryption(password: '$password-wrong');
      } on CoreError {
        rejected = true;
      }
      _check(rejected, 'wrong_setup_password_rejected');
      security = await fresh.session.securityStatus();
      _check(
        !security.hasIdentity && security.canInitialize,
        'wrong_password_setup_retryable',
      );
      _check(
        await fresh.session.initializeEncryption(password: password),
        'fresh_setup_completed',
      );
      _report({'stage': 'profile_and_cancelled_encryption_setup_passed'});
    } else {
      _report({'stage': 'profile_and_encryption_setup_passed_without_uiaa'});
    }
    await eventually(
      () async => (await fresh.session.securityStatus()).verified,
      'new_device_verified',
    );
    _report({'stage': 'fresh_recovery_setup'});
    final recovery = await fresh.session.enableKeyRecovery();
    _check(recovery.isNotEmpty, 'fresh_recovery_key');
    await eventually(
      () async => (await fresh.session.securityStatus()).recovery == 'enabled',
      'fresh_recovery_enabled',
    );
    final replacement = await fresh.session.rotateRecoveryKey();
    _check(
      replacement.isNotEmpty && replacement != recovery,
      'recovery_key_rotated',
    );
    _check(
      await fresh.session.initializeEncryption(),
      'verified_setup_idempotent',
    );
    security = await fresh.session.securityStatus();
    _check(
      security.verified && security.hasIdentity && !security.canInitialize,
      'recovery_preserves_identity',
    );
    _report({'stage': 'recovery_setup_and_rotation_passed'});

    _report({'stage': 'partial_encryption_setup'});
    final partial = await login(
      'partial',
      'partialPath',
      'partialSecret',
      server: c['partialServer'] as String,
    );
    var partialRejected = false;
    try {
      await partial.session.initializeEncryption(password: password);
    } on CoreError {
      partialRejected = true;
    }
    _check(partialRejected, 'signature_upload_failure_reported');
    security = await partial.session.securityStatus();
    _check(
      security.hasIdentity && security.canInitialize,
      'partial_setup_remains_available',
    );
    _report({'stage': 'resume_partial_setup'});
    _check(
      (await read('partial_setup_ack'))['ready'] == true,
      'signature_upload_restored',
    );
    _check(
      await partial.session.initializeEncryption(password: password),
      'partial_setup_completed',
    );
    await eventually(
      () async => (await partial.session.securityStatus()).verified,
      'partial_device_verified',
    );
    _report({'stage': 'partial_setup_identity_preserved'});
    _check(
      (await read('identity_ack'))['preserved'] == true,
      'published_identity_preserved',
    );

    _report({'stage': 'owner_room_features'});
    final owner = await login(
      'alice',
      'path',
      'secret',
      server: c['ownerServer'] as String,
    );
    final session = owner.session;
    final room = c['room'] as String, publicRoom = c['publicRoom'] as String;
    final bob = c['bob'] as String, other = c['freshUser'] as String;
    await until(
      () => owner.rooms.any((value) => value.id == room),
      'joined_room',
    );
    await session.recoverKeys(recoveryKey: c['recovery'] as String);
    final view = await session.createTimelineView();
    try {
      await invalid(view.accountProfile, 'view_profile_rejected');
      await invalid(view.initializeEncryption, 'view_setup_rejected');
      await invalid(
        () => view.setRoomFavourite(room, true),
        'view_favourite_rejected',
      );
      await invalid(view.ignoredUsers, 'view_ignore_list_rejected');
      await invalid(() => view.publicRooms(''), 'view_discovery_rejected');
      await invalid(
        () => view.loadHistory(room).first,
        'view_history_rejected',
      );
    } finally {
      try {
        await view.shutdown().timeout(const Duration(seconds: 15));
      } finally {
        view.dispose();
      }
    }
    final spaceId = c['space'] as String;
    await until(
      () =>
          owner.rooms.any(
            (r) => r.id == publicRoom && r.latestActivityMs != null,
          ) &&
          owner.rooms.any((r) => r.id == spaceId && r.avatar != null),
      'room_activity_and_avatar_sync',
    );
    final avatar = owner.rooms.firstWhere((r) => r.id == spaceId).avatar!;
    _check(
      (await session.roomThumbnail(spaceId, avatar))?.isNotEmpty == true,
      'space_thumbnail',
    );
    _check(
      await session.roomThumbnail(spaceId, 'mxc://fixture/stale') == null,
      'stale_space_thumbnail',
    );
    final mentions = await session.roomHighlights(publicRoom, cached: false);
    _check(
      mentions.events.any(
        (e) =>
            e.eventId == c['highlight'] &&
            e.sender == bob &&
            e.threadRoot == c['reportEvent'],
      ),
      'historical_thread_highlight',
    );
    _check(
      !mentions.events.any((e) => e.eventId == c['reportEvent']),
      'ordinary_message_excluded',
    );
    await session.setRoomFavourite(room, true);
    await until(
      () => owner.rooms.any((value) => value.id == room && value.favourite),
      'favourite_sync',
    );
    await session.setRoomFavourite(room, false);
    await until(
      () => owner.rooms.any((value) => value.id == room && !value.favourite),
      'unfavourite_sync',
    );
    await session.setUserIgnored(bob, true);
    await session.setUserIgnored(other, true);
    _check(
      (await session.ignoredUsers()).toSet().containsAll([bob, other]),
      'back_to_back_ignore_preserves_users',
    );
    await session.setUserIgnored(bob, false);
    _check(
      !(await session.ignoredUsers()).contains(bob) &&
          (await session.ignoredUsers()).contains(other),
      'unignore_preserves_other',
    );
    await session.setUserIgnored(other, false);
    await invalid(
      () => session.setUserIgnored(c['alice'] as String, true),
      'self_ignore_rejected',
    );
    final permissions = await session.memberActions(publicRoom, bob);
    _check(
      permissions.canKick && permissions.canBan && permissions.canSetPower,
      'owner_moderation_permissions',
    );
    final own = await session.memberActions(publicRoom, c['alice'] as String);
    _check(
      own.own && !own.canKick && !own.canBan && !own.canSetPower,
      'self_moderation_disabled',
    );
    await session.reportMessage(
      publicRoom,
      c['reportEvent'] as String,
      'Disposable local acceptance report',
    );
    final directory = await session.publicRooms('Feature public room');
    final found = directory.rooms
        .where((value) => value.id == publicRoom)
        .firstOrNull;
    _check(
      found != null &&
          found.joined &&
          !found.isSpace &&
          Uri.decodeFull(found.joinTarget).contains(publicRoom),
      'public_directory_immutable_room',
    );
    final joined = await fresh.session.joinRoom(target: found!.joinTarget);
    _check(joined.room?.id == publicRoom, 'directory_uri_joins_displayed_room');
    await eventually(
      () async =>
          (await session.memberActions(publicRoom, other)).membership == 'join',
      'second_member_joined',
    );
    await invalid(
      () =>
          fresh.session.moderateMember(publicRoom, c['alice'] as String, 'ban'),
      'ordinary_member_moderation_rejected',
    );
    _report({'stage': 'hold_role_sync'});
    _check((await read('role_sync_held'))['held'] == true, 'role_sync_held');
    await session.moderateMember(publicRoom, bob, 'role', powerLevel: 50);
    // The fixture withholds sync echoes while both full-state writes run.
    await session.moderateMember(publicRoom, other, 'role', powerLevel: 50);
    _report({'stage': 'release_role_sync'});
    _check(
      (await read('role_sync_released'))['preserved'] == true,
      'consecutive_roles_preserved_on_server',
    );
    await eventually(
      () async =>
          (await session.memberActions(publicRoom, bob)).powerLevel == '50' &&
          (await session.memberActions(publicRoom, other)).powerLevel == '50',
      'consecutive_role_changes_preserved',
    );
    final threadRoot = c['reportEvent'] as String;
    final ownerPermissions = await session
        .watchThreadName(publicRoom, threadRoot)
        .first
        .timeout(const Duration(seconds: 15));
    final moderatorPermissions = await fresh.session
        .watchThreadName(publicRoom, threadRoot)
        .first
        .timeout(const Duration(seconds: 15));
    _check(
      ownerPermissions.error == null &&
          ownerPermissions.canRename &&
          moderatorPermissions.error == null &&
          !moderatorPermissions.canRename,
      'custom_thread_policy_after_role_changes',
    );
    await session.moderateMember(publicRoom, bob, 'role', powerLevel: 0);
    await session.moderateMember(publicRoom, other, 'role', powerLevel: 0);
    await eventually(
      () async =>
          (await session.memberActions(publicRoom, bob)).powerLevel == '0',
      'member_role_synced',
    );
    await session.moderateMember(
      publicRoom,
      bob,
      'ban',
      reason: 'Local acceptance',
    );
    await eventually(
      () async => (await session.memberActions(publicRoom, bob)).canUnban,
      'ban_synced',
    );
    await session.moderateMember(publicRoom, bob, 'unban');
    await eventually(
      () async =>
          (await session.memberActions(publicRoom, bob)).membership == 'leave',
      'unban_synced',
    );
    _report({'stage': 'safety_and_room_organization_passed'});

    final hierarchy = await session.spaceHierarchy(c['space'] as String);
    _check(
      hierarchy.rooms.any(
        (value) =>
            value.id == publicRoom &&
            Uri.decodeFull(value.joinTarget).contains(publicRoom),
      ),
      'space_child_routing',
    );
    _report({'stage': 'public_directory_and_space_passed'});

    owner.watch(room);
    const body = 'Feature **bold** and `code`';
    await session.sendText(roomId: room, body: body);
    await until(
      () => owner.messages.any(
        (value) =>
            value.body == body &&
            value.status == MessageStatus.sent &&
            (value.formattedBody?.contains('<strong>bold</strong>') ?? false) &&
            (value.formattedBody?.contains('<code>code</code>') ?? false),
      ),
      'formatted_send_projection',
    );
    _report({'stage': 'formatted_message_delivered'});
    _check(
      (await read('formatted_peer_ack'))['delivered'] == true,
      'formatted_peer_delivery',
    );
    final encryptedBody = 'Encrypted highlight for ${c['alice']}';
    await until(
      () => owner.messages.any(
        (m) => m.body == encryptedBody && m.eventId != null,
      ),
      'encrypted_highlight_decrypted',
    );
    final encryptedId = owner.messages
        .firstWhere((m) => m.body == encryptedBody)
        .eventId;
    for (final cached in [true, false]) {
      final hits = await session.roomHighlights(room, cached: cached);
      _check(
        hits.events.any(
          (hit) => hit.eventId == encryptedId && hit.sender == bob,
        ),
        cached ? 'encrypted_cached_highlight' : 'encrypted_history_highlight',
      );
    }
    final original = owner.messages.firstWhere((value) => value.body == body);
    const editedBody = 'Feature **edited** and `code`';
    await session.editMessage(
      roomId: room,
      messageId: original.id,
      body: editedBody,
    );
    await until(
      () => owner.messages.any(
        (value) =>
            value.eventId == original.eventId &&
            value.body == editedBody &&
            value.edited,
      ),
      'edited_message_projected',
    );
    _report({'stage': 'account_and_room_notifications'});
    final defaults = await session.notificationDefaults();
    _check(defaults.length == 4, 'four_notification_defaults');
    await session.setNotificationDefault(false, false, !defaults.first);
    _check(
      (await session.notificationDefaults()).first != defaults.first,
      'group_notification_default',
    );
    await session.setNotificationDefault(false, false, defaults.first);
    final previousMode = await session.roomNotificationOverride(publicRoom);
    for (final mode in ['mute', 'mentions', 'all', 'inherit', previousMode]) {
      await session.setNotificationOverride(publicRoom, mode);
      _report({'stage': 'verify_room_notification'});
      _check(
        (await read('server_room_rule'))['mode'] == mode,
        'server_room_notification_$mode',
      );
      // Account-data sync may deliver an intermediate ruleset from the
      // preceding operation before the server's final echo arrives.
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (await session.roomNotificationOverride(publicRoom) != mode) {
        _check(
          DateTime.now().isBefore(deadline),
          'synced_room_notification_$mode',
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }
    }
    await session.changeNotificationKeyword('release train', true);
    _check(
      (await session.notificationKeywords()).contains('release train'),
      'add_keyword',
    );
    await session.changeNotificationKeyword('release train', false);
    _check(
      !(await session.notificationKeywords()).contains('release train'),
      'remove_keyword',
    );

    _report({'stage': 'create_rooms_policy_and_spaces'});
    final destination = (await session.createConversation(
      'Forward destination',
      '',
      true,
      false,
      false,
      'forward-probe',
    )).room!.id;
    final newSpace = (await session.createConversation(
      'Private project Space',
      '',
      false,
      true,
      false,
      '',
    )).room!.id;
    await until(
      () => owner.rooms.any((r) => r.id == newSpace && r.isSpace),
      'space_created',
    );
    await session.setSpaceChild(newSpace, destination, true);
    await until(
      () => owner.rooms.any(
        (r) => r.id == newSpace && r.spaceChildren.contains(destination),
      ),
      'space_child_added',
    );
    await session.setSpaceChild(newSpace, destination, false);
    await until(
      () => owner.rooms.any(
        (r) => r.id == newSpace && !r.spaceChildren.contains(destination),
      ),
      'space_child_removed',
    );
    // Use the isolated private space to verify access-list edits survive
    // separate reads from the homeserver, including a stale editor.
    final originalJoin = (await session.roomPolicy(newSpace)).join;
    await session.changeRoomPolicy(
      newSpace,
      'restrict_to_room',
      originalJoin,
      publicRoom,
    );
    await session.changeRoomPolicy(
      newSpace,
      'add_allowed_room',
      'restricted',
      destination,
    );
    final withBoth = await session.roomPolicy(newSpace);
    _check(
      withBoth.join == 'restricted' &&
          withBoth.allowedRooms.length == 2 &&
          withBoth.allowedRooms.contains(publicRoom) &&
          withBoth.allowedRooms.contains(destination),
      'restricted_allow_list_round_trip',
    );
    await invalid(
      () => session.changeRoomPolicy(newSpace, 'join', originalJoin, 'public'),
      'stale_restricted_policy_rejected',
    );
    await session.changeRoomPolicy(
      newSpace,
      'remove_allowed_room',
      'restricted',
      publicRoom,
    );
    final afterRemoval = await session.roomPolicy(newSpace);
    _check(
      afterRemoval.join == 'restricted' &&
          afterRemoval.allowedRooms.single == destination,
      'restricted_allow_list_remove_one',
    );
    final policy = await session.roomPolicy(publicRoom);
    _check(
      policy.editLevels && policy.notifyRoom && policy.pin,
      'owner_room_policy',
    );
    final oldPinLevel = policy.levels[7],
        newPinLevel = oldPinLevel == '50' ? '70' : '50';
    await session.changeRoomPolicy(publicRoom, 'pin', oldPinLevel, newPinLevel);
    _check(
      (await session.roomPolicy(publicRoom)).levels[7] == newPinLevel,
      'field_only_power_level',
    );
    await invalid(
      () => session.changeRoomPolicy(publicRoom, 'pin', oldPinLevel, '20'),
      'stale_permission_rejected',
    );
    await session.changeRoomPolicy(publicRoom, 'pin', newPinLevel, oldPinLevel);
    await session.setMessagePin(publicRoom, threadRoot, true);
    _check(
      (await session.pinnedMessages(publicRoom)).contains(threadRoot),
      'pinned_remote_event',
    );
    _check(
      (await session.pinPreview(
            publicRoom,
            threadRoot,
          ))?.contains('Disposable report target') ==
          true,
      'pinned_body_preview',
    );
    await session.setMessagePin(publicRoom, threadRoot, false);
    _check(
      !(await session.pinnedMessages(publicRoom)).contains(threadRoot),
      'unpinned_remote_event',
    );

    _report({'stage': 'forward_typing_mentions_emote_and_preview'});
    await fresh.session.joinRoom(
      target: '#forward-probe:${other.split(':').skip(1).join(':')}',
    );
    fresh.watch(destination);
    await session.forwardMessage(room, original.id, destination);
    await until(
      () => fresh.messages.any(
        (m) => m.body == editedBody && m.eventId != original.eventId,
      ),
      'forwarded_current_edited_copy_at_peer',
    );
    const fileName = 'forwarded-fixture.bin';
    final bytes = Uint8List.fromList(List.generate(257, (i) => i % 251));
    await session.sendAttachment(
      roomId: room,
      name: fileName,
      mime: 'application/octet-stream',
      bytes: bytes,
    );
    bool sentFile(TimelineMessage m) =>
        m.attachment?.name == fileName && m.eventId != null;
    await until(() => owner.messages.any(sentFile), 'source_attachment_sent');
    final sourceFile = owner.messages.singleWhere(sentFile);
    _check(sourceFile.attachment!.encrypted, 'source_attachment_encrypted');
    await session.forwardMessage(room, sourceFile.id, destination);
    await until(
      () => fresh.messages.any(sentFile),
      'forwarded_attachment_at_peer',
    );
    final copy = fresh.messages.singleWhere(sentFile);
    _check(
      copy.eventId != sourceFile.eventId && copy.attachment!.encrypted,
      'forwarded_attachment_identity',
    );
    final received = await fresh.session.downloadAttachment(
      roomId: destination,
      messageId: copy.id,
      contentRevision: copy.attachment!.contentRevision,
    );
    _check(
      received.length == bytes.length &&
          received.indexed.every((item) => item.$2 == bytes[item.$1]),
      'forwarded_encrypted_attachment_bytes',
    );
    final typingUpdates = <List<String>>[];
    final typing = fresh.session
        .watchTyping(destination)
        .listen(typingUpdates.add);
    try {
      await session.typingNotice(destination, true);
      await until(
        () => typingUpdates.any((ids) => ids.contains(c['alice'])),
        'peer_typing_visible',
      );
      await session.typingNotice(destination, false);
      await until(() => typingUpdates.last.isEmpty, 'peer_typing_cleared');
    } finally {
      await typing.cancel();
    }
    _check(
      await session.watchSearchIndex().first.timeout(
            const Duration(seconds: 5),
          ) !=
          SearchIndexStatus.retrying,
      'index_status_from_sync_owner',
    );
    final trout = 'slaps $other around a bit with a large trout';
    await session.sendText(roomId: destination, body: '/slap $other');
    await until(
      () => fresh.messages.any((m) => m.body == trout),
      'trout_at_peer',
    );
    final troutId = fresh.messages.firstWhere((m) => m.body == trout).eventId!;
    _report({
      'stage': 'verify_composed_event',
      'room': destination,
      'event': troutId,
      'roomMention': false,
    });
    _check(
      (await read('trout_event'))['verified'] == true,
      'trout_is_matrix_emote',
    );
    final action = 'waves at $other and @room';
    await session.sendText(roomId: destination, body: '/me $action');
    await until(
      () => fresh.messages.any((m) => m.body == action),
      'emote_at_peer',
    );
    final actionId = fresh.messages
        .firstWhere((m) => m.body == action)
        .eventId!;
    _report({
      'stage': 'verify_composed_event',
      'room': destination,
      'event': actionId,
    });
    _check(
      (await read('composed_event'))['verified'] == true,
      'emote_and_matrix_mentions',
    );
    await invalid(
      () => fresh.session.sendText(roomId: destination, body: '@room'),
      'unauthorized_announcement',
    );
    await session.sendText(roomId: destination, body: '//invite literal');
    await until(
      () => fresh.messages.any((m) => m.body == '/invite literal'),
      'escaped_command_at_peer',
    );
    final preview = await session.urlPreview('https://preview.invalid/probe');
    _check(
      preview.title == 'Fixture preview' &&
          preview.description.startsWith('A bounded'),
      'homeserver_preview',
    );
    await invalid(
      () => session.urlPreview('file:///local'),
      'local_url_preview_rejected',
    );
    const removedBody = 'Feature message removed before export';
    await session.sendText(roomId: room, body: removedBody);
    await until(
      () => owner.messages.any(
        (value) =>
            value.body == removedBody && value.status == MessageStatus.sent,
      ),
      'redaction_target_sent',
    );
    final removed = owner.messages.firstWhere(
      (value) => value.body == removedBody,
    );
    await session.redactMessage(roomId: room, messageId: removed.id);
    await until(
      () => owner.messages.any(
        (value) =>
            value.eventId == removed.eventId &&
            value.kind == MessageKind.redacted,
      ),
      'message_redacted',
    );
    final cancelled = StreamIterator(session.loadHistory(room));
    _check(
      await cancelled.moveNext().timeout(const Duration(seconds: 20)),
      'history_initial_progress',
    );
    await cancelled.cancel();
    _check((await coreVersion()).isNotEmpty, 'history_cancel_keeps_transport');
    final progress = await session
        .loadHistory(room, pageLimit: 2)
        .toList()
        .timeout(const Duration(seconds: 60));
    _check(
      progress.isNotEmpty && progress.last.finished,
      'history_load_complete',
    );
    // Timeline local echoes may show an edit/redaction before sync persists it.
    // Require the canonical cached export to converge to the acknowledged edit.
    await eventually(() async {
      final batches = await session
          .exportCachedHistory(room)
          .toList()
          .timeout(const Duration(seconds: 60));
      return batches.isNotEmpty &&
          batches.last.finished &&
          batches
              .expand((value) => value.messages)
              .any((value) => value.body == editedBody) &&
          !batches
              .expand((value) => value.messages)
              .any((value) => value.body == body || value.body == removedBody);
    }, 'cached_history_export');
    final cancelledExport = StreamIterator(session.exportCachedHistory(room));
    _check(
      await cancelledExport.moveNext().timeout(const Duration(seconds: 20)),
      'export_initial_batch',
    );
    await cancelledExport.cancel();
    _check(
      (await session.sessionRecord()).userId == c['alice'],
      'export_cancel_keeps_session',
    );
    _report({'stage': 'formatted_history_export_and_cancellation_passed'});
    passed = true;
  } catch (error) {
    _report({
      'passed': false,
      'category': probeErrorCategory(error),
      if (error is _Failure) 'detail': error.check,
    });
  } finally {
    for (final session in sessions.reversed) {
      try {
        await session.close();
      } catch (error) {
        passed = false;
        _report({
          'passed': false,
          'category': probeErrorCategory(error),
          'detail': 'session_cleanup',
        });
      }
    }
    await input.cancel();
    if (passed) _report({'passed': true});
    exitCode = passed ? 0 : 1;
  }
}
