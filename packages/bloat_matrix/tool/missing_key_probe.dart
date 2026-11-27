// Real manual-ABI late-key recovery; all credentials arrive through stdin.
import 'dart:async';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

Future<void> main() async {
  ChatSession? session;
  StreamSubscription<RoomUpdate>? rooms;
  StreamSubscription<TimelineUpdate>? timeline;
  StreamSubscription<bool>? verification;
  Object? streamError;
  var stage = 'configuration';
  void atStage(String value) {
    stage = value;
    writeProbeRecord('bloat_missing_keys', {'stage': stage});
  }

  Future<void> until(bool Function() ready) => waitForProbe(
    ready,
    timeout: const Duration(seconds: 60),
    interval: const Duration(milliseconds: 50),
    failed: () => streamError != null,
    failure: () =>
        StateError('Late-key probe did not reach the expected state.'),
  );

  try {
    final config = await readProbeConfiguration();
    final server = Uri.parse(config['server'] as String);
    if (server.scheme != 'http' || server.host != '127.0.0.1') {
      throw StateError('Only the disposable loopback fixture is permitted.');
    }
    final path = Directory(config['path'] as String);
    if (await path.exists()) {
      throw StateError('A fresh test store is required.');
    }
    atStage('fresh_login');
    session = await ChatSession.login(
      homeserver: server.toString(),
      username: 'alice',
      password: config['password'] as String,
      dataPath: path.path,
      storeSecret: config['secret'] as String,
    );
    final roomId = config['room'] as String;
    RoomSummary? summary;
    var checkingAfterReceipt = false, badgeReturned = false;
    rooms = session.watchRooms().listen((update) {
      summary = update.rooms.where((room) => room.id == roomId).firstOrNull;
      if (checkingAfterReceipt && (summary?.unreadCount ?? 0) != 0) {
        badgeReturned = true;
      }
    }, onError: (Object error) => streamError = error);
    bool? verified;
    verification = session.watchDeviceVerification().listen(
      (value) => verified = value,
      onError: (Object error) => streamError = error,
    );
    atStage('joined_room');
    await until(() => summary != null && verified == false);
    TimelineMessage? target;
    timeline = session
        .watchTimeline(roomId: config['room'] as String, subscriptionId: 1)
        .listen((update) {
          for (final message in update.messages) {
            if (message.eventId == config['event']) target = message;
          }
        }, onError: (Object error) => streamError = error);
    atStage('initial_missing_keys');
    await until(() => target?.kind == MessageKind.missingKeys);
    final row = target!.id;
    atStage('recover_keys');
    await session.recoverKeys(recoveryKey: config['recovery'] as String);
    atStage('recovered_text');
    await until(
      () => target?.kind == MessageKind.text && target?.body == config['body'],
    );
    await until(() => verified == true);
    if (config['check_unreads'] == true) {
      final eventId = config['event'] as String;
      atStage('unread_after_recovery');
      await until(() => (summary?.unreadCount ?? 0) > 0);
      await session.advanceReadState(
        roomId: roomId,
        seenEventId: eventId,
        fullyReadEventId: eventId,
      );
      await until(
        () => summary?.readEventId == eventId && summary?.unreadCount == 0,
      );
      checkingAfterReceipt = true;
      atStage('paginate_read_history');
      await session.loadEarlier(subscriptionId: 1);
      await session.advanceReadState(
        roomId: roomId,
        seenEventId: eventId,
        fullyReadEventId: eventId,
        sharePublic: true,
      );
      await timeline.cancel();
      await session.closeTimeline(subscriptionId: 1);
      var reopened = false;
      timeline = session
          .watchTimeline(roomId: roomId, subscriptionId: 2)
          .listen((update) {
            reopened = update.messages.any(
              (m) => m.eventId == eventId && m.body == config['body'],
            );
          }, onError: (Object error) => streamError = error);
      await until(() => reopened);
      if (badgeReturned || summary?.unreadCount != 0) {
        throw StateError(
          'The recovered room became unread again after pagination or reopen.',
        );
      }
    }
    if (config['unsupported_threads'] == true) {
      atStage('unsupported_threads');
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
    writeProbeRecord('bloat_missing_keys', {
      'passed': true,
      'initially_missing_keys': true,
      'same_row': row == target!.id,
      'same_event': target!.eventId == config['event'],
      if (config['check_unreads'] == true) 'recovered_receipt_stable': true,
      if (config['unsupported_threads'] == true)
        'unsupported_threads_classified': true,
    });
  } catch (error) {
    // Exception types only: no inputs, tokens, keys, session JSON or bodies.
    writeProbeRecord('bloat_missing_keys', {
      'passed': false,
      'category': probeErrorCategory(error),
      'detail': stage,
    });
    exitCode = 1;
  } finally {
    await session?.shutdown();
    session?.dispose();
    await verification?.cancel();
    await timeline?.cancel();
    await rooms?.cancel();
  }
}
