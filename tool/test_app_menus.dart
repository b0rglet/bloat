// Native menu dispatch and window restoration without a running Dart engine.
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
  final temporary = await parent.createTemp('app-menus-');
  registerToolCleanup(() => temporary.delete(recursive: true));
  // The fixture owns main(); compile the real delegate with only its entrypoint
  // annotation removed. All action/channel/quit behavior remains unchanged.
  final source = await File(
    '${tools.root.path}/apps/bloat/macos/Runner/AppDelegate.swift',
  ).readAsString();
  if ('@main\n'.allMatches(source).length != 1) {
    throw const ToolFailure(
      'Could not isolate the application delegate entrypoint.',
    );
  }
  final delegate = File('${temporary.path}/AppDelegate.swift');
  await delegate.writeAsString(source.replaceFirst('@main\n', ''));
  final executable = '${temporary.path}/test-app-menus';
  await tools.run(
    [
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
      delegate.path,
      'apps/bloat/macos/Runner/AppQuitPresentation.swift',
      'apps/bloat/macos/Runner/AppProcessOwner.swift',
      'apps/bloat/macos/Runner/AppWindowHost.swift',
      'apps/bloat/macos/Runner/DesktopPreferences.swift',
      'tool/native_app_menus.swift',
      '-o',
      executable,
    ],
    environment: {
      ...Platform.environment,
      'DEVELOPER_DIR':
          Platform.environment['DEVELOPER_DIR'] ??
          '/Applications/Xcode.app/Contents/Developer',
    },
  );
  final code = await tools.launch([
    executable,
    '${tools.root.path}/apps/bloat/macos/Runner/Base.lproj/MainMenu.xib',
  ], timeout: const Duration(seconds: 30));
  if (code != 0) {
    throw ToolFailure(
      'Native application menu regression failed.',
      exitCode: code,
    );
  }
  final failedHost = await captureResult([
    executable,
    '--failed-host',
  ], cwd: tools.root);
  if (failedHost.exitCode != 1 ||
      !(failedHost.stderr as String).contains(
        'Bloat could not initialize its native window host.',
      )) {
    throw const ToolFailure(
      'Native window-host failure must exit with a clear launch diagnostic.',
    );
  }
});
