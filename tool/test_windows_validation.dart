import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'lib/build_tools.dart';
import 'lib/tool_runtime.dart';
import 'test_windows_package.dart' show image;
import 'validate_windows.dart';

// Only the process boundary is simulated. Reports, source hashing, JUnit
// validation, PE architecture checks and archive hashing use real local files.
class FixtureTools extends BuildTools {
  FixtureTools({required super.root, this.machine = 0x8664});
  final int machine;
  final commands = <List<String>>[];
  String? failStage, badFixture;
  bool missingWsl = false,
      mutateSource = false,
      corruptArchive = false,
      corruptSetup = false;
  int? wrongMachine;
  @override
  Future<String> output(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    commands.add(command);
    if (command.first == 'git') {
      if (command[1] == 'rev-parse') return 'fixture-commit';
      if (command[1] == 'status') return '';
      if (command.contains('--stage')) return 'fixture-index';
      if (command[1] == 'ls-files') return 'source.cpp\u0000pubspec.yaml\u0000';
    }
    if (command.first == 'wsl.exe' && missingWsl) {
      throw const ToolFailure('WSL is unavailable.');
    }
    if (command.contains('--machine')) return '{"frameworkVersion":"fixture"}';
    return 'fixture-version';
  }

  @override
  Future<void> logged(
    List<String> command,
    File log, {
    Directory? cwd,
    Map<String, String>? environment,
    bool tee = false,
  }) async {
    commands.add(command);
    final name = p.basenameWithoutExtension(log.path);
    await log.writeAsString('Simulated process: $name\n');
    if (name == failStage) {
      throw const ToolFailure('Simulated process failure.');
    }
    if (name == 'native-tests') {
      final output = command[command.indexOf('--output') + 1];
      final report = command[command.indexOf('--report') + 1];
      final names = [...windowsFixtures];
      if (badFixture == 'missing') names.removeLast();
      final cases = names
          .map(
            (name) =>
                '<testcase name="$name" status="run">${badFixture == 'skipped' && name == names.last ? '<skipped/>' : ''}</testcase>',
          )
          .join();
      await File(report).writeAsString('<testsuite>$cases</testsuite>');
      for (final name in names) {
        final file = File('$output/Release/$name.exe');
        await file.parent.create(recursive: true);
        await file.writeAsBytes(image(machine: wrongMachine ?? machine));
      }
    }
    if (name == 'release-build' && mutateSource) {
      await File('${root.path}/source.cpp')
          .writeAsString('Changed during build');
    }
    if (name == 'package') {
      final output = command[command.indexOf('--output') + 1];
      final arch = command[command.indexOf('--arch') + 1];
      await Directory(output).create(recursive: true);
      final bytes = utf8.encode('synthetic archive');
      final setup = utf8.encode('synthetic setup');
      await File('$output/bloat-windows-$arch.zip')
          .writeAsBytes(corruptArchive ? [0] : bytes);
      await File('$output/bloat-windows-$arch-setup.exe')
          .writeAsBytes(corruptSetup ? [0] : setup);
      await File('$output/manifest.json').writeAsString(
        jsonEncode({
          'architecture': arch,
          'archive_sha256': sha256.convert(bytes).toString(),
          'installer': {'sha256': sha256.convert(setup).toString()},
        }),
      );
    }
  }
}

void main() {
  late Directory root;
  late String dart;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-windows-validation-');
    addTearDown(() => root.delete(recursive: true));
    await File('${root.path}/source.cpp').writeAsString('Synthetic source');
    await File('${root.path}/pubspec.yaml').writeAsString('name: fixture\n');
    dart = '${root.path}/flutter/bin/cache/dart-sdk/bin/dart.exe';
    for (final name in [
      'bin/cache/dart-sdk/bin/dart.exe',
      'bin/flutter.bat',
      'bin/cache/flutter.version.json',
    ]) {
      final file = File('${root.path}/flutter/$name');
      await file.parent.create(recursive: true);
      await file.writeAsString('fixture');
    }
  });
  WindowsValidationHost host({bool arm = false}) => WindowsValidationHost(
    abi: arm ? Abi.windowsArm64 : Abi.windowsX64,
    nativeMachine: arm ? 0xaa64 : 0x8664,
    dartExecutable: dart,
    osVersion: 'Synthetic Windows',
  );
  Future<Map> report() async {
    final files = await Directory('${root.path}/.tools/windows-validation')
        .list(recursive: true)
        .where((entity) => p.basename(entity.path) == 'report.json')
        .toList();
    return jsonDecode(await File(files.single.path).readAsString()) as Map;
  }

  for (final arm in [false, true]) {
    test(
      'native ${arm ? 'ARM64' : 'x64'} orchestration records separate fixture/build/GUI evidence',
      () async {
        final tools = FixtureTools(root: root, machine: arm ? 0xaa64 : 0x8664);
        final output = await validateWindows(
          releaseCheckoutLimit: 4096,
          tools: tools,
          host: host(arm: arm),
        );
        final value = await report();
        expect(value['status'], 'passed');
        expect(value['architecture'], arm ? 'arm64' : 'x86_64');
        expect(value['native_fixtures_executed'], isTrue);
        expect(value['native_fixtures'], hasLength(10));
        expect(value['wsl_source_rebuild_verified'], isTrue);
        expect(value['flutter_release_built'], isTrue);
        expect(
          value['installer_sha256'],
          sha256.convert(utf8.encode('synthetic setup')).toString(),
        );
        for (final flag in [
          'app_runtime_executed',
          'authenticode_verified',
          'installed',
        ]) {
          expect(value[flag], isFalse);
        }
        expect(p.basename(output.path), startsWith(arm ? 'arm64-' : 'x86_64-'));
        expect(
          tools.commands.any(
            (value) =>
                value.first == 'powershell.exe' &&
                value.contains('tool/windows/test_install.ps1'),
          ),
          isTrue,
        );
        expect(
          tools.commands.any(
            (value) => value.contains('tool/test_wire_interop.dart'),
          ),
          isTrue,
        );
        expect(
          tools.commands.expand((value) => value),
          isNot(contains('--target-platform')),
        );
        expect(
          tools.commands.any(
            (value) => value.contains('build') && value.contains('--release'),
          ),
          isTrue,
        );
      },
    );
  }
  test(
    'rejects non-Windows and emulated CPUs before creating evidence',
    () async {
      final tools = FixtureTools(root: root);
      for (final abi in [Abi.macosArm64, Abi.windowsX64]) {
        await expectLater(
          validateWindows(
            releaseCheckoutLimit: 4096,
            tools: tools,
            host: WindowsValidationHost(
              abi: abi,
              nativeMachine: 0xaa64,
              dartExecutable: dart,
              osVersion: 'fixture',
            ),
          ),
          throwsA(isA<ToolFailure>()),
        );
      }
      expect(tools.commands, isEmpty);
      expect(Directory('${root.path}/.tools').existsSync(), isFalse);
    },
  );
  test('missing WSL records a failed preflight and starts no build', () async {
    final tools = FixtureTools(root: root)..missingWsl = true;
    await expectLater(
      validateWindows(releaseCheckoutLimit: 4096, tools: tools, host: host()),
      throwsA(isA<ToolFailure>()),
    );
    final value = await report();
    expect(value['status'], 'failed');
    expect((value['checks'] as Map).keys, ['preflight']);
    expect(value['native_fixtures_executed'], isFalse);
  });
  for (final fault in ['missing', 'skipped', 'wrong-cpu']) {
    test('$fault fixture evidence cannot be reported as executed', () async {
      final tools = FixtureTools(root: root)..badFixture = fault;
      if (fault == 'wrong-cpu') tools.wrongMachine = 0xaa64;
      await expectLater(
        validateWindows(releaseCheckoutLimit: 4096, tools: tools, host: host()),
        throwsA(isA<ToolFailure>()),
      );
      final value = await report();
      expect(value['status'], 'failed');
      expect(value['native_fixtures_executed'], isFalse);
      expect((value['checks'] as Map).containsKey('wsl-rebuild'), isFalse);
    });
  }
  test('selected WSL distribution is passed as one argument to the verified builder', () async {
    await File('${root.path}/pubspec.yaml').writeAsString(
      'hooks:\n  user_defines:\n    bloat_matrix:\n      wsl_distribution: "Fixture Linux"\n',
    );
    final tools = FixtureTools(root: root)..failStage = 'wsl-rebuild';
    await expectLater(
      validateWindows(releaseCheckoutLimit: 4096, tools: tools, host: host()),
      throwsA(isA<ToolFailure>()),
    );
    expect(tools.commands.last.sublist(tools.commands.last.length - 2), [
      '--wsl-distribution',
      'Fixture Linux',
    ]);
    final value = await report();
    expect(value['wsl_source_rebuild_verified'], isFalse);
    expect(value['flutter_release_built'], isFalse);
  });
  test(
    'a checkout too long for MSBuild fails the Release build clearly',
    () async {
      final tools = FixtureTools(root: root);
      await expectLater(
        validateWindows(tools: tools, host: host(), releaseCheckoutLimit: 10),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.message,
            'message',
            contains('characters or fewer'),
          ),
        ),
      );
      final value = await report();
      expect((value['checks'] as Map)['release-build']['status'], 'failed');
      expect(value['flutter_release_built'], isFalse);
      expect(
        tools.commands.any(
          (value) => value.contains('build') && value.contains('--release'),
        ),
        isFalse,
      );
    },
  );
  for (final failure in [
    'installer-tests',
    'wire-interop',
    'release-build',
    'package',
  ]) {
    test('$failure failure leaves an incomplete acceptance report', () async {
      final tools = FixtureTools(root: root)..failStage = failure;
      await expectLater(
        validateWindows(releaseCheckoutLimit: 4096, tools: tools, host: host()),
        throwsA(isA<ToolFailure>()),
      );
      final value = await report();
      expect(value['status'], 'failed');
      expect(value['flutter_release_built'], failure == 'package');
      expect(value.containsKey('candidate_sha256'), isFalse);
      expect(value['app_runtime_executed'], isFalse);
    });
  }
  test('selected WSL distribution also builds the NSIS setup', () async {
    await File('${root.path}/pubspec.yaml').writeAsString(
      'hooks:\n  user_defines:\n    bloat_matrix:\n      wsl_distribution: "Fixture Linux"\n',
    );
    final tools = FixtureTools(root: root);
    await validateWindows(
      releaseCheckoutLimit: 4096,
      tools: tools,
      host: host(),
    );
    final package = tools.commands.singleWhere(
      (value) => value.contains('tool/package_windows.dart'),
    );
    expect(package.sublist(package.length - 2), [
      '--wsl-distribution',
      'Fixture Linux',
    ]);
  });
  for (final fault in ['changed source', 'corrupt archive', 'corrupt setup']) {
    test('$fault cannot pass validation', () async {
      final tools = FixtureTools(root: root)
        ..mutateSource = fault == 'changed source'
        ..corruptArchive = fault == 'corrupt archive'
        ..corruptSetup = fault == 'corrupt setup';
      await expectLater(
        validateWindows(releaseCheckoutLimit: 4096, tools: tools, host: host()),
        throwsA(isA<ToolFailure>()),
      );
      final value = await report();
      expect(value['status'], 'failed');
      expect((value['checks'] as Map)['candidate']['status'], 'failed');
    });
  }
}
