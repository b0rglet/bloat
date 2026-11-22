import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'setup_keycloak.dart';

const _name = 'keycloak-$keycloakVersion';
const _marker = '.bloat-install-complete';

Archive _distribution() => Archive()
  ..add(
    ArchiveFile.string('$_name/bin/kc.sh', '#!/bin/sh\nexit 0\n')..mode = 0x1ed,
  )
  ..add(
    ArchiveFile.string(
      '$_name/version.txt',
      'Keycloak - Version $keycloakVersion\n',
    ),
  )
  ..add(ArchiveFile.string('$_name/lib/quarkus-run.jar', 'synthetic jar'))
  ..add(
    ArchiveFile.string('$_name/conf/keycloak.conf', 'synthetic configuration'),
  );

Future<Directory> _target() async {
  final cache = await Directory.systemTemp.createTemp(
    'bloat-keycloak-install-',
  );
  addTearDown(() => cache.delete(recursive: true));
  return Directory('${cache.path}/$_name');
}

Future<void> _expectComplete(Directory target) async {
  expect(
    await File('${target.path}/bin/kc.sh').readAsString(),
    contains('exit 0'),
  );
  expect(
    await File('${target.path}/lib/quarkus-run.jar').readAsString(),
    'synthetic jar',
  );
  expect(
    await File('${target.path}/conf/keycloak.conf').readAsString(),
    'synthetic configuration',
  );
  expect(
    await File('${target.path}/$_marker').readAsString(),
    '$keycloakVersion\n$keycloakSha256\n',
  );
  expect(
    await target.parent
        .list()
        .where(
          (entry) =>
              entry.path.contains('-install-', target.parent.path.length),
        )
        .toList(),
    isEmpty,
  );
}

class _WriteFile implements File {
  _WriteFile(this.file, this.beforeWrite);
  final File file;
  final Future<void> Function() beforeWrite;
  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async {
    await beforeWrite();
    return file.writeAsBytes(bytes, mode: mode, flush: flush);
  }

  @override
  Future<File> writeAsString(
    String value, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await beforeWrite();
    return file.writeAsString(
      value,
      mode: mode,
      encoding: encoding,
      flush: flush,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('empty and unreceipted trees are rebuilt completely', () async {
    for (final hasLaunchFiles in [false, true]) {
      final target = await _target();
      await target.create();
      if (hasLaunchFiles) {
        for (final entry in _distribution()) {
          final file = File('${target.parent.path}/${entry.name}');
          await file.parent.create(recursive: true);
          await file.writeAsBytes(entry.content as List<int>);
        }
        await File('${target.path}/conf/keycloak.conf').delete();
      }
      await File('${target.path}/partial').writeAsString('old incomplete tree');
      await publishKeycloakFiles(_distribution(), target);
      await _expectComplete(target);
      expect(await File('${target.path}/partial').exists(), isFalse);
    }
  });

  test(
    'the existing tree remains visible until the replacement is complete',
    () async {
      final target = await _target();
      await target.create();
      final old = File('${target.path}/partial');
      await old.writeAsString('old');
      final atWrite = Completer<void>(), release = Completer<void>();
      final outside = Zone.current;
      final publication = IOOverrides.runZoned(
        () => publishKeycloakFiles(_distribution(), target),
        createFile: (path) {
          final file = outside.run(() => File(path));
          return file.uri.path.endsWith('/conf/keycloak.conf')
              ? _WriteFile(file, () async {
                  atWrite.complete();
                  await release.future;
                })
              : file;
        },
      );
      try {
        await atWrite.future.timeout(const Duration(seconds: 5));
        expect(await old.readAsString(), 'old');
        expect(await File('${target.path}/$_marker').exists(), isFalse);
        expect(await File('${target.path}/bin/kc.sh').exists(), isFalse);
      } finally {
        release.complete();
      }
      await publication;
      await _expectComplete(target);
      expect(await old.exists(), isFalse);
    },
  );

  for (final failedPath in ['/lib/quarkus-run.jar', '/$_marker']) {
    test(
      'failed write $failedPath preserves the old tree and can retry',
      () async {
        final target = await _target();
        await target.create();
        final old = File('${target.path}/partial');
        await old.writeAsString('preserve');
        final outside = Zone.current;
        await expectLater(
          IOOverrides.runZoned(
            () => publishKeycloakFiles(_distribution(), target),
            createFile: (path) {
              final file = outside.run(() => File(path));
              return file.uri.path.endsWith(failedPath)
                  ? _WriteFile(
                      file,
                      () async => throw const FileSystemException(
                        'Injected disk failure',
                      ),
                    )
                  : file;
            },
          ),
          throwsA(isA<FileSystemException>()),
        );
        expect(await old.readAsString(), 'preserve');
        expect(await File('${target.path}/$_marker').exists(), isFalse);
        expect(await target.parent.list().length, 1);
        await publishKeycloakFiles(_distribution(), target);
        await _expectComplete(target);
      },
    );
  }

  test('a completed installation is reused but missing files and stale receipts recover', () async {
    final target = await _target();
    await publishKeycloakFiles(_distribution(), target);
    final receipt = File('${target.path}/$_marker');
    final oldTime = DateTime.utc(2000);
    await receipt.setLastModified(oldTime);
    // No extraction is needed, so even an empty decoded archive is not used.
    await publishKeycloakFiles(Archive(), target);
    expect(await receipt.lastModified(), oldTime.toLocal());
    await File('${target.path}/lib/quarkus-run.jar').delete();
    await publishKeycloakFiles(_distribution(), target);
    await _expectComplete(target);
    await receipt.writeAsString('old version or archive hash');
    await publishKeycloakFiles(_distribution(), target);
    await _expectComplete(target);
    for (final damaged in [receipt, File('${target.path}/version.txt')]) {
      await damaged.writeAsBytes([0xff]);
      await publishKeycloakFiles(_distribution(), target);
      await _expectComplete(target);
    }
  });

  test('incomplete or wrong-version archives are never published', () async {
    for (final files in [
      Archive()..add(ArchiveFile.string('$_name/bin/kc.sh', 'partial')),
      _distribution()
        ..add(ArchiveFile.string('$_name/version.txt', 'wrong version')),
      if (!Platform.isWindows) _distribution()..first.mode = 0x1a4,
    ]) {
      final target = await _target();
      await expectLater(
        publishKeycloakFiles(files, target),
        throwsA(isA<ToolFailure>()),
      );
      expect(await target.exists(), isFalse);
      expect(await target.parent.list().length, 0);
    }
  });

  test('archive traversal and symlinks never escape staging', () async {
    for (final invalid in [
      ArchiveFile.string('$_name/../../escaped', 'bad'),
      ArchiveFile.string('other-distribution/escaped', 'bad'),
      ArchiveFile.symlink('$_name/link', '../outside'),
    ]) {
      final target = await _target();
      final outside = File('${target.parent.path}/outside');
      await outside.writeAsString('unchanged');
      await expectLater(
        publishKeycloakFiles(_distribution()..add(invalid), target),
        throwsA(isA<ToolFailure>()),
      );
      expect(await outside.readAsString(), 'unchanged');
      expect(await target.exists(), isFalse);
      expect(await target.parent.list().length, 1);
    }
  });

  test(
    'an old target symlink is replaced without touching its destination',
    () async {
      final target = await _target();
      final outside = await Directory('${target.parent.path}/outside').create();
      final sentinel = File('${outside.path}/untouched');
      await sentinel.writeAsString('keep');
      await Link(target.path).create(outside.path);
      await publishKeycloakFiles(_distribution(), target);
      await _expectComplete(target);
      expect(await sentinel.readAsString(), 'keep');
      expect(
        await FileSystemEntity.type(target.path, followLinks: false),
        FileSystemEntityType.directory,
      );
    },
    skip: Platform.isWindows,
  );

  test('another installer cannot enter while the installation lock is held', () async {
    final root = await Directory.systemTemp.createTemp('bloat-keycloak-lock-');
    addTearDown(() => root.delete(recursive: true));
    await Directory('${root.path}/tool').create();
    await Directory('${root.path}/packages/bloat_matrix')
        .create(recursive: true);
    await File('${root.path}/AGENTS.md')
        .writeAsString('Disposable installer fixture.');
    final driver = File('${root.path}/tool/driver.dart');
    await driver.writeAsString(
      "import 'dart:io';\n"
      'import ${jsonEncode(repoRoot.uri.resolve('tool/setup_keycloak.dart').toString())};\n'
      'import ${jsonEncode(repoRoot.uri.resolve('tool/lib/tool_runtime.dart').toString())};\n'
      'Future<void> main() => toolMain(() => HttpOverrides.runZoned(\n'
      '  () async { await installKeycloak(); },\n'
      "  createHttpClient: (_) => throw StateError('Network forbidden in installer lock fixture'),\n"
      '));\n',
    );
    final cache = Directory('${root.path}/.tools/oidc-provider');
    final lock = File('${cache.path}/$_name.install.lock');
    await withFileLock(lock, () async {
      final result = await Process.run(Platform.resolvedExecutable, [
        '--packages=${repoRoot.path}/.dart_tool/package_config.json',
        driver.path,
      ], workingDirectory: root.path);
      expect(result.exitCode, isNot(0));
      expect(result.stderr, contains('Another desktop build or fixture'));
      expect(await cache.list().length, 1);
    });
    expect(await withFileLock(lock, () async => true), isTrue);
  }, skip: Platform.isWindows);
}
