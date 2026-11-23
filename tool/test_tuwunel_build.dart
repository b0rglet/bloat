// Actual publication functions, isolated fake compiler boundaries: no Rust/Nix
// compilation, native assets, accounts, GUI, or shared checkout build outputs.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'setup_tuwunel.dart';

class _Invocation {
  _Invocation(this.process)
    : output = process.stdout.transform(utf8.decoder).join(),
      errors = process.stderr.transform(utf8.decoder).join();
  final Process process;
  final Future<String> output, errors;
  Future<ProcessResult> result() async => ProcessResult(
    process.pid,
    await process.exitCode,
    await output,
    await errors,
  );
  Future<void> close() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await Future.wait([output, errors]);
  }
}

void main() {
  const unixPublication = {
    'windows': Skip(
      'Requires POSIX file permissions, shell tools and publication locks.',
    ),
  };

  test(
    'normal and federation publication share the Cargo-to-receipt lock',
    () async {
      ensurePrivateUmask();
      final root = await Directory.systemTemp.createTemp(
        'bloat-tuwunel-build-test-',
      );
      addTearDown(() => root.delete(recursive: true));
      await Directory('${root.path}/tool/patches').create(recursive: true);
      await Directory('${root.path}/tool/lib').create();
      await File('${repoRoot.path}/tool/lib/process_group.dart')
          .copy('${root.path}/tool/lib/process_group.dart');
      await Directory('${root.path}/packages/bloat_matrix')
          .create(recursive: true);
      await File('${root.path}/AGENTS.md')
          .writeAsString('Disposable publication fixture.');
      final source = await Directory('${root.path}/.tools/tuwunel-source')
          .create(recursive: true);
      await File('${source.path}/Cargo.lock')
          .writeAsString('# disposable compiler boundary');
      await File('${repoRoot.path}/tool/patches/tuwunel-fixture-ca.patch')
          .copy('${root.path}/tool/patches/tuwunel-fixture-ca.patch');
      final bin = await Directory('${root.path}/bin').create();
      final scripts = <String, String>{
        'rustc': '#!/bin/sh\necho "rustc 1.99.1 disposable-boundary"\n',
        'patch': '#!/bin/sh\nexit 0\n',
        'nix':
            '#!/bin/sh\ncase "\$*" in *"hash path"*) echo "$tuwunelSourceHash" ;; esac\n',
        'cargo': r'''#!/bin/sh
while [ "$#" -gt 0 ]; do
  if [ "$1" = --target-dir ]; then shift; target="$1"; fi
  shift
done
mkdir -p "$target/release"
case "$PWD" in
  *tuwunel-federation-source) variant=FEDERATED ;;
  *) variant=NORMAL ;;
esac
printf '%s' "$variant" > "$target/release/tuwunel"
printf '%s\n' "$variant" >> "$BLOAT_PUBLICATION_ROOT/cargo-calls"
''',
      };
      for (final script in scripts.entries) {
        final file = File('${bin.path}/${script.key}');
        await file.writeAsString(script.value);
        PosixTools.instance.chmod(file.path, 0x1c0);
      }
      final driver = File('${root.path}/tool/driver.dart');
      await driver.writeAsString(
        "import 'dart:async';import 'dart:io';\n"
        'import ${jsonEncode(repoRoot.uri.resolve('tool/setup_tuwunel.dart').toString())};\n'
        'import ${jsonEncode(repoRoot.uri.resolve('tool/lib/tool_runtime.dart').toString())};\n'
        r'''
class CopyGate implements File {
  CopyGate(this.file); final File file;
  @override String get path=>file.path;
  @override Future<File> copy(String destination)async {
    await File('${repoRoot.path}/at-copy').writeAsString('Cargo returned; copy not started');
    final watch=Stopwatch()..start();
    while(!await File('${repoRoot.path}/release-copy').exists()){
      if(watch.elapsed>const Duration(seconds:15))throw StateError('Publication test gate timed out');
      await Future<void>.delayed(const Duration(milliseconds:10));
    }
    return file.copy(destination);
  }
  @override dynamic noSuchMethod(Invocation invocation)=>super.noSuchMethod(invocation);
}
Future<void> main(List<String> args)=>toolMain(()async {
  final mode=args.single;
  final outside=Zone.current;
  final artifact='${repoRoot.path}/.tools/tuwunel-build/release/tuwunel';
  await IOOverrides.runZoned(
    ()=>tuwunelBinaries(rebuild:mode!='cached-normal',federationCa:mode=='federation'),
    createFile:(path){
      final file=outside.run(()=>File(path));
      return mode=='normal'&&path==artifact ? CopyGate(file):file;
    },
  );
});
''',
      );
      Future<_Invocation> invoke(String mode) async {
        final child = _Invocation(
          await Process.start(
            Platform.resolvedExecutable,
            [
              '--packages=${repoRoot.path}/.dart_tool/package_config.json',
              driver.path,
              mode,
            ],
            workingDirectory: root.path,
            environment: {
              ...Platform.environment,
              'PATH': '${bin.path}:/usr/bin:/bin',
              'BLOAT_PUBLICATION_ROOT': root.path,
            },
          ),
        );
        addTearDown(child.close);
        await child.process.stdin.close();
        return child;
      }

      final normal = await invoke('normal');
      final released = File('${root.path}/release-copy');
      try {
        final watch = Stopwatch()..start();
        while (!await File('${root.path}/at-copy').exists()) {
          if (watch.elapsed > const Duration(seconds: 10)) {
            throw StateError(
              'Normal build did not reach its publication gate.',
            );
          }
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        // Normal Cargo has released its own lock, but its output is not yet
        // copied. The other variant must not enter Cargo and replace that output.
        final colliding = await (await invoke('federation')).result();
        expect(colliding.exitCode, isNot(0));
        expect(colliding.stderr, contains('Another desktop build'));
        expect(await File('${root.path}/cargo-calls').readAsLines(), [
          'NORMAL',
        ]);
      } finally {
        await released.writeAsString('publish');
      }
      expect((await normal.result()).exitCode, 0);
      final patched = await (await invoke('federation')).result();
      expect(patched.exitCode, 0);
      for (final variant in ['', '-federation']) {
        final directory = '${root.path}/.tools/tuwunel$variant-bin';
        final binary = await File('$directory/tuwunel').readAsBytes();
        final receipt = jsonDecode(
          await File('$directory/source-build.json').readAsString(),
        ) as Map;
        expect(utf8.decode(binary), variant.isEmpty ? 'NORMAL' : 'FEDERATED');
        expect(receipt['sha256'], sha256.convert(binary).toString());
        expect(
          (receipt['source'] as Map).containsKey('fixture_patch_sha256'),
          variant.isNotEmpty,
        );
      }
      // A validated cached artifact still needs no Cargo target lock or rebuild.
      await withFileLock(
        File('${root.path}/.tools/tuwunel-build.lock'),
        () async {
          expect((await (await invoke('cached-normal')).result()).exitCode, 0);
        },
      );
      expect(await File('${root.path}/cargo-calls').readAsLines(), [
        'NORMAL',
        'FEDERATED',
      ]);
    },
    timeout: const Timeout(Duration(seconds: 45)),
    onPlatform: unixPublication,
  );
}
