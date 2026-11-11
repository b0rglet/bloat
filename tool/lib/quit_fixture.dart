/// Headless Release AppKit fixture and private-pipe host protocol.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'build_tools.dart';
import 'macos_artifact.dart';
import 'plist.dart';
import 'tool_runtime.dart';

class QuitProbeHost {
  QuitProbeHost(this.process)
    : lines = StreamIterator(
        process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .where((line) => line.startsWith('{')),
      ),
      errors = process.stderr.drain<void>();

  final Process process;
  final StreamIterator<String> lines;
  final Future<void> errors;

  Future<void> send(Map<String, dynamic> command) async {
    process.stdin.writeln(jsonEncode(command));
    await process.stdin.flush();
  }

  Future<Map<String, dynamic>> next(
    String kind, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    Future<Map<String, dynamic>> receive() async {
      while (await lines.moveNext()) {
        final record = jsonDecode(lines.current) as Map<String, dynamic>;
        final stage = record['stage'];
        final multiAccountStage =
            stage is String &&
            RegExp(
              r'^multi-account-(login|rooms|recovery|timeline|restore|shutdown)-[1-4]$',
            ).hasMatch(stage);
        if (record['kind'] == 'stage' &&
            ({
                  'login',
                  'restore',
                  'rooms',
                  'timeline',
                  'workspace',
                }.contains(stage) ||
                multiAccountStage)) {
          stdout.writeln('Fixture stage: ${record['stage']}');
          continue;
        }
        if (record['kind'] != kind) {
          if (record['kind'] == 'failure' && multiAccountStage) {
            throw ToolFailure('Multi-account host failed during $stage.');
          }
          // Do not include raw records: ready contains synthetic credentials.
          throw ToolFailure('Quit host did not reach $kind.');
        }
        return record;
      }
      throw ToolFailure('Quit host exited before $kind.');
    }

    try {
      return await receive().timeout(timeout);
    } on TimeoutException {
      throw ToolFailure('Quit host timed out before $kind.');
    }
  }

  Future<void> close() async {
    process.kill(ProcessSignal.sigkill);
    await process.exitCode;
    await lines.cancel();
    await errors;
    try {
      await process.stdin.close();
    } catch (_) {}
  }
}

Future<void> runQuitHost(
  BuildTools tools, {
  String target = 'integration_test/quit_probe.dart',
  String outputName = 'quit-latency',
  required Future<void> Function(
    String executable,
    Map<String, String> environment,
    Directory output,
  )
  exercise,
}) async {
  try {
    await withQuitProbeHost(
      tools,
      target: target,
      outputName: outputName,
      exercise: exercise,
    );
  } finally {
    final output = Directory('${tools.root.path}/.tools/$outputName');
    await output.create(recursive: true);
    stdout.writeln('Restoring and auditing the normal Release app.');
    await buildMacosArtifact(
      tools,
      mode: 'release',
      kind: MacosArtifactKind.application,
      arguments: const ['--no-pub', '--target=lib/main.dart'],
      buildLog: File('${output.path}/normal-build.log'),
      auditLog: File('${output.path}/normal-audit.log'),
      environment: _quitEnvironment,
    );
  }
}

Map<String, String> get _quitEnvironment => {
  ...Platform.environment,
  'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
  'FLUTTER_MACOS_ARM64_ONLY': 'true',
};

/// Builds and disposes the ad-hoc fixture only. Callers using shared app build
/// products must use [runQuitHost] so the normal Release app is restored.
/// This entry point is for disposable, isolated checkouts without a local signer.
Future<void> withQuitProbeHost(
  BuildTools tools, {
  required String target,
  required String outputName,
  required Future<void> Function(
    String executable,
    Map<String, String> environment,
    Directory output,
  )
  exercise,
}) async {
  final output = Directory('${tools.root.path}/.tools/$outputName');
  await output.create(recursive: true);
  final temporary = await output.createTemp('host-');
  final app = Directory('${temporary.path}/Quit Probe.app');
  final environment = _quitEnvironment;
  final executable = '${app.path}/Contents/MacOS/QuitProbe';
  try {
    stdout.writeln('Building the headless Release quit fixture.');
    final built = await buildMacosArtifact(
      tools,
      mode: 'release',
      kind: MacosArtifactKind.fixture,
      arguments: ['--no-pub', '--target=$target'],
      buildLog: File('${output.path}/fixture-build.log'),
      environment: environment,
    );
    await Directory('${app.path}/Contents/MacOS').create(recursive: true);
    await tools.run([
      '/usr/bin/ditto',
      '$built/Contents/Frameworks',
      '${app.path}/Contents/Frameworks',
    ]);
    await writePlist(File('${app.path}/Contents/Info.plist'), {
      'CFBundleIdentifier': 'dev.slopbot.bloat.quit-probe',
      'CFBundleName': 'Quit Probe',
      'CFBundleExecutable': 'QuitProbe',
      'CFBundlePackageType': 'APPL',
      'CFBundleVersion': '1',
      'LSUIElement': true,
    });
    final flutter = File(
      (await tools.output(['/usr/bin/which', 'flutter'])).trim(),
    ).resolveSymbolicLinksSync();
    final headers =
        '${File(flutter).parent.parent.path}/bin/cache/artifacts/'
        'engine/darwin-x64/FlutterMacOS.xcframework/macos-arm64_x86_64';
    await tools.run([
      'xcrun',
      'swiftc',
      '-swift-version',
      '5',
      '-parse-as-library',
      '-F',
      headers,
      '-Xlinker',
      '-rpath',
      '-Xlinker',
      '@executable_path/../Frameworks',
      '${tools.root.path}/tool/quit_probe_host.swift',
      '${tools.root.path}/tool/quit_probe_deadline.swift',
      '${tools.root.path}/apps/bloat/macos/Runner/AppQuitPresentation.swift',
      '-o',
      executable,
    ], environment: environment);
    // This disposable test host uses no OS vault and intentionally has no app
    // sandbox: its encrypted store lives in the fixture's private directory.
    final entitlements = File('${temporary.path}/host.entitlements');
    await writePlist(entitlements, {
      'com.apple.security.cs.disable-library-validation': true,
    });
    await tools.run([
      'codesign',
      '--force',
      '--sign',
      '-',
      '--entitlements',
      entitlements.path,
      '--timestamp=none',
      '--options',
      'runtime',
      app.path,
    ]);
    await tools.run(['codesign', '--verify', '--deep', '--strict', app.path]);
    await exercise(executable, environment, output);
  } finally {
    await temporary.delete(recursive: true);
  }
}
