import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../tool/native_build.dart';
import '../tool/native_nix.dart';
import '../tool/wsl_build.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('bloat-build-test-'));
  tearDown(() => root.deleteSync(recursive: true));

  test(
    'Nix refuses a changed input without modifying the committed lock',
    () async {
      final dep = await Directory('${root.path}/dep').create();
      final parent = await Directory('${root.path}/main').create();
      await File('${dep.path}/flake.nix')
          .writeAsString('{ outputs = { self }: { value = 7; }; }');
      final config = File('${parent.path}/flake.nix');
      Future<void> configure(String input) => config.writeAsString(
        '{ inputs.$input.url = "path:${dep.path}"; outputs = { self, $input }: { value = $input.value; }; }',
      );
      await configure('first');
      final ref = 'path:${parent.path}';
      final setup = await Process.run(nixTool('nix'), [
        '--extra-experimental-features',
        'nix-command flakes',
        'flake',
        'lock',
        ref,
      ]);
      expect(setup.exitCode, 0, reason: setup.stderr.toString());
      final lock = File('${parent.path}/flake.lock');
      final original = await lock.readAsString();
      expect(await nix(['eval', '$ref#value'], parent), '7');
      await configure('second');
      await expectLater(
        nix(['eval', '$ref#value'], parent),
        throwsA(isA<NativeBuildFailure>()),
      );
      expect(await lock.readAsString(), original);
    },
    skip: Platform.isWindows
        ? 'The Windows path invokes Nix inside WSL.'
        : false,
  );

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

  test('Android builds 64-bit libraries only', () {
    expect(nativeTarget('android', 'arm64'), 'aarch64-linux-android');
    expect(nativeTarget('android', 'x64'), 'x86_64-linux-android');
    expect(libraryName(nativeTarget('android', 'x64')), 'libbloat_core.so');
    for (final arch in ['arm', 'ia32', 'riscv64']) {
      expect(
        () => nativeTarget('android', arch),
        throwsA(isA<NativeBuildFailure>()),
      );
    }
  });

  test('Android applications must target the library API floor', () {
    final config = File('${root.path}/dnix.json');
    void configure(Object? floors) =>
        config.writeAsStringSync(jsonEncode({'floors': ?floors}));
    configure({'android': 29});
    requireAndroidApi(root, 29);
    requireAndroidApi(root, 36);
    expect(
      () => requireAndroidApi(root, 28),
      throwsA(
        isA<NativeBuildFailure>().having(
          (e) => e.message,
          'message',
          allOf(contains('API 29'), contains('minSdkVersion')),
        ),
      ),
    );
    for (final floors in [
      null,
      <String, Object>{},
      {'android': '29'},
    ]) {
      configure(floors);
      expect(
        () => requireAndroidApi(root, 36),
        throwsA(isA<NativeBuildFailure>()),
      );
    }
  });

  test('the package ships both Android targets at its API floor', () {
    final config = readNativeJson(File('dnix.json'));
    expect(
      config['targets'],
      containsAll(['aarch64-linux-android', 'x86_64-linux-android']),
    );
    expect(
      (config['targets'] as List).where((t) => '$t'.contains('androideabi')),
      isEmpty,
    );
    expect(config['floors'], {'android': 29});
    // WSL copies the library the build hook expects for each target it builds.
    for (final MapEntry(key: target, value: library) in wslTargets.entries) {
      expect(config['targets'], contains(target));
      expect(library, libraryName(target), reason: target);
    }
  });

  final targets = (readNativeJson(File('dnix.json'))['targets'] as List)
      .cast<String>();
  test('the native lock covers every declared library and symbol file', () {
    final lock = readNativeJson(File('dnix.lock'));
    final files = lock['files'] as Map<String, dynamic>;
    expect(lock['release'], releaseId(files));
    expect(
      files.keys,
      unorderedEquals([
        for (final target in targets) ...[
          '$target/${libraryName(target)}',
          if (hasSymbols(target)) symbolsKey(target),
        ],
      ]),
    );
    expect(files.values, everyElement(matches(RegExp(r'^[a-f0-9]{64}$'))));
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

  // Android has separate coverage below for its two outputs.
  for (final target in targets.where((target) => !hasSymbols(target))) {
    test(
      '$target rejects a stale hash after shared Rust source changes',
      () async {
        final source = File('${root.path}/rust/src/lib.rs')
          ..createSync(recursive: true);
        source.writeAsStringSync('original');
        for (final name in ['dnix.json', 'flake.nix', 'flake.lock']) {
          File('${root.path}/$name').writeAsStringSync('fixture');
        }
        final key = '$target/${libraryName(target)}';
        void lock() {
          final files = {
            key: sha256.convert(source.readAsBytesSync()).toString(),
          };
          File('${root.path}/dnix.lock').writeAsStringSync(
            jsonEncode({'release': releaseId(files), 'files': files}),
          );
        }

        Future<File> build() => buildVerified(
          root,
          target,
          root,
          sourceBuilder: (
            root,
            target,
            output, {
            bool rebuild = false,
            Object? wslDistributionName,
          }) async => source,
        );

        lock();
        await build();
        source.writeAsStringSync('changed');
        await expectLater(
          build(),
          throwsA(
            isA<NativeBuildFailure>().having(
              (e) => e.message,
              'message',
              contains('reproducibility check failed for $key'),
            ),
          ),
        );
        lock();
        expect(await (await build()).readAsString(), 'changed');
      },
    );
  }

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
          ..writeAsStringSync('fixture');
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

  test('an Android build must reproduce both locked files', () async {
    for (final name in [
      'dnix.json',
      'flake.nix',
      'flake.lock',
      'rust/src/lib.rs',
    ]) {
      File('${root.path}/$name')
        ..createSync(recursive: true)
        ..writeAsStringSync('fixture');
    }
    const target = 'aarch64-linux-android';
    const library = [127, 69, 76, 70, 1], unstripped = [127, 69, 76, 70, 1, 2];
    void lock(Map<String, String> files) => File('${root.path}/dnix.lock')
        .writeAsStringSync(
          jsonEncode({'release': releaseId(files), 'files': files}),
        );
    final libraryHash = sha256.convert(library).toString();
    lock({
      '$target/libbloat_core.so': libraryHash,
      symbolsKey(target): sha256.convert(unstripped).toString(),
    });
    List<int>? symbols = unstripped;
    var builds = 0;
    Future<File> builder(
      Directory root,
      String target,
      Directory output, {
      bool rebuild = false,
      Object? wslDistributionName,
    }) async {
      builds++;
      final built = File('${root.path}/build$builds/lib/libbloat_core.so');
      await built.create(recursive: true);
      await built.writeAsBytes(library);
      if (symbols case final bytes?) {
        final copy = symbolsBeside(built);
        await copy.create(recursive: true);
        await copy.writeAsBytes(bytes);
      }
      return built;
    }

    final output = Directory('${root.path}/out');
    final shipped = await buildVerified(
      root,
      target,
      output,
      sourceBuilder: builder,
    );
    expect(await shipped.readAsBytes(), library);
    expect(
      File('${shipped.parent.path}/symbols/libbloat_core.so').existsSync(),
      isFalse,
      reason: 'the build hook ships only the library',
    );
    final checked = await buildVerified(
      root,
      target,
      output,
      symbols: true,
      sourceBuilder: builder,
    );
    expect(builds, 1, reason: 'the cache holds both checked files');
    expect(
      await File('${checked.parent.path}/symbols/libbloat_core.so')
          .readAsBytes(),
      unstripped,
    );
    for (final wrong in [
      [0],
      null,
    ]) {
      symbols = wrong;
      await expectLater(
        buildVerified(
          root,
          target,
          output,
          rebuild: true,
          sourceBuilder: builder,
        ),
        throwsA(isA<NativeBuildFailure>()),
        reason: 'unstripped library: $wrong',
      );
    }
    // Without the unstripped hash the lock cannot verify an Android build.
    lock({'$target/libbloat_core.so': libraryHash});
    await expectLater(
      buildVerified(root, target, output, sourceBuilder: builder),
      throwsA(
        isA<NativeBuildFailure>().having(
          (e) => e.message,
          'message',
          contains('No verified native hash'),
        ),
      ),
    );
    expect(builds, 3);
  });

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
        'rust/src/.lib.rs.swp',
        'rust/src/#lib.rs#',
        'rust/src/.lib.rs.kate-swp',
        'rust/.idea/workspace.xml',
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
      // Editor files change while a source is open; they never key the cache.
      expect(names, isNot(contains('rust/src/.lib.rs.swp')));
      expect(names, isNot(contains('rust/src/#lib.rs#')));
      expect(names, isNot(contains('rust/src/.lib.rs.kate-swp')));
      expect(names, isNot(contains('rust/.idea/workspace.xml')));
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

  for (final target in targets) {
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
