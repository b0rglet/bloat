// Disposable HTTPS acceptance through the public manual ABI. Secrets use stdin.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:bloat_matrix/bloat_matrix.dart';

Future<void> main() async {
  ChatSession? session;
  final subscriptions = <StreamSubscription<dynamic>>[];
  Object? streamError;
  var stage = 'configuration';
  void marker(String value) {
    stage = value;
    stdout.writeln(jsonEncode({'media_transport': true, 'stage': stage}));
  }

  Future<void> until(bool Function() ready) async {
    final watch = Stopwatch()..start();
    while (!ready()) {
      if (streamError != null) {
        throw StateError('The TLS probe stream failed.');
      }
      if (watch.elapsed > const Duration(seconds: 90)) {
        throw TimeoutException(
          'The TLS probe did not reach its expected state.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  try {
    final input = await stdin
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first;
    final config = jsonDecode(input) as Map<String, dynamic>;
    final mode = config['mode'] as String;
    final uri = Uri.parse(config['server'] as String);
    final trusted = mode != 'untrusted';
    if (!['untrusted', 'hostname_mismatch', 'transfer'].contains(mode) ||
        uri.scheme != 'https' ||
        uri.host != (mode == 'hostname_mismatch' ? 'localhost' : '127.0.0.1') ||
        !uri.hasPort ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        Platform.environment.containsKey('BLOAT_MATRIX_TEST_CA') != trusted ||
        await Directory(config['path'] as String).exists()) {
      throw StateError(
        'A fresh disposable loopback TLS configuration is required.',
      );
    }
    marker('login_$mode');
    CoreError? rejected;
    try {
      var loginExpired = false;
      final login =
          ChatSession.login(
            homeserver: uri.toString(),
            username: 'alice',
            password: config['password'] as String,
            dataPath: config['path'] as String,
            storeSecret: config['secret'] as String,
          ).then((created) {
            // A failed deadline must not leak a handle if the native call completes
            // later. The host still owns the disposable store and process lifetime.
            if (loginExpired) {
              created.dispose();
              throw TimeoutException('The TLS rejection deadline expired.');
            }
            return created;
          });
      session = mode == 'transfer'
          ? await login
          : await login.timeout(
              const Duration(seconds: 15),
              onTimeout: () {
                loginExpired = true;
                throw TimeoutException('The TLS rejection deadline expired.');
              },
            );
    } on CoreError catch (error) {
      rejected = error;
    }
    if (mode != 'transfer') {
      // The host independently checks the live TLS peer and handshake failure.
      // This deadline is shorter than the native 30-second request timeout;
      // only its prompt Network rejection satisfies the ABI assertion.
      if (session != null || rejected?.kind != CoreErrorKind.network) {
        throw StateError(
          'The invalid TLS peer was not rejected as a network error.',
        );
      }
      stdout.writeln(jsonEncode({'media_transport': true, 'passed': true}));
      return;
    }
    if (rejected != null) throw rejected;
    final activeSession = session!;
    final room = config['room'] as String;
    var joined = false;
    subscriptions.add(
      activeSession.watchRooms().listen((update) {
        joined = update.rooms.any((summary) => summary.id == room);
      }, onError: (Object error) => streamError = error),
    );
    await until(() => joined);
    await activeSession.recoverKeys(recoveryKey: config['recovery'] as String);
    List<TimelineMessage> messages = [];
    subscriptions.add(
      activeSession
          .watchTimeline(roomId: room, subscriptionId: 1)
          .listen(
            (update) => messages = update.messages,
            onError: (Object error) => streamError = error,
          ),
    );
    marker('trusted_media_download');
    await until(
      () => messages.any(
        (message) =>
            message.eventId == config['event'] && message.attachment != null,
      ),
    );
    final original = messages.singleWhere(
      (message) => message.eventId == config['event'],
    );
    if (!original.attachment!.encrypted ||
        original.attachment!.name != 'tls-download.bin' ||
        original.attachment!.size != 32768) {
      throw StateError('The TLS download lost encrypted metadata.');
    }
    // This process has a new store and has never fetched this attachment.
    final bytes = await activeSession.downloadAttachment(
      roomId: room,
      messageId: original.eventId!,
    );
    if (bytes.length != 32768 ||
        bytes.indexed.any((pair) => pair.$2 != pair.$1 % 251)) {
      throw StateError('The encrypted TLS download changed file bytes.');
    }
    marker('trusted_media_upload');
    await activeSession.sendAttachment(
      roomId: room,
      name: 'tls-upload.bin',
      mime: 'application/octet-stream',
      bytes: Uint8List.fromList(
        List.generate(49152, (index) => (index * 7 + 19) % 251),
      ),
    );
    await until(
      () => messages.any(
        (message) =>
            message.isOwn &&
            message.eventId != null &&
            message.attachment?.name == 'tls-upload.bin' &&
            message.attachment?.encrypted == true,
      ),
    );
    final uploaded = messages.singleWhere(
      (message) =>
          message.isOwn && message.attachment?.name == 'tls-upload.bin',
    );
    stdout.writeln(
      jsonEncode({
        'media_transport': true,
        'passed': true,
        'uploaded_event': uploaded.eventId,
      }),
    );
  } catch (error) {
    // No exception text: native failures can contain account or request data.
    stdout.writeln(
      jsonEncode({
        'media_transport': true,
        'passed': false,
        'category': error is CoreError
            ? error.kind.name
            : error.runtimeType.toString(),
        'detail': stage,
      }),
    );
    exitCode = 1;
  } finally {
    var cleanupFailed = false;
    for (final subscription in subscriptions) {
      try {
        await subscription.cancel();
      } catch (_) {
        cleanupFailed = true;
      }
    }
    if (session != null) {
      try {
        await session.shutdown();
      } catch (_) {
        cleanupFailed = true;
      } finally {
        session.dispose();
      }
    }
    if (cleanupFailed) {
      stdout.writeln(
        jsonEncode({
          'media_transport': true,
          'passed': false,
          'category': 'cleanup',
          'detail': stage,
        }),
      );
      exitCode = 1;
    }
  }
}
