import 'dart:ffi';
import 'dart:io';

import 'native_build.dart';

Future<void> main(List<String> args) async {
  final root = Directory.fromUri(Platform.script.resolve('../'));
  final target = args.isEmpty
      ? nativeTarget(
          Platform.operatingSystem,
          Abi.current().toString().split('_').last,
        )
      : args.single;
  await buildVerified(
    root,
    target,
    Directory('${root.path}/.dart_tool/dnix-verify'),
    rebuild: true,
  );
  stdout.writeln('Independent source build matches dnix.lock for $target.');
}
