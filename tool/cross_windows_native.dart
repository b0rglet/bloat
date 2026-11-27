// Compile/link native Windows fixtures for both CPUs with Bloat's pinned dnix
// toolchain. This never executes a Windows binary or enables a capability.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'package_windows.dart' show inspectWindowsImage;

final _root = Directory.fromUri(Platform.script.resolve('../'));
final _package = Directory('${_root.path}/packages/bloat_matrix');
final _output = Directory('${_root.path}/.tools/windows-cross');
const _sources = 'packages/desktop_services/windows';

Future<String> _run(String command, List<String> args, {File? log}) async {
  final result = await Process.run(
    command,
    args,
    workingDirectory: _package.path,
  );
  if (log != null) {
    await log.writeAsString('${result.stdout}${result.stderr}');
  } else if ((result.stderr as String).isNotEmpty) {
    stderr.write(result.stderr);
  }
  if (result.exitCode != 0) {
    throw StateError(
      'Windows cross-check failed: $command (exit ${result.exitCode}). '
      '${log == null ? '' : 'See ${log.path}.'}',
    );
  }
  return (result.stdout as String).trim();
}

Future<String> _nix(List<String> args) => _run('nix', [
  '--option',
  'builders',
  '',
  '--extra-experimental-features',
  'nix-command flakes',
  ...args,
]);

Future<Map<String, dynamic>> _derivation(String reference) async {
  final json = jsonDecode(await _nix(['derivation', 'show', reference])) as Map;
  final entries = (json['derivations'] ?? json) as Map;
  return Map<String, dynamic>.from(entries.values.single as Map);
}

Future<Map<String, String>> _tools() async {
  final derivation = await _nix([
    'eval',
    '--raw',
    '--no-update-lock-file',
    '.#x86_64-pc-windows-msvc.drvPath',
  ]);
  final store = p.dirname(derivation);
  final metadata = await _derivation(derivation);
  final inputs = (metadata['inputs']?['drvs'] ?? metadata['inputDrvs']) as Map;
  final resolved = <String, String>{};
  // Resolve derivations from the locked package, never a floating nixpkgs
  // channel, hardcoded store path or downloaded native fixture executable.
  for (final name in ['zig', 'lld', 'llvm', 'xwin-sdk']) {
    final pattern = RegExp(
      name == 'xwin-sdk' ? r'-xwin-sdk\.drv$' : '-$name-[0-9][^/]*\\.drv\$',
    );
    final input = inputs.keys.cast<String>().singleWhere(
      (key) => pattern.hasMatch(key),
    );
    final path = p.isAbsolute(input) ? input : p.join(store, input);
    final details = await _derivation(path);
    final outputs = details['outputs'] as Map;
    final selected = outputs.containsKey('bin') ? 'bin' : 'out';
    resolved[name] = await _nix([
      'build',
      '$path^$selected',
      '--no-link',
      '--no-update-lock-file',
      '--print-out-paths',
    ]);
  }
  return resolved;
}

// xwin deliberately omits case-fixing links from its hashed SDK. As in dnix,
// create a separate alias view for case-sensitive build hosts. Never edit Nix.
Future<Directory> _sdkAliases(String sdk) async {
  final overlay = Directory('${_output.path}/sdk-${p.basename(sdk)}');
  final includeDirectories = [
    'crt/include',
    'sdk/include/ucrt',
    'sdk/include/um',
    'sdk/include/shared',
    'sdk/include/winrt',
    'sdk/include/cppwinrt',
  ];
  final requested = <String>{};
  final files = <String, List<File>>{};
  final includes = RegExp(r'#\s*include\s*[<"]([^>"]+)[>"]');
  for (final directory in includeDirectories) {
    final headers = Directory('$sdk/$directory')
        .listSync(recursive: true)
        .whereType<File>()
        .toList();
    for (final file in headers) {
      final parent = p.relative(p.dirname(file.path), from: sdk);
      (files[parent] ??= []).add(file);
      final text = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      for (final match in includes.allMatches(text)) {
        requested.add(p.posix.basename(match.group(1)!.replaceAll('\\', '/')));
      }
    }
  }
  // The project's sources name SDK headers in their documented case as well,
  // and no SDK header need include the same one: windows_shell.cpp includes
  // winrt/Windows.Foundation.Collections.h, which nothing in the SDK does.
  for (final directory in [_sources, 'apps/bloat/windows/runner']) {
    final sources = Directory('${_root.path}/$directory')
        .listSync(recursive: true)
        .whereType<File>()
        .where((file) => RegExp(r'\.(h|hpp|c|cc|cpp)$').hasMatch(file.path));
    for (final file in sources) {
      final text = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      for (final match in includes.allMatches(text)) {
        requested.add(p.posix.basename(match.group(1)!.replaceAll('\\', '/')));
      }
    }
  }
  for (final architecture in ['x86_64', 'aarch64']) {
    for (final base in ['crt/lib', 'sdk/lib/um', 'sdk/lib/ucrt']) {
      final directory = '$base/$architecture';
      files[directory] = Directory('$sdk/$directory')
          .listSync()
          .whereType<File>()
          .toList();
    }
  }
  for (final entry in files.entries) {
    final directory = await Directory('${overlay.path}/${entry.key}')
        .create(recursive: true);
    final originals = {
      for (final file in entry.value) p.basename(file.path).toLowerCase(): file,
    };
    for (final name in {...originals.keys, ...requested}) {
      final source = originals[name.toLowerCase()];
      if (source == null || name == '.' || name == '..') continue;
      final link = Link('${directory.path}/$name');
      if (!await link.exists()) await link.create(source.path);
    }
  }
  return overlay;
}

Future<void> main() async {
  if (Platform.isWindows) {
    stderr.writeln(
      'Use dart tool/test_windows_native.dart for native Windows/MSVC tests.',
    );
    exitCode = 2;
    return;
  }
  await _output.create(recursive: true);
  stdout.writeln('Resolving the locked dnix Windows SDK and compilers.');
  final tools = await _tools();
  final sdk = tools['xwin-sdk']!;
  final overlay = await _sdkAliases(sdk);
  final reports = <Map<String, Object>>[];
  final runnerReports = <Map<String, Object>>[];
  final resourceReports = <Map<String, Object>>[];
  final flutter = Directory(
    Platform.environment['BLOAT_FLUTTER_SOURCE'] ??
        p.normalize(
          p.join(p.dirname(Platform.resolvedExecutable), '../../../..'),
        ),
  );
  final flutterPlatform = '${flutter.path}/engine/src/flutter/shell/platform';
  final flutterIncludes = [
    '$flutterPlatform/windows/public',
    '$flutterPlatform/windows/client_wrapper/include',
    '$flutterPlatform/windows/client_wrapper/include/flutter',
    '$flutterPlatform/common/public',
    '$flutterPlatform/common/client_wrapper/include',
    '$flutterPlatform/common/client_wrapper/include/flutter',
  ];
  if (!File('${flutterIncludes.first}/flutter_windows.h').existsSync()) {
    throw StateError(
      'Runner checks require the matching Flutter source checkout. '
      'Run with Flutter\'s Dart or set BLOAT_FLUTTER_SOURCE.',
    );
  }
  const targets = {
    'x86_64': 'IMAGE_FILE_MACHINE_AMD64',
    'aarch64': 'IMAGE_FILE_MACHINE_ARM64',
  };
  final fixtures = {
    'notification_gate_test': ['../common/notification_gate.cpp'],
    'protected_store_test': ['protected_store.cpp'],
    'startup_router_test': [
      'startup_router.cpp',
      '../common/notification_gate.cpp',
    ],
    'startup_arguments_test': [
      '../../../apps/bloat/windows/runner/startup_arguments.cpp',
      'startup_router.cpp',
      '../common/notification_gate.cpp',
    ],
    'desktop_codec_test': [
      'desktop_codec.cpp',
      'protected_store.cpp',
      'startup_router.cpp',
      '../common/notification_gate.cpp',
    ],
    'file_operation_queue_test': <String>[],
    'notification_state_test': [
      'notification_state.cpp',
      'protected_store.cpp',
    ],
    'windows_store_native_test': [
      'protected_store.cpp',
      'windows_store.cpp',
      'desktop_codec.cpp',
      'startup_router.cpp',
      '../common/notification_gate.cpp',
    ],
    'windows_activation_native_test': [
      '../../../apps/bloat/windows/runner/startup_host.cpp',
      'windows_activation.cpp',
      'windows_store.cpp',
      'protected_store.cpp',
      'startup_router.cpp',
      '../common/notification_gate.cpp',
      'desktop_codec.cpp',
      'windows_shell.cpp',
      'notification_state.cpp',
    ],
    'windows_services_native_test': [
      'windows_data_transfer.cpp',
      'windows_files.cpp',
      'windows_shell.cpp',
      'desktop_codec.cpp',
      'protected_store.cpp',
      'startup_router.cpp',
      '../common/notification_gate.cpp',
    ],
    'windows_runner_native_test': [
      '../../../apps/bloat/windows/runner/win32_window.cpp',
      'desktop_services_windows.cpp',
      'windows_data_transfer.cpp',
      'windows_files.cpp',
      'windows_shell.cpp',
      'desktop_codec.cpp',
      'protected_store.cpp',
      'startup_router.cpp',
      '../common/notification_gate.cpp',
      'notification_state.cpp',
      '$flutterPlatform/common/client_wrapper/standard_codec.cc',
      '$flutterPlatform/common/client_wrapper/core_implementations.cc',
      '$flutterPlatform/common/client_wrapper/testing/stub_flutter_api.cc',
    ],
  };
  for (final target in targets.entries) {
    final architecture = target.key;
    final directory = await Directory('${_output.path}/$architecture')
        .create(recursive: true);
    for (final fixture in fixtures.entries) {
      final sources = [
        for (final source in ['test/${fixture.key}.cpp', ...fixture.value])
          p.isAbsolute(source) ? source : '${_root.path}/$_sources/$source',
      ];
      await _run('${tools['zig']}/bin/zig', [
        'clang',
        '--driver-mode=cl',
        '--target=$architecture-pc-windows-msvc',
        '-resource-dir',
        '${tools['zig']}/lib',
        '/EHsc',
        '/std:c++20',
        '/DUNICODE',
        '/D_UNICODE',
        '/W4',
        '/WX',
        '/c',
        '/O2',
        '/Brepro',
        '/I${_root.path}/$_sources',
        if (fixture.key == 'windows_runner_native_test') ...[
          '/DFLUTTER_DESKTOP_LIBRARY',
          '/DNOMINMAX',
          '/wd4100',
          for (final include in flutterIncludes) '/imsvc$include',
          '/imsvc${flutter.path}/engine/src',
        ],
        for (final include in [
          'crt/include',
          'sdk/include/ucrt',
          'sdk/include/um',
          'sdk/include/shared',
          'sdk/include/winrt',
          'sdk/include/cppwinrt',
        ]) ...['/imsvc${overlay.path}/$include', '/imsvc$sdk/$include'],
        for (final source in sources) p.relative(source, from: _package.path),
        '/Fo${directory.path}/',
      ], log: File('${directory.path}/${fixture.key}.compile.log'));
      final executable = File('${directory.path}/${fixture.key}.exe');
      await _run('${tools['lld']}/bin/lld-link', [
        '/out:${executable.path}',
        '/subsystem:console',
        '/Brepro',
        '/debug:none',
        for (final base in ['crt/lib', 'sdk/lib/um', 'sdk/lib/ucrt']) ...[
          '/libpath:${overlay.path}/$base/$architecture',
          '/libpath:$sdk/$base/$architecture',
        ],
        for (final source in sources)
          p.relative(
            '${directory.path}/${p.basenameWithoutExtension(source)}.obj',
            from: _package.path,
          ),
        if (fixture.key == 'windows_store_native_test' ||
            fixture.key == 'windows_activation_native_test' ||
            fixture.key == 'windows_services_native_test' ||
            fixture.key == 'windows_runner_native_test') ...[
          'crypt32.lib',
          'advapi32.lib',
        ],
        if (fixture.key == 'windows_activation_native_test' ||
            fixture.key == 'windows_services_native_test' ||
            fixture.key == 'windows_runner_native_test') ...[
          'shell32.lib',
          'ole32.lib',
          'uuid.lib',
          'user32.lib',
          'oleaut32.lib',
          'gdi32.lib',
          'propsys.lib',
          'runtimeobject.lib',
          'windowscodecs.lib',
        ],
        if (fixture.key == 'windows_runner_native_test') 'dwmapi.lib',
      ], log: File('${directory.path}/${fixture.key}.link.log'));
      final audit = await _run('${tools['llvm']}/bin/llvm-readobj', [
        '--file-header',
        '--coff-imports',
        executable.path,
      ], log: File('${directory.path}/${fixture.key}.pe.log'));
      if (!audit.contains('Machine: ${target.value} ')) {
        throw StateError('Wrong PE architecture.');
      }
      final parsed = inspectWindowsImage(await executable.readAsBytes());
      if (parsed.machine != (architecture == 'x86_64' ? 0x8664 : 0xaa64)) {
        throw StateError('The package auditor disagrees with the PE machine.');
      }
      reports.add({
        'architecture': architecture,
        'fixture': fixture.key,
        'compile_and_link': 'pass',
        'machine': target.value,
        'sha256': sha256.convert(await executable.readAsBytes()).toString(),
        'executed': false,
        'imports': parsed.imports,
      });
      stdout.writeln(
        '$architecture ${fixture.key}: compiled, linked and PE-checked; not executed.',
      );
    }
    final runnerDirectory = await Directory('${directory.path}/runner')
        .create();
    const runnerSources = [
      'main.cpp',
      'flutter_window.cpp',
      'startup_host.cpp',
      'startup_arguments.cpp',
      'win32_window.cpp',
      'utils.cpp',
      '../../../../packages/desktop_services/windows/windows_files.cpp',
      '../../../../packages/desktop_services/windows/desktop_services_windows.cpp',
    ];
    await _run('${tools['zig']}/bin/zig', [
      'clang',
      '--driver-mode=cl',
      '--target=$architecture-pc-windows-msvc',
      '-resource-dir',
      '${tools['zig']}/lib',
      '/EHsc',
      '/std:c++20',
      '/W4',
      '/WX',
      '/wd4100',
      '/c',
      '/O2',
      '/Brepro',
      '/DUNICODE',
      '/D_UNICODE',
      '/DNOMINMAX',
      '/I${_root.path}/$_sources',
      '/I${_root.path}/apps/bloat/windows',
      for (final include in flutterIncludes) '/imsvc$include',
      for (final include in [
        'crt/include',
        'sdk/include/ucrt',
        'sdk/include/um',
        'sdk/include/shared',
        'sdk/include/winrt',
        'sdk/include/cppwinrt',
      ]) ...['/imsvc${overlay.path}/$include', '/imsvc$sdk/$include'],
      for (final source in runnerSources)
        p.relative(
          '${_root.path}/apps/bloat/windows/runner/$source',
          from: _package.path,
        ),
      '/Fo${runnerDirectory.path}/',
    ], log: File('${runnerDirectory.path}/compile.log'));
    for (final source in runnerSources) {
      final object = File(
        '${runnerDirectory.path}/${p.basenameWithoutExtension(source)}.obj',
      );
      final audit = await _run('${tools['llvm']}/bin/llvm-readobj', [
        '--file-header',
        object.path,
      ], log: File('${object.path}.pe.log'));
      if (!audit.contains('Machine: ${target.value} ')) {
        throw StateError('Wrong runner object architecture.');
      }
      runnerReports.add({
        'architecture': architecture,
        'source': source,
        'compile': 'pass',
        'machine': target.value,
        'sha256': sha256.convert(await object.readAsBytes()).toString(),
        'linked': false,
        'executed': false,
      });
    }
    stdout.writeln(
      '$architecture runner and service adapter: ${runnerSources.length} translation units compiled with real Flutter headers; not linked or executed.',
    );
    final runner = '${_root.path}/apps/bloat/windows/runner';
    final resourceSource = File('${runnerDirectory.path}/resources.rc');
    await resourceSource.writeAsString(
      '#include ${jsonEncode('$runner/Runner.rc')}\n1 24 ${jsonEncode('$runner/runner.exe.manifest')}\n',
    );
    final preprocessed = '${runnerDirectory.path}/resources.rc.i';
    await _run('${tools['zig']}/bin/zig', [
      'clang',
      '--target=$architecture-pc-windows-msvc',
      '-E',
      '-xc',
      '-Werror',
      '-DRC_INVOKED',
      '-DUNICODE',
      '-D_UNICODE',
      for (final include in ['sdk/include/um', 'sdk/include/shared']) ...[
        '-isystem',
        '${overlay.path}/$include',
        '-isystem',
        '$sdk/$include',
      ],
      '-I$runner',
      '-o',
      preprocessed,
      resourceSource.path,
    ], log: File('${runnerDirectory.path}/resources.preprocess.log'));
    final resource = '${runnerDirectory.path}/Runner.res';
    await _run('${tools['llvm']}/bin/llvm-rc', [
      '/no-preprocess',
      '/I',
      runner,
      '/FO',
      resource,
      p.relative(preprocessed, from: _package.path),
    ], log: File('${runnerDirectory.path}/resources.compile.log'));
    final object = File('${runnerDirectory.path}/Runner.resources.obj');
    await _run('${tools['llvm']}/bin/llvm-cvtres', [
      '/machine:${architecture == 'x86_64' ? 'x64' : 'arm64'}',
      '/out:${object.path}',
      p.relative(resource, from: _package.path),
    ], log: File('${runnerDirectory.path}/resources.coff.log'));
    final resourceAudit = await _run('${tools['llvm']}/bin/llvm-readobj', [
      '--file-header',
      object.path,
    ], log: File('${runnerDirectory.path}/resources.pe.log'));
    if (!resourceAudit.contains('Machine: ${target.value} ')) {
      throw StateError('Wrong resource object architecture.');
    }
    resourceReports.add({
      'architecture': architecture,
      'compile': 'pass',
      'machine': target.value,
      'sha256': sha256.convert(await object.readAsBytes()).toString(),
      'contents': ['icon', 'version', 'application manifest'],
      'executed': false,
    });
    stdout.writeln(
      '$architecture icon, version and manifest: compiled and COFF-checked.',
    );
  }
  await File('${_output.path}/report.json').writeAsString(
    '${const JsonEncoder.withIndent('  ').convert({'tools': tools, 'flutter_source': flutter.path, 'fixtures': reports, 'runner_objects': runnerReports, 'resource_objects': resourceReports})}\n',
  );
}
