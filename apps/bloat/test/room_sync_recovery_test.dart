import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/notification_coordinator.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'chat_controller_test.dart' show ControlledBackend, firstRoom;
import 'notification_coordinator_test.dart' show TestDesktop;
import 'remove_saved_signin_test.dart' show MemoryStorage;

const _room = '!room:localhost';
const _user = '@me:localhost';
const _missed = 'Sent while the laptop was asleep';

Future<void> _until<T>(
  ValueListenable<T> source,
  bool Function(T) ready,
) async {
  final done = Completer<void>();
  void check() {
    if (!done.isCompleted && ready(source.value)) done.complete();
  }

  source.addListener(check);
  try {
    check();
    await done.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () =>
          throw TimeoutException('Timed out waiting for ${source.runtimeType}'),
    );
  } finally {
    source.removeListener(check);
  }
}

Map<String, Object?> _roomDelta({
  required bool initial,
  bool notification = false,
}) => {
  'next_batch': initial ? 'before-sleep' : 'after-wake',
  'rooms': {
    'join': {
      _room: {
        if (initial)
          'state': {
            'events': [
              {
                'type': 'm.room.create',
                'state_key': '',
                'sender': _user,
                'event_id': r'$create',
                'origin_server_ts': 1,
                'content': {'creator': _user, 'room_version': '10'},
              },
              {
                'type': 'm.room.member',
                'state_key': _user,
                'sender': _user,
                'event_id': r'$join',
                'origin_server_ts': 2,
                'content': {'membership': 'join'},
              },
            ],
          },
        'timeline': {
          'limited': false,
          'events': [
            {
              'type': 'm.room.message',
              'event_id': initial ? r'$read' : r'$missed',
              'sender': initial && !notification ? _user : '@other:localhost',
              'origin_server_ts': initial ? 3 : 4,
              'content': {
                'msgtype': 'm.text',
                'body': initial ? 'Already read' : _missed,
              },
            },
          ],
        },
        'unread_notifications': {
          'notification_count': initial ? 0 : 1,
          'highlight_count': 0,
        },
      },
    },
  },
};

class _RoomWatches extends ControlledBackend {
  final watches = <StreamController<RoomListUpdate>>[];
  @override
  Stream<RoomListUpdate> watchRooms() {
    final watch = StreamController<RoomListUpdate>();
    watches.add(watch);
    return watch.stream;
  }

  void publish(ConnectionStatus status, {int sequence = 0}) => watches.last.add(
    RoomListUpdate(
      rooms: const [firstRoom],
      status: status,
      sequence: sequence,
    ),
  );
}

void main() {
  test(
    'repeated rejections back off, and manual retry restores the same account',
    () => fakeAsync((clock) {
      final backend = _RoomWatches();
      final chat = ChatController(backend)..start();
      backend.publish(ConnectionStatus.expired, sequence: 50);
      clock.flushMicrotasks();
      chat.retryRoomSync(onResume: true);
      chat.start();
      expect(backend.watches, hasLength(1));
      unawaited(backend.watches.last.close());
      clock.flushMicrotasks();
      for (final seconds in [2, 10, 30]) {
        final previous = backend.watches.length;
        clock.elapse(Duration(seconds: seconds - 1));
        expect(backend.watches, hasLength(previous));
        expect(chat.connection.value, ConnectionStatus.reconnecting);
        clock.elapse(const Duration(seconds: 1));
        expect(backend.watches, hasLength(previous + 1));
        backend.publish(ConnectionStatus.expired);
        unawaited(backend.watches.last.close());
        clock.flushMicrotasks();
      }
      expect(chat.connection.value, ConnectionStatus.expired);
      clock.elapse(const Duration(minutes: 10));
      expect(backend.watches, hasLength(4));

      chat.retryRoomSync();
      chat.retryRoomSync();
      expect(backend.watches, hasLength(5));
      backend.publish(ConnectionStatus.online);
      clock.flushMicrotasks();
      expect(chat.connection.value, ConnectionStatus.online);
      // A later, independent interruption gets a fresh retry budget.
      backend.publish(ConnectionStatus.expired, sequence: 1);
      unawaited(backend.watches.last.close());
      clock.elapse(const Duration(seconds: 2));
      expect(backend.watches, hasLength(6));
      unawaited(backend.watches.last.close());
      unawaited(chat.dispose());
      clock.flushMicrotasks();
      expect(clock.pendingTimers, isEmpty);
    }),
  );

  test(
    'resume retries once and shutdown suppresses pending retries',
    () => fakeAsync((clock) {
      final backend = _RoomWatches();
      final chat = ChatController(backend)..start();
      backend.publish(ConnectionStatus.expired);
      unawaited(backend.watches.last.close());
      clock.flushMicrotasks();
      chat.retryRoomSync(onResume: true);
      expect(backend.watches, hasLength(2));
      backend.publish(ConnectionStatus.expired);
      unawaited(backend.watches.last.close());
      clock.flushMicrotasks();
      chat.retryRoomSync(onResume: true);
      expect(backend.watches, hasLength(2));
      unawaited(chat.prepareWorkspaceShutdown());
      clock.elapse(const Duration(minutes: 1));
      chat.retryRoomSync();
      expect(backend.watches, hasLength(2));
      chat.cancelWorkspaceShutdown();
      clock.elapse(const Duration(seconds: 10));
      expect(backend.watches, hasLength(3));
      backend.publish(ConnectionStatus.expired);
      unawaited(backend.watches.last.close());
      clock.flushMicrotasks();
      unawaited(chat.dispose());
      clock.elapse(const Duration(minutes: 1));
      expect(backend.watches, hasLength(3));
      expect(clock.pendingTimers, isEmpty);
    }),
  );

  test(
    'sync resumes from the saved position and delivers the missed message and unread badge',
    () => _verifyRoomDelivery(notify: false),
  );
  test(
    'after a notification opens its message the visible room still receives the next sync',
    () => _verifyRoomDelivery(notify: true),
  );
}

Future<void> _verifyRoomDelivery({required bool notify}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final root = await Directory.systemTemp.createTemp('bloat-wake-sync-');
  final interrupt = Completer<void>(), finished = Completer<void>();
  var syncs = 0, logins = 0, refreshes = 0;
  final recoveredSince = <String?>[];
  var usedRefreshedToken = false;
  server.listen((request) async {
    try {
      final path = request.uri.path;
      await request.drain<void>();
      var status = HttpStatus.ok;
      Object body = {};
      if (path.endsWith('/versions')) {
        body = {
          'versions': ['v1.15'],
        };
      } else if (path.endsWith('/login')) {
        logins++;
        body = {
          'user_id': _user,
          'device_id': 'DEVICE',
          'access_token': 'fixture-old',
          'refresh_token': 'fixture-refresh',
        };
      } else if (path.endsWith('/refresh')) {
        refreshes++;
        body = {
          'access_token': 'fixture-new',
          'refresh_token': 'fixture-rotated',
        };
      } else if (path.endsWith('/sync')) {
        final n = ++syncs;
        if (!notify && (n == 2 || n == 3)) {
          await interrupt.future;
          status = HttpStatus.unauthorized;
          body = {'errcode': 'M_UNKNOWN_TOKEN', 'error': 'temporary rejection'};
        } else if (n == 1 || n == (notify ? 2 : 4)) {
          if (n > 1) await interrupt.future;
          if (n == 4) {
            recoveredSince.add(request.uri.queryParameters['since']);
            usedRefreshedToken =
                request.headers.value('Authorization') == 'Bearer fixture-new';
          }
          body = _roomDelta(initial: n == 1, notification: notify);
        } else {
          await finished.future;
          body = {'next_batch': 'after-wake', 'rooms': {}};
        }
      } else if (path.endsWith('/keys/upload')) {
        body = {
          'one_time_key_counts': {'signed_curve25519': 50},
        };
      } else if (path.endsWith('/keys/query')) {
        body = {'device_keys': {}, 'failures': {}};
      } else {
        status = HttpStatus.notFound;
        body = {'errcode': 'M_NOT_FOUND', 'error': 'fixture data absent'};
      }
      request.response
        ..statusCode = status
        ..headers.contentType = ContentType.json
        ..write(jsonEncode(body));
      await request.response.close();
    } on IOException {
      // Closing the SDK cancels its final long poll.
    }
  });

  ChatController? controller;
  NotificationCoordinator? notifications;
  try {
    final backend = await NativeBackend.login(
      homeserver: 'http://127.0.0.1:${server.port}',
      username: 'me',
      password: 'fixture-password',
      storageRoot: root.path,
      vault: SessionVault(storage: MemoryStorage()),
    );
    final chat = controller = ChatController(backend)..start();
    await _until(chat.rooms, (rooms) => rooms.any((r) => r.id == _room));
    final initialUnread = notify ? 1 : 0;
    await _until(
      chat.rooms,
      (rooms) => rooms.single.unreadCount == initialUnread,
    );
    if (notify) {
      notifications = NotificationCoordinator(chat, desktop: TestDesktop());
      notifications.openNotification({
        'account': backend.notificationAccountId,
        'room': _room,
        'event': r'$read',
      });
    } else {
      await chat.selectRoom(chat.rooms.value.single);
    }
    await _until(
      chat.timeline,
      (state) => state.messages.any((m) => m.eventId == r'$read'),
    );
    final generation = chat.timelineGeneration;
    if (notify) {
      expect(chat.timeline.value.isHistorical, isFalse);
      await _until(
        chat.messageReveal,
        (request) => request?.eventId == r'$read',
      );
    }
    interrupt.complete();
    await _until(
      chat.rooms,
      (rooms) =>
          rooms.any((r) => r.id == _room && r.unreadCount > initialUnread),
    );
    await _until(
      chat.connection,
      (status) => status == ConnectionStatus.online,
    );
    await _until(
      chat.timeline,
      (state) => state.messages.any(
        (m) => m.eventId == r'$missed' && m.body == _missed,
      ),
    );
    expect(chat.timelineGeneration, generation);
    expect(chat.rooms.value.single.unreadCount, initialUnread + 1);
    if (!notify) {
      expect(recoveredSince, ['before-sleep']);
      expect(usedRefreshedToken, isTrue);
    }
    expect(logins, 1);
    expect(refreshes, notify ? 0 : 1);
  } finally {
    if (!interrupt.isCompleted) interrupt.complete();
    finished.complete();
    try {
      await notifications?.dispose();
      await controller?.dispose();
    } finally {
      await server.close(force: true);
      await root.delete(recursive: true);
    }
  }
}
