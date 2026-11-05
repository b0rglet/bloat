import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';

Future<void> runEngines(
  bool release, {
  BuildTools? tools,
  String? flutterSdk,
}) async {
  tools ??= BuildTools();
  final context = tools;
  final mode = release ? 'release' : 'debug';
  final destination = Directory('${context.root.path}/.tools/desktop-services');
  await destination.create(recursive: true);
  final temporary = await destination.createTemp('engine-host-');
  final app = Directory('${temporary.path}/Desktop Engine Test.app');
  final source =
      '${context.root.path}/packages/desktop_services/macos/desktop_services/Sources/desktop_services';
  final product = release ? 'Release' : 'Debug';
  final built =
      '${context.root.path}/apps/bloat/build/macos/Build/Products/$product/Bloat.app';
  final environment = {
    ...Platform.environment,
    'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
    'FLUTTER_MACOS_ARM64_ONLY': 'true',
  };
  final application = Directory('${context.root.path}/apps/bloat');
  try {
    flutterSdk ??= File(
      (await context.output(['/usr/bin/which', 'flutter'])).trim(),
    ).resolveSymbolicLinksSync();
    final sdk = Directory(flutterSdk).parent.parent.path;
    final headers =
        '$sdk/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64';
    await context.run(
      [
        'flutter',
        'build',
        'macos',
        '--$mode',
        '--target=integration_test/bridge_smoke_test.dart',
      ],
      cwd: application,
      environment: environment,
    );
    await context.run(['codesign', '--verify', '--deep', '--strict', built]);
    await Directory('${app.path}/Contents/MacOS').create(recursive: true);
    await context.run([
      '/usr/bin/ditto',
      '$built/Contents/Frameworks',
      '${app.path}/Contents/Frameworks',
    ]);
    await writePlist(File('${app.path}/Contents/Info.plist'), {
      'CFBundleIdentifier': 'dev.slopbot.bloat.desktop-engine-test',
      'CFBundleName': 'Desktop Engine Test',
      'CFBundleExecutable': 'DesktopEngineTest',
      'CFBundlePackageType': 'APPL',
      'CFBundleVersion': '1',
      'LSUIElement': true,
      'DesktopServicesTesting': true,
    });
    await context.run([
      'xcrun',
      'swiftc',
      '-swift-version',
      '5',
      '-D',
      'DEBUG',
      '-F',
      headers,
      '-Xlinker',
      '-rpath',
      '-Xlinker',
      '@executable_path/../Frameworks',
      for (final name in [
        'NotificationGate.swift',
        'DesktopDropGate.swift',
        'DesktopFiles.swift',
        'DesktopContentHost.swift',
        'DesktopServicesPlugin.swift',
      ])
        '$source/$name',
      '${context.root.path}/packages/desktop_services/test/native_engine_host.swift',
      '-o',
      '${app.path}/Contents/MacOS/DesktopEngineTest',
    ], environment: environment);
    final entitlements = release
        ? 'Release.entitlements'
        : 'DebugProfile.entitlements';
    await context.run([
      'codesign',
      '--force',
      '--sign',
      '-',
      '--entitlements',
      '${context.root.path}/apps/bloat/macos/Runner/$entitlements',
      '--timestamp=none',
      if (release) ...['--options', 'runtime'],
      app.path,
    ]);
    await context.run(['codesign', '--verify', '--deep', '--strict', app.path]);
    final code = await context.launch(
      ['${app.path}/Contents/MacOS/DesktopEngineTest'],
      environment: environment,
      timeout: const Duration(seconds: 30),
    );
    if (code != 0) {
      throw ToolFailure('Desktop engine acceptance failed.', exitCode: code);
    }
  } finally {
    try {
      await context.run(
        ['flutter', 'build', 'macos', '--$mode'],
        cwd: application,
        environment: environment,
      );
    } finally {
      await temporary.delete(recursive: true);
    }
  }
}

Future<void> desktopEngineTest(
  List<String> arguments, {
  BuildTools? tools,
  String? flutterSdk,
}) async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln('Usage: dart tool/desktop_engine_test.dart [--release]');
    return;
  }
  if (arguments.any((arg) => arg != '--release')) {
    throw ToolFailure('Usage: dart tool/desktop_engine_test.dart [--release]');
  }
  tools ??= BuildTools();
  final context = tools;
  await context.locked(
    () => runEngines(
      arguments.contains('--release'),
      tools: context,
      flutterSdk: flutterSdk,
    ),
  );
}

Future<void> main(List<String> arguments) async {
  exitCode = await reportTool(() => desktopEngineTest(arguments));
}
