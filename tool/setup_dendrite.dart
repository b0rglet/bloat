/// Source-build the checksum-pinned independent homeserver through Go's registry.
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'lib/tool_runtime.dart';

const dendriteModule = 'github.com/element-hq/dendrite',
    dendriteVersion = 'v0.15.2';
const dendriteSum = 'h1:lfb7LC5k/YE0EQbRioro/HQMsjoMbfl1KYEtgH3aaIE=';
const dendriteModSum = 'h1:dIl/kWZbCMWYGoqRUUFTcTwNTQP0nt4GeutyKz+pCok=';
const dendriteCommands = ['dendrite', 'generate-config', 'generate-keys'];
Future<Directory> dendriteBinaries() async {
  final environment = {
    ...Platform.environment,
    'GOPROXY': 'https://proxy.golang.org',
    'GOSUMDB': 'sum.golang.org',
    'GOTOOLCHAIN': 'local',
  };
  final module = jsonDecode(
    await capture([
      'go',
      'mod',
      'download',
      '-json',
      '$dendriteModule@$dendriteVersion',
    ], environment: environment),
  ) as Map;
  if (module['Sum'] != dendriteSum || module['GoModSum'] != dendriteModSum) {
    throw const ToolFailure(
      'The pinned Dendrite source checksum did not match.',
    );
  }
  final output = await privateDirectory(
    Directory('${repoRoot.path}/.tools/dendrite-bin'),
  );
  final receipt = File('${output.path}/source-build.json');
  final identity = {
    'module': dendriteModule,
    'version': dendriteVersion,
    'sum': dendriteSum,
    'go_mod_sum': dendriteModSum,
    'compiler': await capture(['go', 'version']),
  };
  Future<Map<String, String>> hashes() async => {
    for (final name in dendriteCommands)
      name: (await sha256.bind(File('${output.path}/$name').openRead()).first)
          .toString(),
  };
  if (await receipt.exists() &&
      dendriteCommands.every(
        (name) => File('${output.path}/$name').existsSync(),
      )) {
    final saved = jsonDecode(await receipt.readAsString()) as Map;
    if (jsonEncode(saved['source']) == jsonEncode(identity) &&
        jsonEncode(saved['binaries']) == jsonEncode(await hashes())) {
      return output;
    }
  }
  await runChecked(
    [
      'go',
      'build',
      '-mod=readonly',
      '-o',
      '${output.path}/',
      ...dendriteCommands.map((name) => './cmd/$name'),
    ],
    cwd: Directory(module['Dir'] as String),
    environment: environment,
  );
  await runChecked(
    ['go', 'mod', 'verify'],
    cwd: Directory(module['Dir'] as String),
    environment: environment,
  );
  await writePrivate(
    receipt,
    '${const JsonEncoder.withIndent('  ').convert({'source': identity, 'binaries': await hashes()})}\n',
  );
  return output;
}

Future<void> main() => toolMain(() async {
  stdout.writeln((await dendriteBinaries()).path);
});
