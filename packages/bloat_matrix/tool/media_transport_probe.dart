// Disposable HTTPS acceptance through the public manual ABI. Secrets use stdin.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:bloat_matrix/bloat_matrix.dart';

import 'lib/probe_runtime.dart';

Future<void> main() async {
  ChatSession? session;
  final subscriptions = <StreamSubscription<dynamic>>[];
  Object? streamError;
  var stage = 'configuration';
  void marker(String value) {
    stage = value;
    writeProbeRecord('media_transport', {'stage': stage});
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
    final config = await readProbeConfiguration();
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
      writeProbeRecord('media_transport', {'passed': true});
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
        original.attachment!.size != 20 * 1024 * 1024 + 13) {
      throw StateError('The TLS download lost encrypted metadata.');
    }
    // This process has a new store: the production ABI must stage and verify
    // the entire encrypted file without the former16MiB limit or tuple/handle
    // ownership bug. Keep the probe itself streaming too.
    var received = 0;
    await for (final bytes in activeSession.downloadAttachmentStream(
      roomId: room,
      messageId: original.eventId!,
      contentRevision: original.attachment!.contentRevision,
    )) {
      if (bytes.isEmpty ||
          bytes.length > 256 * 1024 ||
          bytes.indexed.any((pair) => pair.$2 != (received + pair.$1) % 251)) {
        throw StateError(
          'The streamed encrypted TLS download changed file bytes.',
        );
      }
      received += bytes.length;
    }
    if (received != 20 * 1024 * 1024 + 13) {
      throw StateError('Incomplete streamed download.');
    }
    final pending = activeSession
        .downloadAttachmentStream(
          roomId: room,
          messageId: original.eventId!,
          contentRevision: original.attachment!.contentRevision,
        )
        .listen((_) {}, onError: (Object error) => streamError = error);
    await Future<void>.delayed(const Duration(milliseconds: 1));
    await pending.cancel().timeout(const Duration(seconds: 5));
    if ((await coreVersion()).isEmpty) {
      throw StateError('Transfer cancellation broke transport.');
    }
    marker('trusted_media_upload');
    const size = 20 * 1024 * 1024 + 13;
    Stream<Uint8List> payload() async* {
      for (var offset = 0; offset < size;) {
        final length = (size - offset).clamp(0, 256 * 1024);
        yield Uint8List.fromList(
          List.generate(length, (index) => ((offset + index) * 7 + 19) % 251),
        );
        offset += length;
      }
    }

    await activeSession.sendAttachmentStream(
      roomId: room,
      name: 'tls-upload.bin',
      caption: 'TLS **file caption**',
      mime: 'application/octet-stream',
      size: size,
      chunks: payload(),
    );
    marker('trusted_media_upload_queued');
    final observedUploadStates = <String>{};
    await until(() {
      final uploads = messages.where(
        (message) =>
            message.isOwn && message.attachment?.name == 'tls-upload.bin',
      );
      for (final message in uploads) {
        final state =
            'upload_${message.status.name}_'
            '${message.eventId == null ? 'local' : 'remote'}_'
            '${message.attachment!.encrypted ? 'encrypted' : 'clear'}';
        if (observedUploadStates.add(state)) marker(state);
        if (message.status == MessageStatus.failed) {
          throw StateError('The streamed upload failed in the send queue.');
        }
      }
      return uploads.any(
        (message) => message.eventId != null && message.attachment!.encrypted,
      );
    });
    final uploaded = messages.singleWhere(
      (message) =>
          message.isOwn && message.attachment?.name == 'tls-upload.bin',
    );
    if (uploaded.body != 'TLS **file caption**' ||
        uploaded.formattedBody?.contains('<strong>file caption</strong>') !=
            true) {
      throw StateError('Uploaded caption did not survive encryption.');
    }
    writeProbeRecord('media_transport', {
      'passed': true,
      'uploaded_event': uploaded.eventId,
    });
  } catch (error) {
    // No exception text: native failures can contain account or request data.
    writeProbeRecord('media_transport', {
      'passed': false,
      'category': probeErrorCategory(error),
      'detail': stage,
    });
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
      writeProbeRecord('media_transport', {
        'passed': false,
        'category': 'cleanup',
        'detail': stage,
      });
      exitCode = 1;
    }
  }
}
