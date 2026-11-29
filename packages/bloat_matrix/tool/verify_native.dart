import 'dart:ffi';
import 'dart:io';

import 'native_build.dart';

Future<void> main(List<String> args) async {
  final root = Directory.fromUri(Platform.script.resolve('../'));
  if (args.isNotEmpty &&
      args.length != 1 &&
      !(args.length == 3 && args[1] == '--wsl-distribution')) {
    stderr.writeln(
      'Usage: dart tool/verify_native.dart [target [--wsl-distribution name]]',
    );
    exitCode = 2;
    return;
  }
  final target = args.isEmpty
      ? nativeTarget(
          Platform.operatingSystem,
          Abi.current().toString().split('_').last,
        )
      : args.first;
  await buildVerified(
    root,
    target,
    Directory('${root.path}/.dart_tool/dnix-verify'),
    rebuild: true,
    symbols: true,
    wslDistributionName: args.length == 3 ? args[2] : null,
  );
  stdout.writeln(
    hasSymbols(target)
        ? 'Independent source build matches dnix.lock for $target and its '
              'unstripped library.'
        : 'Independent source build matches dnix.lock for $target.',
  );
}
