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

// Only the process boundary (including subst) and the list of drive letters in
// use are simulated. Reports, source hashing, JUnit validation, PE architecture
// checks, archive hashing and build-state removal use real local files.
class FixtureTools extends BuildTools {
  FixtureTools({required super.root, this.machine = 0x8664});
  final int machine;
  final commands = <List<String>>[];
  String? failStage, badFixture;
  bool missingWsl = false,
      mutateSource = false,
      corruptArchive = false,
      corruptSetup = false,
      failUnmap = false;
  int? wrongMachine;

  /// Simulated subst drives, drive to target, and what the Release build saw.
  final drives = <String, String>{};
  Map<String, String>? drivesAtBuild;
  String? buildDirectory;
  List<String>? stateAtBuild;

  @override
  Future<String> output(
    List<String> command, {
    Directory? cwd,
    Map<String, String>? environment,
  }) async {
    commands.add(command);
    if (command.first == 'subst') {
      // Like subst: a letter in use cannot be mapped, and only a mapped
      // letter can be removed.
      final [_, drive, target] = command;
      final mapped = drives.containsKey(drive);
      if (target != '/D' && !mapped) {
        drives[drive] = target;
      } else if (target == '/D' && mapped && !failUnmap) {
        drives.remove(drive);
      } else {
        throw const ToolFailure('Local command failed: subst (exit 1).');
      }
      return '';
    }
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
    if (name == 'release-build') {
      buildDirectory = cwd?.path;
      drivesAtBuild = {...drives};
      stateAtBuild = [
        for (final path in windowsPathBuildState)
          if (Directory('${root.path}/$path').existsSync()) path,
      ];
      // Every build writes path-dependent state beside its bundle, also when
      // it then fails.
      final cpu = machine == 0xaa64 ? 'arm64' : 'x64';
      for (final path in [
        for (final path in windowsPathBuildState) '$path/build-state',
        'apps/bloat/build/windows/$cpu/CMakeCache.txt',
        'apps/bloat/build/windows/$cpu/runner/bloat.dir/Release/bloat.obj',
        'apps/bloat/build/windows/$cpu/runner/Release/bloat.exe',
        'apps/bloat/build/windows/$cpu/runner/Release/data/app.so',
      ]) {
        final file = File('${root.path}/$path');
        await file.parent.create(recursive: true);
        await file.writeAsString('Simulated build output');
      }
    }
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
        expect(value['native_fixtures'], hasLength(windowsFixtures.length));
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
  // A limit of 10 makes the temporary checkout too long for MSBuild.
  String checkout() => p.normalize(p.absolute(root.path));
  Future<void> writeStaleState() async {
    for (final path in [
      for (final path in windowsPathBuildState) '$path/stale',
      // Generated, but independent of the build path.
      '.dart_tool/package_config.json',
      'apps/bloat/.dart_tool/pub/workspace_ref.json',
    ]) {
      final file = File('${root.path}/$path');
      await file.parent.create(recursive: true);
      await file.writeAsString('Earlier build');
    }
  }

  List<String> files(String path) {
    final directory = Directory('${root.path}/$path');
    if (!directory.existsSync()) return [];
    return [
      for (final entity in directory.listSync(recursive: true))
        if (entity is File)
          p.split(p.relative(entity.path, from: directory.path)).join('/'),
    ]..sort();
  }

  List<List<String>> substs(FixtureTools tools) =>
      tools.commands.where((value) => value.first == 'subst').toList();

  void expectOnlyBundleLeft() {
    expect(files('apps/bloat/build'), [
      'windows/x64/runner/Release/bloat.exe',
      'windows/x64/runner/Release/data/app.so',
    ]);
    for (final path in windowsPathBuildState.where(
      (path) => path != 'apps/bloat/build',
    )) {
      expect(
        Directory('${root.path}/$path').existsSync(),
        isFalse,
        reason: path,
      );
    }
    expect(
      File('${root.path}/.dart_tool/package_config.json').existsSync(),
      isTrue,
    );
    expect(
      File('${root.path}/apps/bloat/.dart_tool/pub/workspace_ref.json')
          .existsSync(),
      isTrue,
    );
  }

  test('a checkout too long for MSBuild builds through a free drive letter '
      'and removes it afterwards', () async {
    await writeStaleState();
    final tools = FixtureTools(root: root);
    await validateWindows(
      tools: tools,
      host: host(),
      releaseCheckoutLimit: 10,
      driveLetters: () => {'C', 'Z'},
    );
    expect(tools.buildDirectory, r'Y:\apps\bloat');
    expect(tools.drivesAtBuild, {'Y:': checkout()});
    // Build state recorded from another path was removed before the build.
    expect(tools.stateAtBuild, isEmpty);
    expect(substs(tools), [
      ['subst', 'Y:', checkout()],
      ['subst', 'Y:', '/D'],
    ]);
    expect(tools.drives, isEmpty);
    expectOnlyBundleLeft();
    // The bundle is packaged from the checkout's own path.
    final package = tools.commands.singleWhere(
      (value) => value.contains('tool/package_windows.dart'),
    );
    expect(
      package[package.indexOf('--bundle') + 1],
      '${root.path}/apps/bloat/build/windows/x64/runner/Release',
    );
    final value = await report();
    expect(value['status'], 'passed');
    expect(value['flutter_release_built'], isTrue);
    expect(value['release_build_drive'], 'Y:');
  });
  test('a failed drive-letter build still removes the drive and its build '
      'state', () async {
    await writeStaleState();
    final tools = FixtureTools(root: root)..failStage = 'release-build';
    await expectLater(
      validateWindows(
        tools: tools,
        host: host(),
        releaseCheckoutLimit: 10,
        driveLetters: () => {'C'},
      ),
      throwsA(
        isA<ToolFailure>().having(
          (error) => error.message,
          'message',
          contains('Simulated process failure.'),
        ),
      ),
    );
    expect(tools.drivesAtBuild, {'Z:': checkout()});
    expect(substs(tools).last, ['subst', 'Z:', '/D']);
    expect(tools.drives, isEmpty);
    expectOnlyBundleLeft();
    final value = await report();
    expect((value['checks'] as Map)['release-build']['status'], 'failed');
    expect(value['flutter_release_built'], isFalse);
  });
  test(
    'a drive that cannot be removed is named with the command to remove it',
    () async {
      await writeStaleState();
      final tools = FixtureTools(root: root)..failUnmap = true;
      await expectLater(
        validateWindows(
          tools: tools,
          host: host(),
          releaseCheckoutLimit: 10,
          driveLetters: () => {'C'},
        ),
        throwsA(
          isA<ToolFailure>().having(
            (error) => error.message,
            'message',
            contains('Remove it with: subst Z: /D'),
          ),
        ),
      );
      expectOnlyBundleLeft();
      expect((await report())['flutter_release_built'], isFalse);
    },
  );
  test('without a free drive letter a long checkout fails the Release build '
      'clearly', () async {
    await writeStaleState();
    final tools = FixtureTools(root: root);
    await expectLater(
      validateWindows(
        tools: tools,
        host: host(),
        releaseCheckoutLimit: 10,
        driveLetters: () => {
          for (var code = 0x41; code <= 0x5a; code++) String.fromCharCode(code),
        },
      ),
      throwsA(
        isA<ToolFailure>().having(
          (error) => error.message,
          'message',
          allOf(
            contains('10 characters or fewer'),
            contains('free drive letter'),
            contains(r'C:\src\bloat'),
          ),
        ),
      ),
    );
    final value = await report();
    expect((value['checks'] as Map)['release-build']['status'], 'failed');
    expect(value['flutter_release_built'], isFalse);
    expect(substs(tools), isEmpty);
    expect(tools.buildDirectory, isNull);
    // Nothing was built, so earlier build state is left alone.
    expect(files('.dart_tool/hooks_runner'), ['stale']);
  });
  test('a short checkout builds in place without a drive letter', () async {
    await writeStaleState();
    final tools = FixtureTools(root: root);
    await validateWindows(
      tools: tools,
      host: host(),
      releaseCheckoutLimit: 4096,
      driveLetters: () => throw StateError('Drive letters were listed.'),
    );
    expect(tools.buildDirectory, '${root.path}/apps/bloat');
    expect(substs(tools), isEmpty);
    expect(tools.stateAtBuild, windowsPathBuildState);
    expect(files('.dart_tool/hooks_runner'), ['build-state', 'stale']);
    final value = await report();
    expect(value['status'], 'passed');
    expect(value.containsKey('release_build_drive'), isFalse);
  });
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
