/// Integrity-locked independent JavaScript client; never an app dependency.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';

Future<void> setupMatrixInterop() async {
  final directory = await privateDirectory(
    Directory('${repoRoot.path}/.tools/matrix-js-interop'),
  );
  final expression =
      'let f = builtins.getFlake ${jsonEncode('git+${repoRoot.uri}?dir=packages/bloat_matrix')}; p = import f.inputs.dnix.inputs.nixpkgs { system = builtins.currentSystem; }; in p.nodejs_24';
  final node = Directory(
    await capture([
      'nix',
      '--extra-experimental-features',
      'nix-command flakes',
      'build',
      '--builders',
      '',
      '--no-write-lock-file',
      '--impure',
      '--print-out-paths',
      '--out-link',
      '${directory.path}/node',
      '--expr',
      expression,
    ]),
  );
  for (final name in ['package.json', 'package-lock.json']) {
    await File('${repoRoot.path}/tool/matrix-js/$name')
        .copy('${directory.path}/$name');
  }
  await writePrivate(File('${directory.path}/node.path'), '${node.path}\n');
  final empty = File('${directory.path}/empty.npmrc');
  await writePrivate(empty, '');
  await runChecked(
    [
      '${node.path}/bin/npm',
      'ci',
      '--ignore-scripts',
      '--no-audit',
      '--no-fund',
      '--registry=https://registry.npmjs.org',
    ],
    cwd: directory,
    environment: {
      ...Platform.environment,
      'PATH': '${node.path}/bin:${Platform.environment['PATH'] ?? ''}',
      'NPM_CONFIG_USERCONFIG': empty.path,
      'NPM_CONFIG_GLOBALCONFIG': '${directory.path}/global.npmrc',
      'NPM_CONFIG_CACHE': '${directory.path}/cache',
    },
  );
}

Future<void> main() => toolMain(setupMatrixInterop);
