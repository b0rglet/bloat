import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';

void main() {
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
      expect(await capture(['/bin/sh', '-c', 'printf result']), 'result');
      await expectLater(
        runChecked(['/bin/sh', '-c', 'exit 7', 'secret-canary'], quiet: true),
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
}
