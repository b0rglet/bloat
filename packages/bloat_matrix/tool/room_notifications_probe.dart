// Disposable room mute settings through the public production ABI. Account
// credentials and expected event IDs arrive only through the private pipe.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

class _ProbeFailure implements Exception {
  const _ProbeFailure(this.check);
  final String check;
}

void _check(bool condition, String name) {
  if (!condition) throw _ProbeFailure(name);
}

void _report(Map<String, Object?> fields) =>
    writeProbeRecord('bloat_room_notifications', fields);

class _ObservedSession {
  _ObservedSession(this.session, this.roomId, {this.notifications}) {
    if (notifications != null) {
      _notifications = session.watchNotifications().listen((value) {
        if (value.roomId == roomId) notifications!.add(value.eventId);
      }, onError: _failed);
    }
    _rooms = session.watchRooms().listen((update) {
      status = update.status;
      room = update.rooms.where((value) => value.id == roomId).firstOrNull;
      firstRoom ??= room;
    }, onError: _failed);
  }

  final ChatSession session;
  final String roomId;
  final Set<String>? notifications;
  late final StreamSubscription<RoomUpdate> _rooms;
  StreamSubscription<IncomingNotification>? _notifications;
  StreamSubscription<TimelineUpdate>? _timeline;
  SyncStatus? status;
  RoomSummary? room, firstRoom;
  List<TimelineMessage> messages = [];
  Object? error;
  int revision = 0;

  void _failed(Object value) => error = value;

  void watchTimeline() {
    _timeline = session
        .watchTimeline(roomId: roomId, subscriptionId: 1)
        .listen((value) => messages = value.messages, onError: _failed);
  }

  Future<void> setMuted(bool muted) async {
    final change = await session
        .setRoomMuted(roomId: roomId, muted: muted)
        .timeout(const Duration(seconds: 45));
    _check(
      change.room?.id == roomId &&
          change.room?.notificationMode != null &&
          (change.room!.notificationMode == RoomNotificationMode.muted) ==
              muted &&
          change.revision > revision,
      'confirmed_mode_and_revision',
    );
    revision = change.revision;
  }

  Future<void> close() async {
    try {
      await _timeline?.cancel();
      await _notifications?.cancel();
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
  _ObservedSession? owner, observer;
  var passed = false;
  Future<Map<String, dynamic>> read(String check) async {
    _check(await input.moveNext().timeout(const Duration(seconds: 60)), check);
    return jsonDecode(input.current) as Map<String, dynamic>;
  }

  Future<void> until(bool Function() ready, String check) => waitForProbe(
    ready,
    timeout: const Duration(seconds: 60),
    interval: const Duration(milliseconds: 25),
    failed: () => owner?.error != null || observer?.error != null,
    failure: () => _ProbeFailure(check),
  );

  try {
    final c = await read('configuration');
    final server = Uri.parse(c['server'] as String);
    final observerServer = Uri.parse(c['observerServer'] as String);
    _check(
      [server, observerServer].every(
            (value) => value.scheme == 'http' && value.host == '127.0.0.1',
          ) &&
          !await Directory(c['path'] as String).exists() &&
          !await Directory(c['observerPath'] as String).exists(),
      'disposable_loopback_stores',
    );
    final room = c['room'] as String;
    final notified = <String>{}, mutedEvents = <String>{};
    Future<ChatSession> login({required bool secondary}) => ChatSession.login(
      homeserver: secondary ? observerServer.toString() : server.toString(),
      username: 'alice',
      password: c['password'] as String,
      dataPath: c[secondary ? 'observerPath' : 'path'] as String,
      storeSecret: c[secondary ? 'observerSecret' : 'secret'] as String,
    );
    owner = _ObservedSession(
      await login(secondary: false),
      room,
      notifications: notified,
    );
    observer = _ObservedSession(await login(secondary: true), room);
    await until(
      () =>
          owner!.status == SyncStatus.online &&
          observer!.status == SyncStatus.online &&
          owner.room?.notificationMode != null &&
          observer.room?.notificationMode != null,
      'initial_modes',
    );
    _check(owner.room!.encrypted && observer.room!.encrypted, 'encrypted_room');
    await owner.session.recoverKeys(recoveryKey: c['recovery'] as String);
    owner.watchTimeline();
    final view = await owner.session.createTimelineView();
    try {
      var rejected = false;
      try {
        await view
            .setRoomMuted(roomId: room, muted: true)
            .timeout(const Duration(seconds: 10));
      } on CoreError catch (error) {
        rejected = error.kind == CoreErrorKind.invalidInput;
      }
      _check(rejected, 'side_view_cannot_change_account_rules');
    } finally {
      try {
        await view.shutdown().timeout(const Duration(seconds: 15));
      } finally {
        view.dispose();
      }
    }

    Future<void> syncedMode(bool muted) => until(
      () => [owner!, observer!].every(
        (value) =>
            value.room?.notificationMode != null &&
            (value.room!.notificationMode == RoomNotificationMode.muted) ==
                muted,
      ),
      muted ? 'synced_muted' : 'synced_unmuted',
    );

    Future<void> message(String stage, {required bool muted}) async {
      _report({'stage': stage});
      final expected = await read('${stage}_expected');
      final event = expected['event'] as String;
      await until(
        () => owner!.messages.any(
          (value) =>
              value.eventId == event &&
              value.kind == MessageKind.text &&
              value.body == expected['body'],
        ),
        '${stage}_decrypted_delivery',
      );
      if (muted) {
        mutedEvents.add(event);
        // Delivery is a positive sync fence; retain the IDs through subsequent
        // unmute and fresh-notification checks to detect delayed delivery too.
        await Future<void>.delayed(const Duration(seconds: 1));
        _check(!notified.contains(event), '${stage}_suppressed');
      } else {
        await until(() => notified.contains(event), '${stage}_notification');
      }
      _check(
        mutedEvents.intersection(notified).isEmpty,
        'muted_events_not_replayed',
      );
    }

    await owner.setMuted(false);
    await syncedMode(false);
    await message('baseline_message', muted: false);
    await owner.setMuted(true);
    await syncedMode(true);
    await message('muted_message', muted: true);
    _report({'stage': 'local_mute_and_remote_sync_passed'});

    await observer.setMuted(false);
    await syncedMode(false);
    await message('remote_unmuted_message', muted: false);
    // A change received from the other session has traversed real account-data
    // sync, so reopening tests the durable state rather than a local optimistic
    // acknowledgment that might not have been echoed into storage yet.
    await observer.setMuted(true);
    await syncedMode(true);
    final saved = await owner.session.sessionRecord();
    final previous = owner;
    owner = null;
    await previous.close();
    owner = _ObservedSession(
      await ChatSession.restore(
        homeserver: server.toString(),
        sessionJson: saved.sessionJson,
        dataPath: c['path'] as String,
        storeSecret: c['secret'] as String,
      ),
      room,
      notifications: notified,
    );
    await until(() => owner!.firstRoom != null, 'restored_cached_room');
    _check(
      owner.firstRoom!.notificationMode == RoomNotificationMode.muted,
      'restored_cached_mute',
    );
    _check(
      (await owner.session.sessionRecord()).deviceId == saved.deviceId,
      'restored_same_device',
    );
    await until(() => owner!.status == SyncStatus.online, 'restored_online');
    await syncedMode(true);
    owner.watchTimeline();
    await message('restored_muted_message', muted: true);
    await owner.setMuted(false);
    await syncedMode(false);
    await message('restored_unmuted_message', muted: false);
    _report({'stage': 'remote_changes_and_persistence_passed'});

    _report({'stage': 'disconnect_owner'});
    _check((await read('disconnect_ack'))['online'] == false, 'disconnect_ack');
    var muteCompleted = false;
    // Attach both handlers immediately: sending or its deadline may fail
    // before the concurrent settings operation returns its expected error.
    final pendingMute = owner.session
        .setRoomMuted(roomId: room, muted: true)
        .then<Object?>(
          (_) {
            muteCompleted = true;
            return null;
          },
          onError: (Object error) {
            muteCompleted = true;
            return error;
          },
        );
    _report({'stage': 'pending_mute_request'});
    _check(
      (await read('pending_mute_ack'))['requestSeen'] == true && !muteCompleted,
      'mute_request_in_flight',
    );
    final queuedBody = c['queuedBody'] as String;
    await owner.session
        .sendText(roomId: room, body: queuedBody)
        .timeout(const Duration(seconds: 2));
    _check(!muteCompleted, 'send_enqueued_during_mute');
    final failure = await pendingMute.timeout(const Duration(seconds: 45));
    _check(
      failure is CoreError &&
          failure.kind == CoreErrorKind.network &&
          failure.retryable,
      'offline_mute_retryable',
    );
    _check(
      owner.room?.notificationMode != null &&
          owner.room!.notificationMode != RoomNotificationMode.muted &&
          observer.room?.notificationMode != RoomNotificationMode.muted,
      'failed_mute_not_confirmed',
    );
    _report({'stage': 'reconnect_owner'});
    _check((await read('reconnect_ack'))['online'] == true, 'reconnect_ack');
    await until(() => owner!.status == SyncStatus.online, 'reconnected');
    _report({'stage': 'queued_owner_delivery'});
    _check(
      (await read('queued_send_delivery'))['delivered'] == true,
      'queued_send_delivered',
    );
    await owner.setMuted(true);
    await syncedMode(true);
    await owner.setMuted(false);
    await syncedMode(false);
    _check(
      mutedEvents.intersection(notified).isEmpty,
      'muted_events_not_replayed',
    );
    _report({'stage': 'offline_failure_and_retry_passed'});
    passed = true;
  } catch (error) {
    _report({
      'passed': false,
      'category': probeErrorCategory(error),
      if (error is _ProbeFailure) 'detail': error.check,
    });
  } finally {
    for (final active in [owner, observer]) {
      try {
        await active?.close();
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
    _report({'passed': passed});
    if (!passed) exitCode = 1;
  }
}
