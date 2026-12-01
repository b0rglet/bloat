import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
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

  test('local OS and editor files are not native inputs', () async {
    for (final name in [
      'rust/src/.DS_Store',
      'rust/src/._lib.rs',
      'rust/src/.lib.rs.swp',
      'rust/src/lib.rs~',
      'rust/src/#lib.rs#',
      'rust/src/.lib.rs.kate-swp',
      'rust/src/Thumbs.db',
      'rust/DESKTOP.INI',
      'rust/.idea/workspace.xml',
      'rust/.vs/state.json',
      'rust/.direnv/env',
    ]) {
      final file = File('${package.path}/$name');
      await file.parent.create(recursive: true);
      await file.writeAsString('local');
    }
    // Emacs's lock is a dangling link, which an input may never be.
    await Link('${package.path}/rust/src/.#lib.rs')
        .create('user@host.1234:1700000000');
    expect((await trackedNativeInputs(package)).keys.toSet(), {
      'dnix.json',
      'flake.nix',
      'flake.lock',
      'rust/Cargo.toml',
      'rust/src/lib.rs',
      'rust/vendor/run.sh',
    });
  });

  test('an ignored native file is refused with advice Git accepts', () async {
    await File('${repository.path}/.gitignore').writeAsString('*.pem\n');
    await File('${package.path}/rust/src/key.pem').writeAsString('fixture');
    await expectLater(
      trackedNativeInputs(package),
      throwsA(
        isA<NativeBuildFailure>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('"rust/src/key.pem" is ignored by Git'),
            contains('git add -f'),
          ),
        ),
      ),
    );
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
    test('snapshot refuses a native symlink at $path', () async {
      final source = '${package.path}/$path';
      final saved = '${temporary.path}/linked';
      if (FileSystemEntity.isDirectorySync(source)) {
        await Directory(source).rename(saved);
      } else {
        await File(source).rename(saved);
      }
      try {
        await Link(source).create(saved);
      } on FileSystemException catch (error) {
        // Windows creates symlinks only in Developer Mode or when elevated
        // (ERROR_PRIVILEGE_NOT_HELD). The junction case below needs neither.
        if (!Platform.isWindows || error.osError?.errorCode != 1314) rethrow;
        markTestSkipped(
          'This Windows host may not create symlinks; enable Developer Mode.',
        );
        return;
      }
      await expectLater(
        writeNativeSourceSnapshot(package, Directory('${temporary.path}/out')),
        throwsA(isA<NativeBuildFailure>()),
      );
    });
  }

  List<String> names(Directory directory) => [
    for (final entry in directory.listSync())
      entry.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty),
  ];

  // Stands in for the system temporary directory of a Windows source build.
  Directory systemTemp() => Directory('${temporary.path}/system temp');

  Future<File> wslBuild({
    WslBuilder? build,
    String target = 'x86_64-pc-windows-msvc',
  }) async {
    await systemTemp().create();
    return IOOverrides.runZoned(
      () => buildSnapshotWithWsl(
        package,
        target,
        build:
            build ??
            ({
              required source,
              required target,
              required destination,
              required rebuild,
              distribution,
              symbols,
            }) async {
              expect(
                await File('${source.path}/rust/src/lib.rs').readAsString(),
                'tracked rust/src/lib.rs\n',
              );
              if (symbols != null) {
                await symbols.create(recursive: true);
                await symbols.writeAsBytes([127, 69, 76, 70, 1]);
              }
              await destination.create(recursive: true);
              return destination.writeAsBytes([77, 90, 64]);
            },
      ),
      getSystemTempDirectory: systemTemp,
    );
  }

  // A long checkout builds through a subst drive, which WSL cannot see, and
  // the hook output is inside the checkout.
  test('WSL reads and writes only in the system temporary directory', () async {
    Directory? handedSource;
    File? handedDestination;
    final built = await wslBuild(
      build:
          ({
            required source,
            required target,
            required destination,
            required rebuild,
            distribution,
            symbols,
          }) async {
            handedSource = source;
            handedDestination = destination;
            await destination.create(recursive: true);
            return destination.writeAsBytes([77, 90, 64]);
          },
    );
    final temporaryPath = systemTemp().resolveSymbolicLinksSync();
    expect(handedSource!.parent.parent.path, temporaryPath);
    expect(handedDestination!.parent.parent.parent.path, temporaryPath);
    await releaseSourceBuild(built);
    expect(systemTemp().listSync(), isEmpty);
  });

  test(
    'a Windows source build keeps only its library until it is released',
    () async {
      final built = await wslBuild();
      final attempt = built.parent.parent;
      expect(names(systemTemp()), [startsWith('bloat-wsl-')]);
      expect(names(attempt), ['lib']);
      expect(names(built.parent), ['bloat_core.dll']);
      expect(await built.readAsBytes(), [77, 90, 64]);
      await releaseSourceBuild(built);
      expect(systemTemp().listSync(), isEmpty);
      await releaseSourceBuild(built);
    },
  );

  test(
    'an Android source build keeps its unstripped library beside it',
    () async {
      final built = await wslBuild(target: 'aarch64-linux-android');
      final attempt = built.parent.parent;
      expect(names(attempt)..sort(), ['lib', 'symbols']);
      expect(built.path, endsWith('libbloat_core.so'));
      expect(await symbolsBeside(built).readAsBytes(), [127, 69, 76, 70, 1]);
      await releaseSourceBuild(built);
      expect(systemTemp().listSync(), isEmpty);
    },
  );

  test('a failed Windows source build leaves nothing behind', () async {
    await expectLater(
      wslBuild(
        build:
            ({
              required source,
              required target,
              required destination,
              required rebuild,
              distribution,
              symbols,
            }) async {
              await destination.create(recursive: true);
              await destination.writeAsBytes([0]);
              throw const NativeBuildFailure('synthetic WSL failure');
            },
      ),
      throwsA(
        isA<NativeBuildFailure>().having(
          (error) => error.message,
          'message',
          'synthetic WSL failure',
        ),
      ),
    );
    expect(systemTemp().listSync(), isEmpty);
    await File('${package.path}/rust/src/untracked.rs').writeAsString('new');
    await expectLater(
      wslBuild(),
      throwsA(isA<NativeBuildFailure>()),
      reason: 'The snapshot is refused before WSL starts.',
    );
    expect(systemTemp().listSync(), isEmpty);
  });

  for (final matches in [true, false]) {
    test(
      'verification removes the Windows build it read (hash matches: $matches)',
      () async {
        const target = 'x86_64-pc-windows-msvc';
        final files = {
          '$target/bloat_core.dll': sha256
              .convert(matches ? [77, 90, 64] : [0])
              .toString(),
        };
        await File('${package.path}/dnix.lock').writeAsString(
          jsonEncode({'release': releaseId(files), 'files': files}),
        );
        final output = Directory('${temporary.path}/hook output');
        Future<File> verify() => buildVerified(
          package,
          target,
          output,
          sourceBuilder: (
            root,
            target,
            output, {
            bool rebuild = false,
            Object? wslDistributionName,
          }) => wslBuild(),
        );
        if (matches) {
          expect(await (await verify()).readAsBytes(), [77, 90, 64]);
        } else {
          await expectLater(verify(), throwsA(isA<NativeBuildFailure>()));
        }
        expect(
          output.existsSync() ? names(output) : const <String>[],
          matches ? ['verified'] : isEmpty,
        );
        expect(systemTemp().listSync(), isEmpty);
      },
    );
  }

  if (!Platform.isWindows) return;

  // A junction is the directory link every Windows account can create.
  test('snapshot refuses a native junction at rust/src', () async {
    final saved = '${temporary.path}\\linked';
    await Directory('${package.path}/rust/src').rename(saved);
    final result = await Process.run('cmd.exe', [
      '/d',
      '/c',
      'mklink',
      '/J',
      '${package.path}/rust/src'.replaceAll('/', '\\'),
      saved.replaceAll('/', '\\'),
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    expect(
      File('${package.path}/rust/src/lib.rs').existsSync(),
      isTrue,
      reason: 'The junction must resolve, or the refusal proves nothing.',
    );
    await expectLater(
      writeNativeSourceSnapshot(package, Directory('${temporary.path}/out')),
      throwsA(
        isA<NativeBuildFailure>().having(
          (error) => error.message,
          'message',
          contains('symlink'),
        ),
      ),
    );
    expect(Directory('${temporary.path}/out').existsSync(), isFalse);
  });
}
