// Real manual-ABI late-key recovery; all credentials arrive through stdin.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> main() async {
  ChatSession? session;
  StreamSubscription<RoomUpdate>? rooms;
  StreamSubscription<TimelineUpdate>? timeline;
  Object? streamError;
  Future<void> until(bool Function() ready) async {
    final end = DateTime.now().add(const Duration(seconds: 60));
    while (!ready()) {
      if (streamError != null || DateTime.now().isAfter(end)) {
        throw StateError('Late-key probe did not reach the expected state.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  try {
    final input = await stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    final config = jsonDecode(input) as Map<String, dynamic>;
    final server = Uri.parse(config['server'] as String);
    if (server.scheme != 'http' || server.host != '127.0.0.1') {
      throw StateError('Only the disposable loopback fixture is permitted.');
    }
    final path = Directory(config['path'] as String);
    if (await path.exists()) {
      throw StateError('A fresh test store is required.');
    }
    session = await ChatSession.login(
      homeserver: server.toString(),
      username: 'alice',
      password: config['password'] as String,
      dataPath: path.path,
      storeSecret: config['secret'] as String,
    );
    var joined = false;
    rooms = session.watchRooms().listen((update) {
      joined = update.rooms.any((room) => room.id == config['room']);
    }, onError: (Object error) => streamError = error);
    await until(() => joined);
    TimelineMessage? target;
    timeline = session
        .watchTimeline(roomId: config['room'] as String, subscriptionId: 1)
        .listen((update) {
          for (final message in update.messages) {
            if (message.eventId == config['event']) target = message;
          }
        }, onError: (Object error) => streamError = error);
    await until(() => target?.kind == MessageKind.missingKeys);
    final row = target!.id;
    await session.recoverKeys(recoveryKey: config['recovery'] as String);
    await until(
      () => target?.kind == MessageKind.text && target?.body == config['body'],
    );
    if (config['unsupported_threads'] == true) {
      CoreError? unsupported;
      try {
        await session.listThreads(config['room'] as String);
      } on CoreError catch (error) {
        unsupported = error;
      }
      if (unsupported == null ||
          unsupported.kind != CoreErrorKind.roomUnavailable ||
          unsupported.retryable ||
          !unsupported.message.contains(
            'does not support the thread overview',
          )) {
        throw StateError(
          'Unsupported thread overview was reported incorrectly.',
        );
      }
    }
    stdout.writeln(
      jsonEncode({
        'bloat_missing_keys': true,
        'passed': true,
        'initially_missing_keys': true,
        'same_row': row == target!.id,
        'same_event': target!.eventId == config['event'],
        if (config['unsupported_threads'] == true)
          'unsupported_threads_classified': true,
      }),
    );
  } catch (error) {
    // Exception types only: no inputs, tokens, keys, session JSON or bodies.
    stdout.writeln(
      jsonEncode({
        'bloat_missing_keys': true,
        'passed': false,
        'category': error is CoreError
            ? error.kind.name
            : error.runtimeType.toString(),
      }),
    );
    exitCode = 1;
  } finally {
    await session?.shutdown();
    session?.dispose();
    await timeline?.cancel();
    await rooms?.cancel();
  }
}
