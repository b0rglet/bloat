import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import '../packages/bloat_matrix/tool/apple_webrtc.dart';
import '../packages/bloat_matrix/tool/native_build_error.dart';
import 'lib/tool_runtime.dart';
import 'webrtc_apple.dart' as cli;

const mac = 'aarch64-apple-darwin';
const intel = 'x86_64-apple-darwin';
const pin = '/nix/store/00000000000000000000000000000000-livekit-webrtc-$mac';

String digest(String text) => sha256.convert(utf8.encode(text)).toString();

void main() {
  late Directory root;
  late File record;
  setUp(() {
    root = Directory.systemTemp.createTempSync('bloat-webrtc-');
    record = File('${root.path}/rust/webrtc-libraries.toml')
      ..createSync(recursive: true);
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('pins bind the exact store name to one target', () {
    record.writeAsStringSync('# Apple\n$mac = "$pin"\n');
    expect(recordedWebRtc(record), {mac: pin});
    for (final text in [
      '$intel = "$pin"',
      '$mac = "$pin"\n$mac = "$pin"',
      '$mac = "/tmp/libwebrtc.a"',
      '$mac = "$pin/../other"',
    ]) {
      record.writeAsStringSync(text);
      expect(() => recordedWebRtc(record), throwsA(isA<NativeBuildFailure>()));
    }
  });

  test('no automatic build can create a missing pin', () async {
    await expectLater(
      prepareAppleWebRtc(root, [mac]),
      throwsA(
        isA<NativeBuildFailure>().having(
          (e) => e.message,
          'message',
          contains(mac),
        ),
      ),
    );
    expect(record.readAsStringSync(), isEmpty);
  });

  test(
    'a cold Apple build checks the requested WebRTC result before Cargo',
    () async {
      record.writeAsStringSync('$mac = "$pin"\n');
      for (final file in ['flake.nix', 'flake.lock', 'dnix.lock']) {
        File('${root.path}/$file').createSync();
      }
      File('${root.path}/dnix.json').writeAsStringSync(
        jsonEncode({
          'targets': [mac],
        }),
      );
      for (final args in [
        ['init', '-q'],
        ['add', '.'],
      ]) {
        final result = await Process.run(
          'git',
          args,
          workingDirectory: root.path,
        );
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }
      // Only the Nix process is simulated. A different content address must
      // stop the normal production path before it can root or use the result.
      final nix = File('${root.path}/nix')
        ..writeAsStringSync('''#!/bin/sh
echo "\$@" >> calls
echo "$mac /nix/store/11111111111111111111111111111111-livekit-webrtc-$mac"
''');
      PosixTools.instance.chmod(nix.path, 0x1c0);
      final build = File('${root.path}/build.dart')
        ..writeAsStringSync('''
import 'dart:io';
import '${File('${repoRoot.path}/packages/bloat_matrix/tool/native_build.dart').uri}';
Future<void> main() async {
  await buildSource(Directory.current, '$mac', Directory('out'));
}
''');
      final result = await Process.run(
        Platform.resolvedExecutable,
        [
          '--packages=${repoRoot.path}/.dart_tool/package_config.json',
          build.path,
        ],
        workingDirectory: root.path,
        environment: {'PATH': '${root.path}:${Platform.environment['PATH']}'},
      );
      expect(result.exitCode, isNonZero);
      expect(result.stderr, contains('but $pin is recorded'));
      expect(result.stderr, contains('dart tool/webrtc_apple.dart $mac'));
      final calls = File('${root.path}/calls').readAsLinesSync();
      expect(calls, hasLength(1));
      expect(
        calls.single,
        contains('develop --no-update-lock-file .#webrtc-apple'),
      );
      expect(calls.single, endsWith('webrtc-apple-build $mac'));
      expect(record.readAsStringSync(), '$mac = "$pin"\n');
    },
    skip:
        Platform.isWindows ||
        (Platform.isMacOS && Abi.current() == Abi.macosX64),
  );

  test(
    'Mac-only notices accept other bundled components and reject changes',
    () {
      final file = File('${root.path}/LICENSE.md')
        ..writeAsStringSync('# webrtc\n```\nA &amp; B\n```\n');
      final paths = {mac: root.path, intel: '${root.path}/absent'};
      const bundle = '# webrtc\n\nA & B\n\n# nasm\n\nIntel only\n';
      void check() => cli.checkNotices(
        paths,
        [mac],
        bundled: bundle,
        checksum: digest(bundle),
      );
      check();
      expect(
        () => cli.checkNotices(
          paths,
          [mac],
          bundled: bundle,
          checksum: digest('tampered'),
        ),
        throwsA(isA<ToolFailure>()),
      );
      file.writeAsStringSync('# webrtc\n```\nA &amp; C\n```\n');
      expect(check, throwsA(isA<ToolFailure>()));
      file.deleteSync();
      expect(check, throwsA(isA<ToolFailure>()));
    },
  );

  test('a full check still requires the exact union', () {
    File('${root.path}/LICENSE.md')
        .writeAsStringSync('# webrtc\n```\nShared\n```\n');
    final paths = {for (final target in appleTargets) target: root.path};
    void check(String text) => cli.checkNotices(
      paths,
      appleTargets,
      bundled: text,
      checksum: digest(text),
    );
    const bundle = '# webrtc\n\nShared\n';
    check(bundle);
    expect(
      () => check('$bundle\n# stale\n\nExtra\n'),
      throwsA(isA<ToolFailure>()),
    );
  });
}
