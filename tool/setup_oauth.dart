/// Real MAS and PostgreSQL tooling from the existing pinned Nix input.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/tool_runtime.dart';

Future<List<Directory>> setupOAuth() async {
  final tools = await privateDirectory(
    Directory('${repoRoot.path}/.tools/oauth-tools'),
  );
  final uri = jsonEncode('git+${repoRoot.uri}?dir=packages/bloat_matrix');
  final prefix =
      'let f = builtins.getFlake $uri; p = import f.inputs.dnix.inputs.nixpkgs { system = builtins.currentSystem; }; in ';
  final providers = await capture([
    'nix',
    '--extra-experimental-features',
    'nix-command flakes',
    'build',
    '--no-write-lock-file',
    '--impure',
    '--print-out-paths',
    '--out-link',
    '${tools.path}/servers',
    '--expr',
    '$prefix[ p.matrix-authentication-service p.postgresql ]',
  ]);
  await writePrivate(
    File('${repoRoot.path}/.tools/oauth-tools.paths'),
    '$providers\n',
  );
  return providers
      .split('\n')
      .where((s) => s.isNotEmpty)
      .map(Directory.new)
      .toList();
}

Future<void> main() => toolMain(() async {
  await setupOAuth();
});
