import 'dart:async';
import 'dart:io';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/core/windows_failed_sign_in_cleanup.dart';
import 'package:bloat/platform/account_registry.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'remove_saved_signin_test.dart' show MemoryStorage, account;

void main() {
  test(
    'a failed sign-in keeps ownership until a Windows file lock is released',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'bloat-failed-signin-',
      );
      addTearDown(() => root.delete(recursive: true));
      final accounts = Directory('${root.path}/accounts');
      final registry = AccountRegistry(
        namespace: 'locked-sign-in',
        storage: MemoryStorage(),
      );
      final saved = account('a', 'saved');
      final vault = await registry.register(saved);
      final history = File('${accounts.path}/${saved.storeId}/history');
      await history.parent.create(recursive: true);
      await history.writeAsString('saved history');

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final login = Completer<HttpRequest>();
      server.listen((request) async {
        await request.drain<void>();
        if (request.uri.path.endsWith('/login') && request.method == 'POST') {
          login.complete(request);
          return;
        }
        final versions = request.uri.path.endsWith('/versions');
        request.response
          ..statusCode = versions ? HttpStatus.ok : HttpStatus.notFound
          ..headers.contentType = ContentType.json
          ..write(
            versions ? '{"versions":["v1.15"]}' : '{"errcode":"M_NOT_FOUND"}',
          );
        await request.response.close();
      });

      final failure = expectLater(
        NativeBackend.login(
          homeserver: 'http://127.0.0.1:${server.port}',
          username: 'fixture',
          password: 'fixture',
          registry: registry,
          storageRoot: root.path,
        ),
        throwsA(
          isA<ChatFailure>()
              .having((e) => e.kind, 'kind', ChatFailureKind.authentication)
              .having((e) => e.retryable, 'retryable', false),
        ),
      );
      final request = await login.future.timeout(const Duration(seconds: 12));
      final failed =
          (await accounts
                  .list()
                  .where(
                    (entry) => !entry.uri.pathSegments.contains(saved.storeId),
                  )
                  .toList())
              .single;
      final file = File('${failed.path}/held-file');
      final holder = await file.open(mode: FileMode.write);
      try {
        await expectLater(
          file.delete(),
          throwsA(
            isA<FileSystemException>().having(
              (e) => e.osError?.errorCode,
              'Windows sharing violation',
              32,
            ),
          ),
        );
        request.response
          ..statusCode = HttpStatus.forbidden
          ..headers.contentType = ContentType.json
          ..write('{"errcode":"M_FORBIDDEN","error":"synthetic rejection"}');
        await request.response.close();
        await failure.timeout(const Duration(seconds: 12));
        await Future<void>.delayed(const Duration(seconds: 6));
        expect(await accounts.list().length, 2);
      } finally {
        await holder.close();
      }
      // Cleanup must finish on its own, without another sign-in.
      final deadline = Stopwatch()..start();
      while (await accounts.list().length != 1 &&
          deadline.elapsed < const Duration(seconds: 12)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        await FileSystemEntity.identical(
          (await accounts.list().single).path,
          history.parent.path,
        ),
        isTrue,
      );
      expect(await history.readAsString(), 'saved history');
      expect((await vault.read())?.encode(), saved.encode());
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test('Windows startup resumes both on-disk cleanup states and preserves unmarked stores', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final root = await Directory.systemTemp.createTemp('bloat-resume-discard-');
    addTearDown(() => root.delete(recursive: true));
    final marked = Directory('${root.path}/${'1' * 32}');
    final retired = Directory(
      '${root.path}/${'2' * 32}.discard-failed-sign-in',
    );
    final retained = Directory('${root.path}/${'3' * 32}');
    for (final dir in [marked, retired, retained]) {
      await dir.create();
      await File('${dir.path}/history').writeAsString('retained');
    }
    await File('${marked.path}/.bloat-discard-failed-sign-in').create();
    const channel = MethodChannel('dev.slopbot.bloat/desktop');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'accountDirectories');
      return [root.path];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await resumeWindowsSignInCleanupAtStartup();
    expect(
      await FileSystemEntity.identical(
        (await root.list().single).path,
        retained.path,
      ),
      isTrue,
    );
    expect(await File('${retained.path}/history').readAsString(), 'retained');
  }, skip: !Platform.isWindows);
}
