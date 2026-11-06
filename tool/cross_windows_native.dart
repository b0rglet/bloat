// Compile/link native Windows fixtures for both CPUs with Bloat's pinned dnix
// toolchain. This never executes a Windows binary or enables a capability.
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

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
    '--no-write-lock-file',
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
      '--no-write-lock-file',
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
  ];
  final requested = <String>{};
  final files = <String, List<File>>{};
  final includes = RegExp(r'#\s*include\s*[<"]([^>"]+)[>"]');
  for (final directory in includeDirectories) {
    final headers = Directory('$sdk/$directory')
        .listSync()
        .whereType<File>()
        .toList();
    files[directory] = headers;
    for (final file in headers) {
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
  const targets = {
    'x86_64': 'IMAGE_FILE_MACHINE_AMD64',
    'aarch64': 'IMAGE_FILE_MACHINE_ARM64',
  };
  const fixtures = {
    'notification_gate_test': ['notification_gate.cpp'],
    'protected_store_test': ['protected_store.cpp'],
    'startup_router_test': ['startup_router.cpp', 'notification_gate.cpp'],
    'windows_store_native_test': ['protected_store.cpp', 'windows_store.cpp'],
  };
  for (final target in targets.entries) {
    final architecture = target.key;
    final directory = await Directory('${_output.path}/$architecture')
        .create(recursive: true);
    for (final fixture in fixtures.entries) {
      final sources = ['test/${fixture.key}.cpp', ...fixture.value];
      await _run('${tools['zig']}/bin/zig', [
        'clang',
        '--driver-mode=cl',
        '--target=$architecture-pc-windows-msvc',
        '-resource-dir',
        '${tools['zig']}/lib',
        '/EHsc',
        '/std:c++17',
        '/W4',
        '/WX',
        '/c',
        '/O2',
        '/Brepro',
        for (final include in [
          'crt/include',
          'sdk/include/ucrt',
          'sdk/include/um',
          'sdk/include/shared',
        ]) ...['/imsvc${overlay.path}/$include', '/imsvc$sdk/$include'],
        for (final source in sources)
          p.relative('${_root.path}/$_sources/$source', from: _package.path),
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
        if (fixture.key == 'windows_store_native_test') ...[
          'crypt32.lib',
          'advapi32.lib',
        ],
      ], log: File('${directory.path}/${fixture.key}.link.log'));
      final audit = await _run('${tools['llvm']}/bin/llvm-readobj', [
        '--file-header',
        '--coff-imports',
        executable.path,
      ], log: File('${directory.path}/${fixture.key}.pe.log'));
      if (!audit.contains('Machine: ${target.value} ')) {
        throw StateError('Wrong PE architecture.');
      }
      reports.add({
        'architecture': architecture,
        'fixture': fixture.key,
        'compile_and_link': 'pass',
        'machine': target.value,
        'sha256': sha256.convert(await executable.readAsBytes()).toString(),
        'executed': false,
      });
      stdout.writeln(
        '$architecture ${fixture.key}: compiled, linked and PE-checked; not executed.',
      );
    }
  }
  await File('${_output.path}/report.json').writeAsString(
    '${const JsonEncoder.withIndent('  ').convert({'tools': tools, 'fixtures': reports})}\n',
  );
}
