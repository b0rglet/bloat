// Production native host and plugin with synthetic data; no account/vault use.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/macos_artifact.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';

Future<void> main(List<String> arguments) => toolMain(() async {
  if (!Platform.isMacOS || arguments.any((arg) => arg != '--foreground')) {
    throw const ToolFailure(
      'Usage: dart tool/test_app_windows.dart [--foreground] (macOS)',
    );
  }
  final foreground = arguments.contains('--foreground');
  final tools = BuildTools();
  await tools.locked(() async {
    final output = await Directory(
      '${tools.root.path}/.tools/app-windows/${timestamp()}',
    ).create(recursive: true);
    final environment = desktopEnvironment();
    final app = '${output.path}/Bloat Window Acceptance.app';
    final driver = '${output.path}/window-driver';
    final report = <String, Object?>{
      'complete': false,
      'foreground': foreground,
      'runs': <Object?>[],
    };
    int? previous;
    var builtFixture = false;
    try {
      await tools.run([
        'xcrun',
        'swiftc',
        '-parse-as-library',
        'tool/native_window_driver.swift',
        '-o',
        driver,
      ], environment: environment);
      previous = int.tryParse(
        (await tools.output([driver, 'frontmost'])).trim(),
      );
      builtFixture = true;
      final built = await buildMacosArtifact(
        tools,
        mode: 'debug',
        kind: MacosArtifactKind.fixture,
        nativeWindows: true,
        arguments: const ['--target=lib/dev/windowing_probe.dart'],
        environment: environment,
        buildLog: File('${output.path}/build.log'),
      );
      await tools.run(['/usr/bin/ditto', built, app]);
      final info = File('$app/Contents/Info.plist');
      final metadata = await readPlist(info);
      metadata.addAll({
        'CFBundleIdentifier': 'dev.slopbot.bloat.window-acceptance',
        'CFBundleName': 'Bloat Window Acceptance',
        'CFBundleDisplayName': 'Bloat Window Acceptance',
        'DesktopServicesTesting': true,
        'DesktopServicesNotificationNamespace': 'bloat.window-acceptance',
        'LSUIElement': true,
      });
      metadata.remove('CFBundleURLTypes');
      await writePlist(info, metadata);
      await tools.run([
        '/usr/bin/codesign',
        '--force',
        '--sign',
        '-',
        '--preserve-metadata=entitlements,flags,runtime',
        '--timestamp=none',
        app,
      ]);
      await tools.run([
        '/usr/bin/codesign',
        '--verify',
        '--deep',
        '--strict',
        app,
      ]);
      for (final mode in ['normal', 'stalled_dart', 'stalled_main']) {
        final child = await Process.start(
          '$app/Contents/MacOS/Bloat',
          [],
          environment: {
            ...environment,
            'BLOAT_WINDOWING_MODE': mode,
            if (foreground) 'BLOAT_WINDOWING_FOREGROUND': '1',
          },
          includeParentEnvironment: false,
        );
        final log = File('${output.path}/$mode.log').openWrite();
        Map<String, dynamic>? result;
        String? failure;
        double? nativeQuit;
        final out = child.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .forEach((line) {
              log.writeln(line);
              if (line.startsWith('BLOAT_WINDOWS_RESULT ')) {
                result = jsonDecode(line.substring(21)) as Map<String, dynamic>;
              }
              if (line.startsWith('BLOAT_WINDOWS_FAILURE ')) {
                failure = line.substring(22);
              }
              if (line.startsWith('BLOAT_WINDOWS_NATIVE_QUIT ')) {
                nativeQuit = double.parse(line.substring(26));
              }
            });
        final err = child.stderr.transform(utf8.decoder).forEach(log.write);
        int code;
        try {
          code = await child.exitCode.timeout(const Duration(seconds: 45));
        } on TimeoutException {
          child.kill(ProcessSignal.sigkill);
          await child.exitCode;
          code = -1;
        }
        final observedExit = DateTime.now().microsecondsSinceEpoch / 1000000;
        await Future.wait([out, err]);
        await log.close();
        final elapsed = nativeQuit == null
            ? null
            : (observedExit - nativeQuit!) * 1000;
        final passed =
            code == 0 &&
            result != null &&
            failure == null &&
            elapsed != null &&
            elapsed < 300;
        final sample = {
          'mode': mode,
          'exitCode': code,
          'observedQuitMs': elapsed,
          'passed': passed,
          'result': result,
          'failure': failure,
        };
        (report['runs']! as List).add(sample);
        stdout.writeln(jsonEncode(sample));
        if (!passed) {
          throw ToolFailure(
            'Native window acceptance failed; see ${output.path}/$mode.log',
          );
        }
      }
      report['complete'] = true;
    } finally {
      try {
        if (foreground && previous != null && previous != 0) {
          await tools.run([driver, 'activate', '$previous']);
          report['previousFrontmostRestored'] = true;
        }
      } finally {
        // Restoring the user's frontmost app must not prevent restoring normal
        // build products if AppKit declines that separate activation request.
        try {
          if (builtFixture) {
            await buildMacosArtifact(
              tools,
              mode: 'debug',
              kind: MacosArtifactKind.application,
              arguments: const ['--target=lib/main.dart'],
              environment: environment,
              buildLog: File('${output.path}/restore.log'),
            );
            report['normalDebugRestored'] = true;
          }
        } finally {
          await File('${output.path}/result.json')
              .writeAsString(prettyJson(report));
          stdout.writeln('Window acceptance evidence: ${output.path}');
        }
      }
    }
  });
});
