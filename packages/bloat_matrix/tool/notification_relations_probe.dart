// Fresh unsigned receiver: the SDK's identity-based sharing withholds room keys.
// Credentials and expected event IDs arrive only through the private stdin pipe.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

class ProbeFailure implements Exception {
  const ProbeFailure(this.check);
  final String check;
}

void check(bool condition, String name) {
  if (!condition) throw ProbeFailure(name);
}

void report(Map<String, Object> fields) => stdout.writeln(
  jsonEncode({'bloat_notification_relations': true, ...fields}),
);

Future<void> main() async {
  final input = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  ChatSession? session;
  StreamSubscription<RoomUpdate>? rooms;
  StreamSubscription<TimelineUpdate>? timeline;
  StreamSubscription<IncomingNotification>? notifications;
  Object? streamError;
  Future<void> until(bool Function() ready, String name) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!ready()) {
      if (streamError != null || DateTime.now().isAfter(deadline)) {
        throw ProbeFailure(name);
      }
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  try {
    check(await input.moveNext(), 'configuration');
    final c = jsonDecode(input.current) as Map<String, dynamic>;
    final server = Uri.parse(c['server'] as String);
    check(
      server.scheme == 'http' &&
          server.host == '127.0.0.1' &&
          !await Directory(c['path'] as String).exists(),
      'disposable_loopback_store',
    );
    final room = c['room'] as String, root = c['root'] as String;
    session = await ChatSession.login(
      homeserver: server.toString(),
      username: 'alice',
      password: c['password'] as String,
      dataPath: c['path'] as String,
      storeSecret: c['secret'] as String,
    );
    final received = <String, IncomingNotification>{};
    notifications = session.watchNotifications().listen((value) {
      if (value.roomId == room) received[value.eventId] = value;
    }, onError: (Object error) => streamError = error);
    var online = false;
    rooms = session.watchRooms().listen((update) {
      online =
          update.status == SyncStatus.online &&
          update.rooms.any((r) => r.id == room);
    }, onError: (Object error) => streamError = error);
    await until(() => online, 'initial_sync');
    check(!(await session.securityStatus()).verified, 'unsigned_receiver');
    var subscription = 0;
    Future<void> requireMissingKeys(String event, String name) async {
      TimelineMessage? target;
      timeline = session!
          .watchTimeline(
            roomId: room,
            subscriptionId: ++subscription,
            eventId: event,
          )
          .listen((update) {
            target = update.messages
                .where((message) => message.eventId == event)
                .firstOrNull;
          }, onError: (Object error) => streamError = error);
      await until(() => target != null, '${name}_timeline');
      check(target!.kind == MessageKind.missingKeys, '${name}_missing_keys');
      await timeline!.cancel();
      timeline = null;
      await session!.closeTimeline(subscriptionId: subscription);
    }

    // No recovery or verification is performed. Existing signed fixture
    // devices must refuse to give this fresh device the Megolm session key.
    await requireMissingKeys(root, 'baseline');
    report({'stage': 'watching_without_keys'});
    check(await input.moveNext(), 'expected_events');
    final expected = jsonDecode(input.current) as Map<String, dynamic>;
    final main = expected['main'] as String;
    final thread = expected['thread'] as String;
    await until(
      () => received.containsKey(main) && received.containsKey(thread),
      'fresh_notifications',
    );
    check(
      received[main]!.body == null && received[thread]!.body == null,
      'notifications_before_decryption',
    );
    check(received[main]!.threadRootId == null, 'main_relationship');
    check(received[thread]!.threadRootId == root, 'thread_relationship');
    await requireMissingKeys(main, 'main');
    await requireMissingKeys(thread, 'thread');
    check(!(await session.securityStatus()).verified, 'still_unsigned');
    report({'stage': 'encrypted_relationships_passed', 'passed': true});
  } catch (error) {
    // Only static check names and exception types leave the private fixture.
    report({
      'passed': false,
      'category': error is CoreError
          ? error.kind.name
          : error.runtimeType.toString(),
      if (error is ProbeFailure) 'detail': error.check,
    });
    exitCode = 1;
  } finally {
    await timeline?.cancel();
    await notifications?.cancel();
    await rooms?.cancel();
    await session?.shutdown();
    session?.dispose();
    await input.cancel();
  }
}
