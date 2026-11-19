// Disposable AppKit host for the production desktop plugin, with real delegates.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'lib/desktop_acceptance.dart';
import 'lib/plist.dart';

class NativeBuild {
  const NativeBuild(this.binary, this.driver, this.frameworks);
  final String binary, driver, frameworks;
}

Future<NativeBuild> buildHost() async {
  final destination = atRoot('.tools/native-desktop');
  Directory(destination).createSync(recursive: true);
  final flutter = (await command(['/usr/bin/which', 'flutter'])).stdout
      .toString()
      .trim();
  final sdk = File(flutter).resolveSymbolicLinksSync();
  final sdkRoot = File(sdk).parent.parent.path;
  final frameworks =
      '$sdkRoot/bin/cache/artifacts/engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64';
  final sources = atRoot(
    'packages/desktop_services/macos/desktop_services/Sources/desktop_services',
  );
  final binary = '$destination/NativeAcceptance',
      driver = '$destination/NativeUIDriver';
  await command(
    [
      'xcrun',
      'swiftc',
      '-swift-version',
      '5',
      '-D',
      'DEBUG',
      '-F',
      frameworks,
      '-Xlinker',
      '-rpath',
      '-Xlinker',
      '@executable_path/../Frameworks',
      for (final name in [
        'NotificationGate.swift',
        'DesktopDropGate.swift',
        'DesktopFiles.swift',
        'DesktopClipboardImage.swift',
        'DesktopFileTransfer.swift',
        'DesktopStorage.swift',
        'DesktopCredentialsView.swift',
        'DesktopCredentialsFactory.swift',
        'DesktopMediaView.swift',
        'DesktopMediaFactory.swift',
        'DesktopContentHost.swift',
        'DesktopWindowMaterial.swift',
        'DesktopServicesPlugin.swift',
      ])
        '$sources/$name',
      atRoot('tool/native_desktop_host.swift'),
      '-o',
      binary,
    ],
    environment: desktopEnvironment(),
    timeout: const Duration(minutes: 10),
  );
  await command(
    [
      'xcrun',
      'swiftc',
      atRoot('tool/native_browser_policy.swift'),
      atRoot('tool/native_ui_driver.swift'),
      '-o',
      driver,
    ],
    environment: desktopEnvironment(),
    timeout: const Duration(minutes: 10),
  );
  return NativeBuild(binary, driver, frameworks);
}

class NativeReply {
  final _completer = Completer<Map<String, dynamic>>();
  bool get completed => _completer.isCompleted;
  Future<Map<String, dynamic>> get future => _completer.future;
  void complete(Map<String, dynamic> value) {
    if (!completed) _completer.complete(value);
  }
}

class NativeHost {
  NativeHost._(this.app, this.name, this.driver, this.process) {
    _exit = process.exitCode.then((value) {
      _code = value;
      return value;
    });
    _reader = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            try {
              final value = object(jsonDecode(line));
              if (value.containsKey('ready')) {
                if (!_ready.isCompleted) _ready.complete(value);
              } else {
                _replies.remove(value['id'])?.complete(value);
              }
            } on FormatException {
              /* Native non-protocol startup output. */
            }
          },
          onDone: () {
            if (!_ready.isCompleted) {
              _ready.completeError(
                StateError('Native fixture exited before readiness.'),
              );
            }
            for (final reply in _replies.values) {
              reply.complete({'error': 'processExited'});
            }
            _replies.clear();
          },
        );
    _errors = process.stderr.drain<void>();
  }
  final String app, name, driver;
  final Process process;
  final _ready = Completer<Map<String, dynamic>>();
  Future<Map<String, dynamic>> get ready => _ready.future;
  final _replies = <int, NativeReply>{};
  int _serial = 0;
  int? _code;
  late final StreamSubscription<String> _reader;
  late final Future<void> _errors;
  late final Future<int> _exit;

  /// Attach an already-owned protocol child, including windowless fixtures.
  static NativeHost attachProcess(Process process) =>
      NativeHost._('', 'Headless native fixture', '', process);
  static Future<NativeHost> start(
    NativeBuild build,
    String name,
    String identifier,
  ) async {
    final app = '${File(build.binary).parent.path}/$name.app';
    Directory('$app/Contents/MacOS').createSync(recursive: true);
    Directory('$app/Contents/Frameworks').createSync(recursive: true);
    File(build.binary).copySync('$app/Contents/MacOS/NativeAcceptance');
    await command([
      '/usr/bin/ditto',
      '${build.frameworks}/FlutterMacOS.framework',
      '$app/Contents/Frameworks/FlutterMacOS.framework',
    ]);
    await writePlist(File('$app/Contents/Info.plist'), {
      'CFBundleIdentifier': identifier,
      'CFBundleName': name,
      'CFBundleDisplayName': name,
      'CFBundleExecutable': 'NativeAcceptance',
      'CFBundlePackageType': 'APPL',
      'CFBundleVersion': '1',
      'DesktopServicesTesting': true,
    });
    await command([
      'codesign',
      '--force',
      '--sign',
      '-',
      '--timestamp=none',
      app,
    ]);
    await command(['codesign', '--verify', '--deep', '--strict', app]);
    await command([launchServicesRegister, '-f', app]);
    final host = NativeHost._(
      app,
      name,
      build.driver,
      await Process.start(
        '$app/Contents/MacOS/NativeAcceptance',
        [],
        workingDirectory: rootPath,
      ),
    );
    try {
      await host._ready.future.timeout(const Duration(seconds: 15));
      await command([
        notificationHelper,
        '--activate',
        '${host.process.pid}',
      ], timeout: const Duration(seconds: 5));
      return host;
    } catch (_) {
      await host.close();
      rethrow;
    }
  }

  NativeReply begin(
    String method, {
    Map<String, dynamic> arguments = const {},
  }) {
    final id = ++_serial, reply = NativeReply();
    _replies[id] = reply;
    process.stdin.writeln(
      jsonEncode({'id': id, 'method': method, 'arguments': arguments}),
    );
    return reply;
  }

  Future<dynamic> call(
    String method, {
    Map<String, dynamic> arguments = const {},
  }) async {
    final reply = await begin(
      method,
      arguments: arguments,
    ).future.timeout(const Duration(seconds: 20));
    requireTool(
      !reply.containsKey('error'),
      'Native result: ${reply['error']}',
    );
    return reply['value'];
  }

  Future<Map<String, dynamic>> ui({
    Map<String, dynamic> arguments = const {},
  }) => commandJson(
    [driver],
    input: '${jsonEncode({'name': name, ...arguments})}\n',
    timeout: const Duration(seconds: 8),
  );
  Future<void> close() async {
    try {
      if (_code == null) {
        await call('notifications.clearAll');
        await call('host.quit');
        await _exit.timeout(const Duration(seconds: 10));
      }
    } finally {
      if (_code == null) {
        process.kill();
        try {
          await _exit.timeout(const Duration(seconds: 10));
        } on TimeoutException {
          process.kill(ProcessSignal.sigkill);
          await _exit;
        }
      }
      await process.stdin.close();
      await _reader.cancel();
      await _errors;
      if (app.isNotEmpty) {
        await command([launchServicesRegister, '-u', app], checked: false);
      }
    }
  }
}

const launchServicesRegister =
    '/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister';
