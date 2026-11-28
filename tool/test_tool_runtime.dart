import 'dart:convert';
import 'dart:async';

import 'linux_private_session.dart' show secretCollectionLocked;
import 'matrix_server.dart' show serverLockReleased;

import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';

void main() {
  test('an idle server unwinds its owned work after SIGHUP', () async {
    final root = await Directory.systemTemp.createTemp('bloat-server-signals-');
    addTearDown(() => root.delete(recursive: true));
    final script = File('${root.path}/serve.dart');
    final module = File('${repoRoot.path}/tool/matrix_server.dart').uri;
    await script.writeAsString("""
import 'dart:io';
import '$module' show withServerShutdown;
Future<void> main() => withServerShutdown((stopped) async {
  stdout.writeln('ready');
  await stopped;
  stdout.writeln('closed');
});
""");
    final child = await Process.start(Platform.resolvedExecutable, [
      '--packages=${repoRoot.path}/.dart_tool/package_config.json',
      script.path,
    ]);
    addTearDown(() async {
      child.kill();
      await child.exitCode;
    });
    final lines = StreamIterator(
      child.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    addTearDown(lines.cancel);
    final errors = child.stderr.drain<void>();
    expect(await lines.moveNext().timeout(const Duration(seconds: 30)), isTrue);
    expect(lines.current, 'ready');
    expect(child.kill(ProcessSignal.sighup), isTrue);
    expect(await lines.moveNext().timeout(const Duration(seconds: 10)), isTrue);
    expect(lines.current, 'closed');
    expect(await child.exitCode.timeout(const Duration(seconds: 10)), 0);
    await errors;
  }, skip: Platform.isWindows);
  test(
    'server stop waits for the held lock after its runtime marker disappears',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-server-stop-');
      addTearDown(() => root.delete(recursive: true));
      final lock = File('${root.path}/server.lock');
      expect(serverLockReleased(lock), isTrue);
      await withFileLock(lock, () async {
        final runtime = await File('${root.path}/runtime.json')
            .writeAsString('{}');
        await runtime.delete();
        expect(serverLockReleased(lock), isFalse);
      });
      expect(serverLockReleased(lock), isTrue);
    },
    skip: Platform.isWindows,
  );

  test(
    'build lock excludes another descriptor and releases after failure',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-dart-lock-');
      addTearDown(() => root.delete(recursive: true));
      await withDesktopBuildLock(() async {
        await expectLater(
          withDesktopBuildLock(() async => 1, root: root),
          throwsA(isA<ToolFailure>()),
        );
      }, root: root);
      expect(await withDesktopBuildLock(() async => 2, root: root), 2);
      await expectLater(
        withDesktopBuildLock<void>(() async {
          throw StateError('owned failure');
        }, root: root),
        throwsStateError,
      );
      expect(await withDesktopBuildLock(() async => 3, root: root), 3);
    },
    onPlatform: const {
      'windows': Skip('Exercises POSIX file-descriptor locking.'),
    },
  );

  test(
    'commands drain both pipes and preserve exit status without argument leaks',
    () async {
      final root = await Directory.systemTemp.createTemp('bloat-capture-');
      addTearDown(() => root.delete(recursive: true));
      final child = File('${root.path}/child.dart');
      await child.writeAsString("""
import 'dart:io';
void main(List<String> args) {
  stdout.write('result');
  stderr.write('diagnostic');
  exitCode = int.parse(args.first);
}
""");
      final command = [Platform.resolvedExecutable, child.path];
      expect(await capture([...command, '0']), 'result');
      await expectLater(
        runChecked([...command, '7', 'secret-canary'], quiet: true),
        throwsA(
          isA<ToolFailure>()
              .having((e) => e.exitCode, 'exit', 7)
              .having(
                (e) => e.message,
                'safe message',
                isNot(contains('secret-canary')),
              ),
        ),
      );
    },
  );

  test('a locked private keyring requires a prompt-free lock that held', () {
    const login = '/org/freedesktop/secrets/collection/login';
    bool locked(String reply, String property) => secretCollectionLocked(
      login,
      lockReply: reply,
      lockedProperty: property,
    );
    // gdbus call replies to Secret Service Lock and Properties.Get.
    const lockedLogin = "([objectpath '$login'], objectpath '/')";
    expect(locked('$lockedLogin\n', '(<true>,)\n'), isTrue);
    // The collection reports itself unlocked.
    expect(locked(lockedLogin, '(<false>,)'), isFalse);
    // The service asked for a prompt and locked nothing yet.
    expect(
      locked(
        "(@ao [], objectpath '/org/freedesktop/secrets/prompt/p1')",
        '(<true>,)',
      ),
      isFalse,
    );
    // The service locked nothing, or something else.
    expect(locked("(@ao [], objectpath '/')", '(<true>,)'), isFalse);
    expect(
      locked(
        "([objectpath '/org/freedesktop/secrets/collection/other'], "
            "objectpath '/')",
        '(<true>,)',
      ),
      isFalse,
    );
    expect(locked('', ''), isFalse);
  });
}
