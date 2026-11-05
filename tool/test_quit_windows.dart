// Offscreen AppKit regression only: no app rebuild, Dart engine or OS vault.
import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';

Future<void> main(List<String> arguments) => toolMain(() async {
  if (arguments.isNotEmpty || !Platform.isMacOS) {
    throw const ToolFailure('Run on macOS with no arguments.');
  }
  final tools = BuildTools();
  final flutter = File(
    (await tools.output(['/usr/bin/which', 'flutter'])).trim(),
  ).resolveSymbolicLinksSync();
  final framework =
      '${File(flutter).parent.parent.path}/bin/cache/artifacts/'
      'engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64';
  final parent = Directory('${tools.root.path}/.tools/desktop-services');
  await parent.create(recursive: true);
  final temporary = await parent.createTemp('quit-windows-');
  registerToolCleanup(() => temporary.delete(recursive: true));
  final executable = '${temporary.path}/test-quit-windows';
  final environment = {
    ...Platform.environment,
    'DEVELOPER_DIR':
        Platform.environment['DEVELOPER_DIR'] ??
        '/Applications/Xcode.app/Contents/Developer',
  };
  await tools.run([
    'xcrun',
    'swiftc',
    '-swift-version',
    '5',
    '-parse-as-library',
    '-F',
    framework,
    '-Xlinker',
    '-rpath',
    '-Xlinker',
    framework,
    'apps/bloat/macos/Runner/AppQuitPresentation.swift',
    'packages/desktop_services/macos/desktop_services/Sources/desktop_services/DesktopContentHost.swift',
    'tool/native_quit_windows.swift',
    '-o',
    executable,
  ], environment: environment);
  final code = await tools.launch([
    executable,
  ], timeout: const Duration(seconds: 30));
  if (code != 0) {
    throw ToolFailure('Native quit window regression failed.', exitCode: code);
  }
});
