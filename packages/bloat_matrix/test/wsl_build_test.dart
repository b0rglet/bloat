import 'dart:io';

import 'package:test/test.dart';

import '../tool/native_build_error.dart';
import '../tool/wsl_build.dart';

void main() {
  late Directory root, source;
  late File output;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-wsl-test-');
    source = Directory("${root.path}/source # é ' & \$(touch injected)");
    await source.create();
    output = File('${root.path}/output space/bloat_core.dll');
  });
  tearDown(() async => root.delete(recursive: true));

  for (final (target, library) in [
    ('x86_64-pc-windows-msvc', 'bloat_core.dll'),
    ('aarch64-pc-windows-msvc', 'bloat_core.dll'),
    ('aarch64-linux-android', 'libbloat_core.so'),
    ('x86_64-linux-android', 'libbloat_core.so'),
  ]) {
    test('$target passes paths and distribution as data', () async {
      final symbols = target.contains('android')
          ? File('${root.path}/symbols space/$library')
          : null;
      final result = await buildWithWsl(
        source: source,
        target: target,
        destination: output,
        rebuild: true,
        distribution: ' Ubuntu Test ',
        symbols: symbols,
        runCommand: (executable, arguments) async {
          expect(executable, 'wsl.exe');
          expect(arguments.take(2), ['--distribution', 'Ubuntu Test']);
          final shell = arguments.indexOf('-c') + 1;
          expect(arguments[shell], isNot(contains(source.path)));
          expect(arguments.sublist(shell + 1), [
            'bloat-wsl',
            source.path,
            output.path,
            target,
            'rebuild',
            library,
            ?symbols?.path,
          ]);
          await output.writeAsBytes([77, 90, 0, 255]);
          await symbols?.writeAsBytes([127, 69, 76, 70]);
          return 0;
        },
      );
      expect(await result.readAsBytes(), [77, 90, 0, 255]);
    });
  }

  test('a build asked for symbols fails without them', () async {
    final symbols = File('${root.path}/symbols/libbloat_core.so');
    await expectLater(
      buildWithWsl(
        source: source,
        target: 'aarch64-linux-android',
        destination: output,
        rebuild: false,
        symbols: symbols,
        runCommand: (_, _) async {
          await output.writeAsBytes([127, 69, 76, 70]);
          return 0;
        },
      ),
      throwsA(isA<NativeBuildFailure>()),
    );
    await output.delete();
    await symbols.writeAsString('stale');
    await expectLater(
      buildWithWsl(
        source: source,
        target: 'aarch64-linux-android',
        destination: output,
        rebuild: false,
        symbols: symbols,
        runCommand: (_, _) async => fail('unexpected process'),
      ),
      throwsA(isA<NativeBuildFailure>()),
    );
  });

  test(
    'invalid configuration and unsupported targets never start WSL',
    () async {
      for (final distribution in ['', ' ', 'bad\u0000name', 42]) {
        await expectLater(
          buildWithWsl(
            source: source,
            target: 'aarch64-pc-windows-msvc',
            destination: output,
            rebuild: false,
            distribution: distribution,
            runCommand: (_, _) async => fail('unexpected process'),
          ),
          throwsA(isA<NativeBuildFailure>()),
        );
      }
      for (final target in [
        'aarch64-apple-darwin',
        'x86_64-unknown-linux-gnu',
        'armv7-linux-androideabi',
      ]) {
        await expectLater(
          buildWithWsl(
            source: source,
            target: target,
            destination: output,
            rebuild: false,
            runCommand: (_, _) async => fail('unexpected process'),
          ),
          throwsA(isA<NativeBuildFailure>()),
        );
      }
    },
  );

  test(
    'failed or missing output never becomes a successful source build',
    () async {
      for (final exit in [0, 1, 127, -1]) {
        await expectLater(
          buildWithWsl(
            source: source,
            target: 'aarch64-pc-windows-msvc',
            destination: output,
            rebuild: false,
            runCommand: (_, _) async => exit,
          ),
          throwsA(isA<NativeBuildFailure>()),
        );
      }
      await output.writeAsString('stale');
      await expectLater(
        buildWithWsl(
          source: source,
          target: 'aarch64-pc-windows-msvc',
          destination: output,
          rebuild: false,
          runCommand: (_, _) async => fail('unexpected process'),
        ),
        throwsA(isA<NativeBuildFailure>()),
      );
      expect(await output.readAsString(), 'stale');
    },
  );

  test(
    'real handoff script copies native bytes, restores modes and rebuilds',
    () async {
      final bin = await Directory('${root.path}/bin').create();
      final temporary = await Directory('${root.path}/tmp').create();
      final store = await Directory('${root.path}/store/lib')
          .create(recursive: true);
      final argumentsLog = File('${root.path}/nix-args');
      await File('${store.path}/bloat_core.dll')
          .writeAsBytes([0, 10, 13, 127, 128, 255]);
      await File('${store.path}/libbloat_core.so')
          .writeAsBytes([127, 69, 76, 70, 2]);
      final storeSymbols = await Directory('${store.parent.path}/symbols')
          .create();
      await File('${storeSymbols.path}/libbloat_core.so')
          .writeAsBytes([127, 69, 76, 70, 2, 0, 1]);
      await File('${source.path}/flake.lock').writeAsString('locked');
      await File('${source.path}/executable').writeAsString('fixture');
      await File('${source.path}/.bloat-executables')
          .writeAsString('executable\n');
      await File('${bin.path}/wslpath')
          .writeAsString('#!/bin/sh\nprintf "%s\\n" "\$3"\n');
      await File('${bin.path}/nix').writeAsString(r'''#!/bin/sh
set -eu
printf '%s\n' "$@" >> "$BLOAT_NIX_ARGS"
test -f flake.lock
test -x executable
test ! -e .bloat-executables
if [ "${BLOAT_FAIL_REBUILD:-0}" = 1 ]; then
  for argument in "$@"; do
    if [ "$argument" = --rebuild ]; then exit 5; fi
  done
fi
printf '%s\n' "$BLOAT_STORE"
''');
      for (final name in ['nix', 'wslpath']) {
        expect(
          (await Process.run('chmod', ['755', '${bin.path}/$name'])).exitCode,
          0,
        );
      }
      Future<int> run(bool fail, List<String> arguments) async {
        final shell = arguments.indexOf('--exec') + 1;
        final result = await Process.run(
          arguments[shell],
          arguments.skip(shell + 1).toList(),
          environment: {
            'PATH': '${bin.path}:${Platform.environment['PATH']}',
            'TMPDIR': temporary.path,
            'BLOAT_NIX_ARGS': argumentsLog.path,
            'BLOAT_STORE': store.parent.path,
            'BLOAT_FAIL_REBUILD': fail ? '1' : '0',
          },
        );
        return result.exitCode;
      }

      await buildWithWsl(
        source: source,
        target: 'aarch64-pc-windows-msvc',
        destination: output,
        rebuild: true,
        runCommand: (_, args) => run(false, args),
      );
      expect(await output.readAsBytes(), [0, 10, 13, 127, 128, 255]);
      final args = await argumentsLog.readAsLines();
      expect(
        args.where((a) => a == 'path:.#aarch64-pc-windows-msvc'),
        hasLength(2),
      );
      expect(args.where((a) => a == '--no-update-lock-file'), hasLength(2));
      expect(args, isNot(contains('--no-write-lock-file')));
      expect(args.where((a) => a == 'builders'), hasLength(2));
      expect(args, contains('--rebuild'));
      expect(await temporary.list().isEmpty, isTrue);
      final android = File('${root.path}/android/lib/libbloat_core.so');
      final symbols = File('${root.path}/android/symbols/libbloat_core.so');
      await buildWithWsl(
        source: source,
        target: 'aarch64-linux-android',
        destination: android,
        rebuild: false,
        symbols: symbols,
        runCommand: (_, args) => run(false, args),
      );
      expect(await android.readAsBytes(), [127, 69, 76, 70, 2]);
      expect(await symbols.readAsBytes(), [127, 69, 76, 70, 2, 0, 1]);
      // An output without symbols/ fails the build when they were asked for.
      final missing = File('${root.path}/missing/symbols/bloat_core.dll');
      await expectLater(
        buildWithWsl(
          source: source,
          target: 'aarch64-pc-windows-msvc',
          destination: File('${root.path}/missing/lib/bloat_core.dll'),
          rebuild: false,
          symbols: missing,
          runCommand: (_, args) => run(false, args),
        ),
        throwsA(isA<NativeBuildFailure>()),
      );
      expect(await missing.exists(), isFalse);
      expect(await temporary.list().isEmpty, isTrue);
      expect(
        await argumentsLog.readAsLines(),
        contains('path:.#aarch64-linux-android'),
      );
      final rejected = File('${root.path}/rejected/bloat_core.dll');
      await expectLater(
        buildWithWsl(
          source: source,
          target: 'x86_64-pc-windows-msvc',
          destination: rejected,
          rebuild: true,
          runCommand: (_, args) => run(true, args),
        ),
        throwsA(isA<NativeBuildFailure>()),
      );
      expect(await rejected.exists(), isFalse);
      expect(await temporary.list().isEmpty, isTrue);
      expect(File('${source.path}/.bloat-executables').existsSync(), isTrue);
    },
    skip: Platform.isWindows
        ? 'Exercises the Linux script on a POSIX host.'
        : false,
  );
}
