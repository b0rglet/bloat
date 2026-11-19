// Private-pipe real Matrix regression, exercising the production public API.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> main() async {
  if (Platform.environment['BLOAT_FEATURE_PIPE'] != '1') {
    throw StateError('Use the private fixture driver.');
  }
  ChatSession? session;
  BrowserSignIn? browser;
  DeviceVerification? verification;
  StreamSubscription<RoomUpdate>? roomStream;
  StreamSubscription<TimelineUpdate>? timelineStream;
  StreamSubscription<List<VerificationOffer>>? offersStream;
  StreamSubscription<VerificationUpdate>? verificationStream;
  RoomUpdate? rooms;
  TimelineUpdate? timeline;
  List<VerificationOffer> offers = [];
  VerificationUpdate? verificationState;
  Object? verificationError;
  var verificationPhase = 'requested';
  int generation = 0;
  Future<void> releaseVerification({bool mismatch = false}) async {
    final previous = verification;
    verification = null;
    try {
      if (previous != null) await previous.cancel(mismatch: mismatch);
    } finally {
      await verificationStream?.cancel();
      verificationStream = null;
      previous?.dispose();
      verificationState = null;
      verificationError = null;
      verificationPhase = 'cancelled';
    }
  }

  void watchVerification(DeviceVerification value) {
    verification = value;
    verificationPhase = 'requested';
    verificationState = null;
    verificationError = null;
    verificationStream = value.watch().listen(
      (value) => verificationState = value,
      onError: (Object error) => verificationError = error,
    );
  }

  Future<Object?> command(Map<String, dynamic> a) async {
    switch (a['op']) {
      case 'login':
        final server = Uri.parse(a['server'] as String);
        if (!{'http', 'https'}.contains(server.scheme) ||
            server.host != '127.0.0.1') {
          throw StateError('Loopback only');
        }
        session = await ChatSession.login(
          homeserver: a['server'] as String,
          username: a['user'] as String,
          password: a['password'] as String,
          dataPath: a['path'] as String,
          storeSecret: a['secret'] as String,
        );
        final record = await session!.sessionRecord();
        return {'user': record.userId, 'device': record.deviceId};
      case 'browser_begin':
        await browser?.cancel();
        browser?.dispose();
        browser = await BrowserSignIn.begin(
          homeserver: a['server'] as String,
          dataPath: a['path'] as String,
          storeSecret: a['secret'] as String,
        );
        return browser!.authorizationUrl();
      case 'browser_finish':
        session = await browser!.finish(callbackUrl: a['callback'] as String);
        return null;
      case 'browser_cancel':
        await browser!.cancel();
        return null;
      case 'send':
        await session!.sendText(
          roomId: a['room'] as String,
          body: a['body'] as String,
        );
        return null;
      case 'start_sync':
        roomStream = session!.watchRooms().listen(
          (value) => rooms = value,
          onError: (Object _) {},
        );
        offersStream = session!.watchVerificationOffers().listen(
          (value) => offers = value,
          onError: (Object _) {},
        );
        return null;
      case 'state':
        return {
          'state': rooms?.status == SyncStatus.online ? 'Online' : 'Connecting',
          'rooms': [
            for (final room in rooms?.rooms ?? <RoomSummary>[]) {'id': room.id},
          ],
        };
      case 'security':
        final value = await session!.securityStatus();
        return {'verified': value.verified, 'recovery': value.recovery};
      case 'recover':
        await session!.recoverKeys(recoveryKey: a['key'] as String);
        return null;
      case 'open':
        await timelineStream?.cancel();
        await session!.closeTimeline(subscriptionId: generation);
        timeline = null;
        generation++;
        final opened = Completer<void>();
        timelineStream = session!
            .watchTimeline(
              roomId: a['room'] as String,
              subscriptionId: generation,
              eventId: a['event'] as String?,
              threadRootId: a['root'] as String?,
            )
            .listen(
              (value) {
                timeline = value;
                if (!opened.isCompleted) opened.complete();
              },
              onError: (Object error) {
                if (!opened.isCompleted) {
                  opened.completeError(error);
                }
              },
            );
        await opened.future.timeout(const Duration(seconds: 30));
        return null;
      case 'paginate':
        final until = DateTime.now().add(const Duration(seconds: 30));
        while (timeline == null && DateTime.now().isBefore(until)) {
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        return session!.loadEarlier(subscriptionId: generation);
      case 'messages':
        return [
          for (final message in timeline?.messages ?? <TimelineMessage>[])
            {
              'id': message.id,
              'event': message.eventId,
              'body': message.body,
              'authenticity': message.authenticity.name,
              'timestamp_ms': message.timestampMs,
              'sender': message.senderName,
              'thread_root': message.threadRootId,
              'replies': message.threadReplyCount,
            },
        ];
      case 'search':
        final batch = await session!
            .searchCachedMessages(
              a['query'] as String,
              roomId: a['room'] as String?,
            )
            .firstWhere((batch) => batch.complete && !batch.invalidated)
            .timeout(const Duration(seconds: 30));
        return [
          for (final result in batch.results)
            {'body': result.body, 'authenticity': result.authenticity.name},
        ];
      case 'offers':
        return [
          for (final offer in offers)
            {'id': offer.id, 'user': offer.userId, 'device': offer.deviceId},
        ];
      case 'accept_verification':
        await releaseVerification();
        watchVerification(
          await session!.acceptVerificationOffer(a['id'] as String),
        );
        return null;
      case 'request_user_verification':
        await releaseVerification();
        watchVerification(
          await session!.requestUserVerification(a['user'] as String),
        );
        return null;
      case 'request_device_verification':
        await releaseVerification();
        watchVerification(await session!.requestDeviceVerification());
        return null;
      case 'reject_verification':
        await session!.rejectVerificationOffer(a['id'] as String);
        return null;
      case 'cancel_verification':
        await releaseVerification(mismatch: a['mismatch'] == true);
        return null;
      case 'verification_state':
        if (verificationError case final error?) throw error;
        return {
          'stage': verificationState?.stage ?? verificationPhase,
          'decimals': verificationState?.decimals ?? <int>[],
          'emoji': verificationState?.emoji ?? <String>[],
          'device': verificationState?.deviceId ?? '',
        };
      case 'confirm_verification':
        await verification!.confirm();
        return null;
      case 'space_children':
        final room = rooms!.rooms.firstWhere((r) => r.id == a['room']);
        return {'is_space': room.isSpace, 'children': room.spaceChildren};
      case 'thread_send':
        await session!.sendThreadText(
          roomId: a['room'] as String,
          rootEventId: a['root'] as String,
          body: a['body'] as String,
        );
        return null;
      case 'thread_read':
        await session!.markThreadRead(
          roomId: a['room'] as String,
          rootEventId: a['root'] as String,
          eventId: a['event'] as String,
          public: a['public'] == true,
        );
        return null;
      case 'quit':
        return null;
      default:
        throw StateError('Unknown fixture operation');
    }
  }

  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      final args = jsonDecode(line) as Map<String, dynamic>;
      try {
        final result = await command(args);
        stdout.writeln(jsonEncode({'bloat_test': true, 'result': result}));
      } catch (error) {
        stdout.writeln(
          jsonEncode({
            'bloat_test': true,
            'error':
                'Feature operation failed: ${args['op']} (${error is CoreError ? error.kind.name : 'fixture'})',
          }),
        );
      }
      if (args['op'] == 'quit') break;
    }
  } finally {
    await session?.shutdown();
    await timelineStream?.cancel();
    await roomStream?.cancel();
    await offersStream?.cancel();
    await verificationStream?.cancel();
    await browser?.cancel();
    browser?.dispose();
    verification?.dispose();
    session?.dispose();
  }
}
