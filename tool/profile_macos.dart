import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/desktop_acceptance.dart' show restoreNormalBuilds, timestamp;
import 'lib/tool_runtime.dart';

// Drive and restoration share the existing process-group supervisor. Keep
// console output live while retaining a log for each operation in the report.
class _ProfileTools extends BuildTools {
  _ProfileTools(this.logs);
  final Directory logs;
  int _step = 0;

  @override
  Future<ProcessResult> run(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
    bool quiet = false,
  }) async {
    await logged(
      command,
      File('${logs.path}/command-${++_step}.log'),
      cwd: cwd,
      environment: environment,
      tee: !quiet,
    );
    return ProcessResult(0, 0, '', '');
  }
}

Future<void> profileMacos() async {
  final inherited = Platform.environment;
  String configured(String name, String fallback) =>
      inherited[name]?.isNotEmpty == true ? inherited[name]! : fallback;
  final output = Directory(
    '${repoRoot.path}/.tools/performance/${timestamp()}',
  );
  final environment = {
    ...inherited,
    'DEVELOPER_DIR': configured(
      'DEVELOPER_DIR',
      '/Applications/Xcode.app/Contents/Developer',
    ),
    'FLUTTER_MACOS_ARM64_ONLY': 'true',
    'BLOAT_PROFILE_OUTPUT': output.path,
  };
  final tools = _ProfileTools(output);
  await tools.locked(() async {
    await output.create(recursive: true);
    final version = await tools.result([
      'flutter',
      '--version',
      '--machine',
    ], environment: environment);
    await File('${output.path}/flutter.json')
        .writeAsString(version.stdout as String);
    stderr.write(version.stderr);
    // Preparation failures have not replaced the normal products and must not
    // start builds. Once drive begins, both normal products are restored even
    // after interruption; a later restoration failure retains its exit status.
    try {
      await tools.run(
        [
          'flutter',
          'drive',
          '-d',
          'macos',
          '--profile',
          '--driver=test_driver/performance.dart',
          '--target=integration_test/performance_test.dart',
          '--dart-define=BLOAT_PROFILE_SOAK_SECONDS=${configured('BLOAT_PROFILE_SOAK_SECONDS', '60')}',
          '--dart-define=BLOAT_PROFILE_IDLE_SECONDS=${configured('BLOAT_PROFILE_IDLE_SECONDS', '30')}',
          '--dart-define=BLOAT_PROFILE_FORMATTED=${configured('BLOAT_PROFILE_FORMATTED', 'false')}',
        ],
        cwd: Directory('${tools.root.path}/apps/bloat'),
        // Keep the local signing identity but build this fixture without the
        // hardened runtime: its library validation rejects the separately
        // signed Flutter framework at launch. The restored builds keep it.
        environment: {
          ...environment,
          'FLUTTER_XCODE_ENABLE_HARDENED_RUNTIME': 'NO',
        },
      );
    } finally {
      await restoreNormalBuilds(environment, 'profile', tools: tools);
    }
  });
}

Future<void> main() async {
  exitCode = await reportTool(profileMacos);
}
