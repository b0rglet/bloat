import 'dart:async';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/build_tools.dart';
import 'lib/macos_artifact.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart' show ToolFailure;

Future<void> main(List<String> arguments) => cli(() async {
  if (!Platform.isMacOS || arguments.any((value) => value != '--native')) {
    throw const ToolFailure(
      'Usage: dart tool/capture_bloat_ui.dart [--native] (macOS)',
    );
  }
  if (!arguments.contains('--native')) {
    await assertFramework('debug', 'BLOAT_UI_PREVIEW_READY', kernel: true);
    await _capture(appBinary('debug'));
    return;
  }
  final tools = BuildTools();
  await tools.locked(() async {
    final output = await Directory(
      atRoot('.tools/glass-preview/${timestamp()}'),
    ).create(recursive: true);
    final environment = desktopEnvironment();
    final driver = '${output.path}/window-driver';
    await tools.run([
      'xcrun',
      'swiftc',
      '-parse-as-library',
      'tool/native_window_driver.swift',
      '-o',
      driver,
    ], environment: environment);
    final previous = int.tryParse(
      (await tools.output([driver, 'frontmost'])).trim(),
    );
    try {
      final built = await buildMacosArtifact(
        tools,
        mode: 'debug',
        kind: MacosArtifactKind.fixture,
        nativeWindows: true,
        arguments: const ['--target=lib/dev/ui_preview.dart'],
        environment: environment,
        buildLog: File('${output.path}/build.log'),
      );
      final app = '${output.path}/Bloat Glass Preview.app';
      await tools.run(['/usr/bin/ditto', built, app]);
      final info = File('$app/Contents/Info.plist');
      final metadata = await readPlist(info);
      metadata.addAll({
        'CFBundleIdentifier': 'dev.slopbot.bloat.glass-preview',
        'CFBundleName': 'Bloat Glass Preview',
        'CFBundleDisplayName': 'Bloat Glass Preview',
        'DesktopServicesNotificationNamespace': 'bloat.glass-preview',
        'LSUIElement': true,
      });
      metadata.remove('CFBundleURLTypes');
      await writePlist(info, metadata);
      await tools.run([
        'codesign',
        '--force',
        '--sign',
        '-',
        '--preserve-metadata=entitlements,flags,runtime',
        '--timestamp=none',
        app,
      ]);
      await tools.run(['codesign', '--verify', '--deep', '--strict', app]);
      await tools.run([
        'xcrun',
        'swiftc',
        'tool/capture_ui_preview.swift',
        '-o',
        atRoot('.tools/capture-ui-preview'),
      ], environment: environment);
      await _capture('$app/Contents/MacOS/Bloat');
    } finally {
      try {
        if (previous != null && previous != 0) {
          await tools.run([driver, 'activate', '$previous']);
        }
      } finally {
        await buildMacosArtifact(
          tools,
          mode: 'debug',
          kind: MacosArtifactKind.application,
          environment: environment,
          buildLog: File('${output.path}/restore.log'),
        );
      }
    }
  });
});

Future<void> _capture(String binary) async {
  final destination = atRoot('apps/bloat/build/previews');
  Directory(destination).createSync(recursive: true);
  for (final palette in ['dark', 'light', 'oneDarkVivid', 'green', 'orange']) {
    final process = await OwnedProcess.start(
      [binary],
      directory: atRoot('apps/bloat'),
      environment: {
        ...Platform.environment,
        'BLOAT_UI_PREVIEW': '1',
        'BLOAT_UI_PALETTE': palette,
      },
      credentials: false,
    );
    final ready = Completer<int>();
    final reader = process.lines.listen((line) {
      final match = RegExp(r'BLOAT_UI_PREVIEW_READY (\d+)').firstMatch(line);
      if (match != null && !ready.isCompleted) {
        ready.complete(int.parse(match[1]!));
      }
    });
    try {
      final target = await ready.future.timeout(const Duration(seconds: 30));
      requireTool(
        target == process.pid,
        'The preview must own the captured window.',
      );
      final window = (await command([
        atRoot('.tools/capture-ui-preview'),
        '$target',
      ])).stdout.toString().trim();
      requireTool(
        RegExp(r'^\d+$').hasMatch(window),
        'The fixture did not expose its owned window.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 700));
      final output = '$destination/native-$palette.png';
      await command([
        '/usr/sbin/screencapture',
        '-x',
        '-o',
        '-l',
        window,
        output,
      ]);
      stdout.writeln('Captured apps/bloat/build/previews/native-$palette.png');
    } finally {
      await process.stop();
      await reader.cancel();
    }
  }
}
