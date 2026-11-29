import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'native_build.dart';

Future<void> main(List<String> args) async {
  final root = Directory.fromUri(Platform.script.resolve('../'));
  if (args.isEmpty) {
    stderr.writeln('Pass explicit target triples to rebuild and lock.');
    exitCode = 2;
    return;
  }
  final file = File('${root.path}/dnix.lock');
  final previous = file.existsSync()
      ? readNativeJson(file)
      : <String, dynamic>{};
  final files = Map<String, dynamic>.from(previous['files'] as Map? ?? {});
  for (final target in args) {
    final built = await buildSource(
      root,
      target,
      Directory('${root.path}/.dart_tool/dnix-lock'),
    );
    try {
      files['$target/${libraryName(target)}'] = sha256
          .convert(await built.readAsBytes())
          .toString();
      if (hasSymbols(target)) {
        files[symbolsKey(target)] = sha256
            .convert(await symbolsBeside(built).readAsBytes())
            .toString();
      }
    } finally {
      await releaseSourceBuild(built);
    }
  }
  final release = releaseId(files);
  final lock = {
    'release': release,
    'date': release == previous['release']
        ? previous['date']
        : DateTime.now().toUtc().toIso8601String().substring(0, 10),
    'files': files,
  };
  final pending = File('${file.path}.tmp');
  await pending.writeAsString(
    '${const JsonEncoder.withIndent('  ').convert(lock)}\n',
  );
  await pending.rename(file.path);
  stdout.writeln('Updated native hashes for ${args.join(', ')}.');
}
