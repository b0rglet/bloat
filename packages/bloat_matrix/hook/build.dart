import 'dart:io';

import 'package:hooks/hooks.dart';
import 'package:code_assets/code_assets.dart';

import '../tool/native_build.dart';

void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final code = input.config.code;
    if (code.linkModePreference == LinkModePreference.static) {
      throw BuildError(message: 'Bloat provides dynamic native libraries.');
    }
    final root = Directory.fromUri(input.packageRoot);
    try {
      final target = nativeTarget(
        code.targetOS.name,
        code.targetArchitecture.name,
        iosSdk: code.targetOS == OS.iOS ? code.iOS.targetSdk.type : null,
      );
      if (code.targetOS == OS.android) {
        requireAndroidApi(root, code.android.targetNdkApi);
      }
      final library = await buildVerified(
        root,
        target,
        Directory.fromUri(input.outputDirectory),
        wslDistributionName: input.userDefines['wsl_distribution'],
      );
      output.assets.code.add(
        CodeAsset(
          package: input.packageName,
          name: 'src/ffi/bindings.dart',
          file: library.uri,
          linkMode: DynamicLoadingBundled(),
        ),
      );
      output.dependencies.addAll(nativeInputs(root));
    } on NativeBuildFailure catch (error) {
      throw BuildError(message: error.message);
    }
  });
}
