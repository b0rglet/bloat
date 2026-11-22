import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../tool/native_build.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('bloat-build-test-'));
  tearDown(() => root.deleteSync(recursive: true));

  test('iOS uses the SDK as well as CPU to select the verified asset', () {
    expect(
      nativeTarget('ios', 'arm64', iosSdk: 'iphoneos'),
      'aarch64-apple-ios',
    );
    expect(
      nativeTarget('ios', 'arm64', iosSdk: 'iphonesimulator'),
      'aarch64-apple-ios-sim',
    );
    expect(
      nativeTarget('ios', 'x64', iosSdk: 'iphonesimulator'),
      'x86_64-apple-ios',
    );
    expect(
      () => nativeTarget('ios', 'arm64'),
      throwsA(isA<NativeBuildFailure>()),
    );
    expect(
      () => nativeTarget('ios', 'x64', iosSdk: 'iphoneos'),
      throwsA(isA<NativeBuildFailure>()),
    );
  });

  test('Windows architectures select distinct MSVC libraries', () {
    expect(nativeTarget('windows', 'x64'), 'x86_64-pc-windows-msvc');
    expect(nativeTarget('windows', 'arm64'), 'aarch64-pc-windows-msvc');
    expect(libraryName(nativeTarget('windows', 'arm64')), 'bloat_core.dll');
    expect(
      () => nativeTarget('windows', 'ia32'),
      throwsA(isA<NativeBuildFailure>()),
    );
  });

  test('Linux desktop architectures select distinct GNU libraries', () {
    expect(nativeTarget('linux', 'x64'), 'x86_64-unknown-linux-gnu');
    expect(nativeTarget('linux', 'arm64'), 'aarch64-unknown-linux-gnu');
    expect(libraryName(nativeTarget('linux', 'arm64')), 'libbloat_core.so');
    expect(
      () => nativeTarget('linux', 'arm'),
      throwsA(isA<NativeBuildFailure>()),
    );
  });

  test('native relative names survive trailing separators and Unicode', () {
    final trailing = Directory('${root.path}/');
    final input = File('${trailing.path}/rust/src/é space.rs');
    expect(nativeRelativePath(trailing, input.uri), 'rust/src/é space.rs');
    expect(
      () => nativeRelativePath(trailing, root.parent.uri),
      throwsA(isA<NativeBuildFailure>()),
    );
  });

  test(
    'source output must match the lock on both Windows architectures',
    () async {
      for (final name in [
        'dnix.json',
        'flake.nix',
        'flake.lock',
        'rust/src/lib.rs',
      ]) {
        File('${root.path}/$name')
          ..createSync(recursive: true)
          ..writeAsString('fixture');
      }
      final targets = ['x86_64-pc-windows-msvc', 'aarch64-pc-windows-msvc'];
      final bytes = {
        targets[0]: [77, 90, 64],
        targets[1]: [77, 90, 128],
      };
      final files = {
        for (final target in targets)
          '$target/bloat_core.dll': sha256.convert(bytes[target]!).toString(),
      };
      File('${root.path}/dnix.lock').writeAsStringSync(
        jsonEncode({'release': releaseId(files), 'files': files}),
      );
      var builds = 0;
      Future<File> builder(
        Directory root,
        String target,
        Directory output, {
        bool rebuild = false,
        Object? wslDistributionName,
      }) async {
        builds++;
        if (rebuild) expect(builds, greaterThan(2));
        return File('${root.path}/$target.dll').writeAsBytes(bytes[target]!);
      }

      final outputs = <File>[];
      for (final target in targets) {
        outputs.add(
          await buildVerified(root, target, root, sourceBuilder: builder),
        );
      }
      expect(outputs[0].path, isNot(outputs[1].path));
      expect(await outputs[0].readAsBytes(), bytes[targets[0]]);
      expect(await outputs[1].readAsBytes(), bytes[targets[1]]);
      await buildVerified(root, targets[0], root, sourceBuilder: builder);
      expect(builds, 2, reason: 'verified cache avoids another build');
      await buildVerified(
        root,
        targets[0],
        root,
        rebuild: true,
        sourceBuilder: builder,
      );
      expect(builds, 3, reason: 'verification forces the source builder');
      for (final target in targets) {
        await expectLater(
          buildVerified(
            root,
            target,
            root,
            rebuild: true,
            sourceBuilder: (
              root,
              target,
              output, {
              bool rebuild = false,
              Object? wslDistributionName,
            }) async => File('${root.path}/wrong.dll').writeAsBytes([0, 1, 2]),
          ),
          throwsA(
            isA<NativeBuildFailure>().having(
              (e) => e.message,
              'message',
              contains('reproducibility check failed'),
            ),
          ),
        );
      }
      // A corrupt cache must be rebuilt and checked, never copied into output.
      final cached =
          Directory('${root.path}/.dart_tool/dnix-source/${targets[0]}')
              .listSync(recursive: true)
              .whereType<File>()
              .firstWhere((file) => file.path.endsWith('.dll'));
      await cached.writeAsBytes([3, 2, 1]);
      await buildVerified(root, targets[0], root, sourceBuilder: builder);
      expect(builds, 4);
      expect(await cached.readAsBytes(), bytes[targets[0]]);
      await File('${root.path}/rust/src/lib.rs')
          .writeAsString('changed source');
      await buildVerified(root, targets[0], root, sourceBuilder: builder);
      expect(
        builds,
        5,
        reason: 'changed native inputs cannot reuse the old cache',
      );
    },
  );

  test(
    'SDK patch and header sources are covered by the native input fingerprint',
    () {
      for (final name in [
        'rust/src/lib.rs',
        'rust/vendor/matrix-sdk-common/src/task_monitor.rs',
        'rust/include/bloat_matrix.h',
        'rust/patches/matrix-sdk-common.patch',
        'rust/.cargo/config.toml',
        'rust/resources/message.dat',
        'rust/nested/target/code.rs',
        'rust/target/ignored',
      ]) {
        File('${root.path}/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('fixture');
      }
      final names = nativeInputs(root)
          .map((uri) => uri.path.substring(root.uri.path.length))
          .toSet();
      expect(
        names,
        contains('rust/vendor/matrix-sdk-common/src/task_monitor.rs'),
      );
      expect(names, contains('rust/include/bloat_matrix.h'));
      expect(names, contains('rust/patches/matrix-sdk-common.patch'));
      expect(names, contains('rust/.cargo/config.toml'));
      expect(names, contains('rust/resources/message.dat'));
      expect(names, contains('rust/nested/target/code.rs'));
      expect(names, isNot(contains('rust/target/ignored')));
    },
  );

  test('missing lock fails before invoking Nix', () async {
    await expectLater(
      buildVerified(root, 'aarch64-apple-darwin', root),
      throwsA(
        isA<NativeBuildFailure>().having(
          (e) => e.message,
          'message',
          contains('dnix.lock is missing'),
        ),
      ),
    );
  });

  test(
    'inconsistent release cannot disable native hash verification',
    () async {
      File('${root.path}/dnix.lock').writeAsStringSync(
        jsonEncode({'release': 'invalid', 'files': <String, String>{}}),
      );
      await expectLater(
        buildVerified(root, 'aarch64-apple-darwin', root),
        throwsA(
          isA<NativeBuildFailure>().having(
            (e) => e.message,
            'message',
            contains('inconsistent release hash'),
          ),
        ),
      );
    },
  );

  for (final target in [
    'x86_64-unknown-linux-gnu',
    'aarch64-unknown-linux-gnu',
    'x86_64-pc-windows-msvc',
    'aarch64-pc-windows-msvc',
  ]) {
    test('$target needs its own verified hash', () async {
      final files = <String, String>{};
      File('${root.path}/dnix.lock').writeAsStringSync(
        jsonEncode({'release': releaseId(files), 'files': files}),
      );
      await expectLater(
        buildVerified(root, target, root),
        throwsA(
          isA<NativeBuildFailure>().having(
            (e) => e.message,
            'message',
            contains('No verified native hash'),
          ),
        ),
      );
    });
  }
}
