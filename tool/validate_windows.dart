// Native Windows acceptance preparation. Runs local fixtures and builds an
// unsigned candidate; never starts Bloat, installs it, or changes registrations.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:xml/xml.dart';

import 'lib/build_tools.dart';
import 'lib/nsis.dart' show NsisFailure, workspaceWslDistribution;
import 'lib/tool_runtime.dart' show ToolFailure;
import 'package_windows.dart';

class WindowsValidationHost {
  const WindowsValidationHost({
    required this.abi,
    required this.nativeMachine,
    required this.dartExecutable,
    required this.osVersion,
  });
  final Abi abi;
  final int nativeMachine;
  final String dartExecutable, osVersion;

  String get architecture {
    final machine = switch (abi) {
      Abi.windowsX64 => 0x8664,
      Abi.windowsArm64 => 0xaa64,
      _ => throw const ToolFailure(
        'Run validation with native Windows x64 or ARM64 Flutter/Dart.',
      ),
    };
    if (machine != nativeMachine) {
      throw const ToolFailure(
        'Use Flutter/Dart matching the native Windows CPU. Emulation is not a native acceptance run.',
      );
    }
    return machine == 0xaa64 ? 'arm64' : 'x86_64';
  }

  static WindowsValidationHost current() {
    if (!Platform.isWindows) {
      throw const ToolFailure(
        'This command needs Windows. On this host use tool/test_windows_native.dart and tool/cross_windows_native.dart.',
      );
    }
    final kernel = DynamicLibrary.open('kernel32.dll');
    final process = kernel
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'GetCurrentProcess',
        )();
    final query = kernel
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint16>, Pointer<Uint16>),
          int Function(Pointer<Void>, Pointer<Uint16>, Pointer<Uint16>)
        >('IsWow64Process2');
    final machines = calloc<Uint16>(2);
    try {
      if (query(process, machines, machines + 1) == 0) {
        throw const ToolFailure(
          'Could not determine the native Windows architecture.',
        );
      }
      return WindowsValidationHost(
        abi: Abi.current(),
        nativeMachine: machines[1],
        dartExecutable: Platform.resolvedExecutable,
        osVersion: Platform.operatingSystemVersion,
      );
    } finally {
      calloc.free(machines);
    }
  }
}

const windowsFixtures = [
  'notification_gate_test',
  'protected_store_test',
  'startup_router_test',
  'startup_arguments_test',
  'desktop_codec_test',
  'file_operation_queue_test',
  'windows_store_native_test',
  'windows_activation_native_test',
  'windows_services_native_test',
  'windows_runner_native_test',
];

Future<Map<String, Object?>> _source(BuildTools tools) async {
  final names =
      (await tools.output([
          'git',
          'ls-files',
          '--cached',
          '--others',
          '--exclude-standard',
          '-z',
        ])).split('\u0000').where((value) => value.isNotEmpty).toSet().toList()
        ..sort();
  final files = <String, Object?>{};
  for (final name in names) {
    final path = p.join(tools.root.path, name);
    files[name] = switch (await FileSystemEntity.type(
      path,
      followLinks: false,
    )) {
      FileSystemEntityType.file =>
        sha256.convert(await File(path).readAsBytes()).toString(),
      FileSystemEntityType.link => {'link': await Link(path).target()},
      FileSystemEntityType.notFound => null,
      _ => throw const ToolFailure('Unsupported source entry in the checkout.'),
    };
  }
  return {
    'commit': await tools.output(['git', 'rev-parse', 'HEAD']),
    'status': await tools.output(['git', 'status', '--porcelain=v1', '-z']),
    'index_sha256': sha256
        .convert(
          utf8.encode(await tools.output(['git', 'ls-files', '--stage', '-z'])),
        )
        .toString(),
    'files': files,
  };
}

String _digest(Object value) =>
    sha256.convert(utf8.encode(jsonEncode(value))).toString();

String? _distribution(Directory root) {
  try {
    return workspaceWslDistribution(root);
  } on NsisFailure catch (error) {
    throw ToolFailure(error.message);
  }
}

Future<List<Map<String, Object>>> _fixtures(
  Directory output,
  int machine,
) async {
  final document = XmlDocument.parse(
    await File('${output.path}/native-tests.xml').readAsString(),
  );
  final cases = document.findAllElements('testcase').toList();
  if (cases.length != windowsFixtures.length ||
      cases.map((value) => value.getAttribute('name')).toSet().length !=
          windowsFixtures.length ||
      !cases.every(
        (value) =>
            windowsFixtures.contains(value.getAttribute('name')) &&
            value.getAttribute('status') == 'run' &&
            value.findAllElements('failure').isEmpty &&
            value.findAllElements('error').isEmpty &&
            value.findAllElements('skipped').isEmpty,
      )) {
    throw const ToolFailure(
      'The native fixture report is incomplete or contains failures/skips.',
    );
  }
  return [
    for (final name in windowsFixtures)
      await (() async {
        final bytes = await File(
          '${output.path}/native-tests/Release/$name.exe',
        ).readAsBytes();
        if (inspectWindowsImage(bytes).machine != machine) {
          throw const ToolFailure(
            'A native fixture has the wrong CPU architecture.',
          );
        }
        return <String, Object>{
          'name': name,
          'sha256': sha256.convert(bytes).toString(),
          'executed': true,
        };
      })(),
  ];
}

/// MSBuild cannot write past Windows' 260-character path limit, and the
/// deepest C++ build files sit about 195 characters inside the checkout
/// (the same limit as build_windows_release.sh).
const windowsReleaseCheckoutLimit = 60;

Future<Directory> validateWindows({
  required BuildTools tools,
  required WindowsValidationHost host,
  int releaseCheckoutLimit = windowsReleaseCheckoutLimit,
}) async {
  final architecture = host.architecture;
  final cpu = architecture == 'arm64' ? 'arm64' : 'x64';
  final target = architecture == 'arm64'
      ? 'aarch64-pc-windows-msvc'
      : 'x86_64-pc-windows-msvc';
  final sdk = p.normalize(
    p.join(p.dirname(host.dartExecutable), '../../../..'),
  );
  final flutter = p.join(sdk, 'bin', 'flutter.bat');
  final app = Directory('${tools.root.path}/apps/bloat');
  final base = await Directory('${tools.root.path}/.tools/windows-validation')
      .create(recursive: true);
  final guard = await File('${base.path}/validation.lock')
      .open(mode: FileMode.append);
  try {
    try {
      await guard.lock(FileLock.exclusive);
    } on FileSystemException {
      throw const ToolFailure(
        'Another Windows validation owns this checkout’s build outputs.',
      );
    }
    final output = await base.createTemp('$architecture-');
    final checks = <String, Object?>{};
    final report = <String, Object?>{
      'schema': 1,
      'architecture': architecture,
      'dart_abi': host.abi.toString(),
      'windows_version': host.osVersion,
      'started_utc': DateTime.now().toUtc().toIso8601String(),
      'status': 'running',
      'checks': checks,
      'native_fixtures_executed': false,
      'wsl_source_rebuild_verified': false,
      'flutter_release_built': false,
      'app_runtime_executed': false,
      'authenticode_verified': false,
      'installed': false,
    };
    Future<void> record() =>
        File('${output.path}/report.json')
            .writeAsString(prettyJson(report), flush: true);
    Future<void> stage(String name, Future<void> Function() action) async {
      final check = <String, Object?>{'status': 'running'};
      checks[name] = check;
      await record();
      stdout.writeln('Windows $architecture: $name. Logs: ${output.path}');
      final watch = Stopwatch()..start();
      try {
        await action();
        check['status'] = 'passed';
      } catch (_) {
        check['status'] = 'failed';
        rethrow;
      } finally {
        check['elapsed_ms'] = watch.elapsedMilliseconds;
        await record();
      }
    }

    Future<void> command(String name, List<String> args, {Directory? cwd}) =>
        stage(name, () async {
          await tools.logged(args, File('${output.path}/$name.log'), cwd: cwd);
        });
    try {
      late Map<String, Object?> source;
      String? distribution;
      await stage('preflight', () async {
        if (!File(flutter).existsSync() ||
            !File('$sdk/bin/cache/flutter.version.json').existsSync()) {
          throw const ToolFailure(
            'Run this command using the Dart SDK bundled with Flutter.',
          );
        }
        distribution = _distribution(tools.root);
        report['wsl_distribution'] = distribution ?? 'default';
        report['tools'] = {
          'flutter': jsonDecode(
            await tools.output([
              flutter,
              '--suppress-analytics',
              '--version',
              '--machine',
            ]),
          ),
          'dart': await tools.output([host.dartExecutable, '--version']),
          'git': await tools.output(['git', '--version']),
          'cmake': await tools.output(['cmake', '--version']),
          'ctest': await tools.output(['ctest', '--version']),
          'windows_powershell': await tools.output([
            'powershell.exe',
            '-NoLogo',
            '-NoProfile',
            '-NonInteractive',
            '-Command',
            r'$PSVersionTable.PSVersion.ToString()',
          ]),
          'wsl': await tools.output(
            ['wsl.exe', '--status'],
            environment: {...Platform.environment, 'WSL_UTF8': '1'},
          ),
        };
      });
      await command('doctor', [
        flutter,
        '--suppress-analytics',
        'doctor',
        '-v',
      ]);
      await command('dependencies', [
        flutter,
        '--suppress-analytics',
        'pub',
        'get',
      ]);
      await stage('source', () async {
        source = await _source(tools);
        report['source_commit'] = source['commit'];
        report['source_sha256'] = _digest(source);
        await File('${output.path}/source.json')
            .writeAsString(prettyJson(source), flush: true);
      });
      await command('native-tests', [
        host.dartExecutable,
        'tool/test_windows_native.dart',
        '--output',
        '${output.path}/native-tests',
        '--report',
        '${output.path}/native-tests.xml',
      ]);
      await stage('native-results', () async {
        report['native_fixtures'] = await _fixtures(output, host.nativeMachine);
        report['native_fixtures_executed'] = true;
      });
      await command('wsl-rebuild', [
        host.dartExecutable,
        'packages/bloat_matrix/tool/verify_native.dart',
        target,
        if (distribution != null) ...['--wsl-distribution', distribution!],
      ]);
      report['wsl_source_rebuild_verified'] = true;
      await command('analyze', [flutter, '--suppress-analytics', 'analyze']);
      await command('app-tests', [
        flutter,
        '--suppress-analytics',
        'test',
      ], cwd: app);
      await command('desktop-tests', [
        flutter,
        '--suppress-analytics',
        'test',
      ], cwd: Directory('${tools.root.path}/packages/desktop_services'));
      await command('tool-tests', [
        host.dartExecutable,
        'test',
        'tool/test_windows_package.dart',
        'tool/test_windows_validation.dart',
      ]);
      await command('installer-tests', [
        'powershell.exe',
        '-NoLogo',
        '-NoProfile',
        '-NonInteractive',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        'tool/windows/test_install.ps1',
      ]);
      await command('matrix-dart-tests', [
        host.dartExecutable,
        'test',
      ], cwd: Directory('${tools.root.path}/packages/bloat_matrix'));
      // Compiles the shipping Rust encoders with rustc and decodes their
      // samples with the Dart codec; `dart test` does not include tool/.
      await command('wire-interop', [
        host.dartExecutable,
        'tool/test_wire_interop.dart',
      ], cwd: Directory('${tools.root.path}/packages/bloat_matrix'));
      for (final package in ['packages/glass', 'packages/glass/example']) {
        await command(
          package.endsWith('example') ? 'glass-showcase-tests' : 'glass-tests',
          [flutter, '--suppress-analytics', 'test'],
          cwd: Directory('${tools.root.path}/$package'),
        );
      }
      await stage('release-build', () async {
        final checkout = p.normalize(p.absolute(tools.root.path));
        if (checkout.length > releaseCheckoutLimit) {
          throw ToolFailure(
            'The Release build needs a checkout path of $releaseCheckoutLimit '
            'characters or fewer; $checkout has ${checkout.length}. MSBuild '
            "cannot write past Windows' 260-character path limit. Use a "
            r'shorter checkout, such as C:\src\bloat, or a subst drive letter.',
          );
        }
        await tools.logged(
          [flutter, '--suppress-analytics', 'build', 'windows', '--release'],
          File('${output.path}/release-build.log'),
          cwd: app,
        );
      });
      report['flutter_release_built'] = true;
      await command('package', [
        host.dartExecutable,
        'tool/package_windows.dart',
        '--bundle',
        '${app.path}/build/windows/$cpu/runner/Release',
        '--arch',
        architecture,
        '--output',
        '${output.path}/candidate',
        if (distribution != null) ...['--wsl-distribution', distribution!],
      ]);
      await stage('candidate', () async {
        final manifest = jsonDecode(
          await File('${output.path}/candidate/manifest.json').readAsString(),
        ) as Map;
        final archive = File(
          '${output.path}/candidate/bloat-windows-$architecture.zip',
        );
        final setup = File(
          '${output.path}/candidate/bloat-windows-$architecture-setup.exe',
        );
        final hash = sha256.convert(await archive.readAsBytes()).toString();
        final setupHash = sha256.convert(await setup.readAsBytes()).toString();
        final installer = manifest['installer'];
        if (manifest['architecture'] != architecture ||
            manifest['archive_sha256'] != hash ||
            installer is! Map ||
            installer['sha256'] != setupHash) {
          throw const ToolFailure(
            'Candidate manifest/architecture/hash mismatch.',
          );
        }
        report['candidate_sha256'] = hash;
        report['installer_sha256'] = setupHash;
        if (_digest(await _source(tools)) != _digest(source)) {
          throw const ToolFailure(
            'Checkout changed during validation. Review the changes and rerun.',
          );
        }
      });
      report['status'] = 'passed';
      return output;
    } catch (error) {
      report['status'] = 'failed';
      report['failure'] = error is ToolFailure
          ? error.message
          : 'Validation failed; inspect the stage logs and local toolchain.';
      throw ToolFailure(
        '${report['failure']} Report: ${output.path}/report.json',
      );
    } finally {
      report['finished_utc'] = DateTime.now().toUtc().toIso8601String();
      await record();
    }
  } finally {
    await guard.close();
  }
}

Future<void> main(List<String> arguments) async {
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(
      'Usage: dart tool/validate_windows.dart\nRun on each native Windows CPU with Flutter, Visual Studio C++, CMake/CTest and WSL2/Nix.\nCreates per-architecture reports and an unsigned candidate under .tools/windows-validation.\nRebuilds native sources and verifies dnix.lock; does not install or run Bloat.',
    );
    return;
  }
  exitCode = await reportTool(() async {
    if (arguments.isNotEmpty) {
      throw const ToolFailure('Usage: dart tool/validate_windows.dart');
    }
    final output = await validateWindows(
      tools: BuildTools(),
      host: WindowsValidationHost.current(),
    );
    stdout.writeln(
      'Windows validation passed: ${output.path}/report.json\nNative GUI/account/installer acceptance remains pending.',
    );
  });
}
