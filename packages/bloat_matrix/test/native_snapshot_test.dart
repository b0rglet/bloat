import 'dart:io';

import 'package:test/test.dart';

import '../tool/native_build.dart';

Future<void> git(Directory root, List<String> args) async {
  final result = await Process.run('git', args, workingDirectory: root.path);
  expect(result.exitCode, 0, reason: result.stderr.toString());
}

void main() {
  late Directory temporary, repository, package;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('bloat-native-snapshot-');
    repository = await Directory('${temporary.path}/repo # é').create();
    package = await Directory('${repository.path}/packages/core')
        .create(recursive: true);
    for (final name in [
      'dnix.json',
      'flake.nix',
      'flake.lock',
      'rust/Cargo.toml',
      'rust/src/lib.rs',
      'rust/vendor/run.sh',
    ]) {
      final file = File('${package.path}/$name');
      await file.parent.create(recursive: true);
      await file.writeAsString('tracked $name\n');
    }
    await File('${repository.path}/private-app-file')
        .writeAsString('excluded fixture');
    await git(repository, ['init', '-q']);
    await git(repository, ['add', '.']);
    await git(repository, [
      'update-index',
      '--chmod=+x',
      'packages/core/rust/vendor/run.sh',
    ]);
    await git(repository, [
      '-c',
      'user.name=Fixture',
      '-c',
      'user.email=fixture@localhost',
      '-c',
      'core.hooksPath=/dev/null',
      'commit',
      '-qm',
      'fixture',
    ]);
  });
  tearDown(() async => temporary.delete(recursive: true));

  test(
    'worktree snapshot includes local native edits and Git modes only',
    () async {
      final worktree = Directory("${temporary.path}/worktree space ' & é");
      await git(repository, [
        'worktree',
        'add',
        '--detach',
        worktree.path,
        'HEAD',
      ]);
      final source = Directory('${worktree.path}/packages/core/');
      await File('${source.path}/rust/src/lib.rs')
          .writeAsString('unstaged native edit\r\n');
      final unicode = File('${source.path}/rust/src/é.rs');
      await unicode.writeAsString('new staged native file');
      await git(worktree, ['add', 'packages/core/rust/src/é.rs']);
      final ignored = File('${source.path}/rust/target/ignored');
      await ignored.parent.create(recursive: true);
      await ignored.writeAsString('build output');
      final output = Directory('${temporary.path}/snapshot');
      await writeNativeSourceSnapshot(source, output);
      expect(
        await File('${output.path}/rust/src/lib.rs').readAsString(),
        'unstaged native edit\r\n',
      );
      expect(
        await File('${output.path}/rust/src/é.rs').readAsString(),
        'new staged native file',
      );
      expect(
        await File('${output.path}/.bloat-executables').readAsString(),
        'rust/vendor/run.sh\n',
      );
      expect(File('${output.path}/.git').existsSync(), isFalse);
      expect(File('${output.path}/private-app-file').existsSync(), isFalse);
      expect(Directory('${output.path}/rust/target').existsSync(), isFalse);
      expect(
        await File('${source.path}/rust/src/lib.rs').readAsString(),
        'unstaged native edit\r\n',
      );
    },
  );

  test('untracked native code is never silently omitted', () async {
    await File('${package.path}/rust/src/untracked.rs').writeAsString('new');
    await expectLater(
      writeNativeSourceSnapshot(package, Directory('${temporary.path}/out')),
      throwsA(isA<NativeBuildFailure>()),
    );
    expect(Directory('${temporary.path}/out').existsSync(), isFalse);
  });

  test('stale snapshot contents cannot enter a later source build', () async {
    final output = await Directory('${temporary.path}/out').create();
    await File('${output.path}/stale').writeAsString('old');
    await expectLater(
      writeNativeSourceSnapshot(package, output),
      throwsA(isA<NativeBuildFailure>()),
    );
  });

  for (final path in ['rust/Cargo.toml', 'rust/src', 'rust/vendor/run.sh']) {
    test(
      'snapshot refuses a native symlink at $path',
      () async {
        final source = '${package.path}/$path';
        final saved = '${temporary.path}/linked';
        if (FileSystemEntity.isDirectorySync(source)) {
          await Directory(source).rename(saved);
        } else {
          await File(source).rename(saved);
        }
        await Link(source).create(saved);
        await expectLater(
          writeNativeSourceSnapshot(
            package,
            Directory('${temporary.path}/out'),
          ),
          throwsA(isA<NativeBuildFailure>()),
        );
      },
      skip: Platform.isWindows
          ? 'Creating symlinks needs a Windows host policy.'
          : false,
    );
  }
}
