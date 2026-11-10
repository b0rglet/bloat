import 'dart:io';

import 'lib/build_tools.dart';
import 'lib/macos_signing.dart';
import 'lib/tool_runtime.dart';

/// Explicit real-certificate check. Signs a disposable, never-launched bundle;
/// it does not read application credentials or modify any Keychain item.
Future<void> main(List<String> arguments) async {
  exitCode = await reportTool(() async {
    if (arguments.isNotEmpty || !Platform.isMacOS) {
      throw const ToolFailure(
        'Run dart tool/test_macos_finalizer.dart on macOS after local signing setup.',
      );
    }
    final tools = BuildTools();
    final signer = await localSigningIdentity(tools.root);
    if (signer == null) {
      throw const ToolFailure('Configure a local signing identity first.');
    }
    final parent = await privateDirectory(
      Directory('${tools.root.path}/.tools/local-finalizer-tests'),
    );
    final scratch = await parent.createTemp('run-');
    final app = '${scratch.path}/Bloat.app';
    final contents = Directory('$app/Contents');
    final environment = {...Platform.environment}
      ..removeWhere(
        (key, _) => const {
          'BLOAT_CODE_SIGN_IDENTITY',
          'BLOAT_LOCAL_SIGNING_IDENTITY',
          'EXPANDED_CODE_SIGN_IDENTITY',
          'CODE_SIGNING_ALLOWED',
        }.contains(key),
      );
    final finalizer = [
      'bash',
      '${tools.root.path}/tool/finalize_macos_app.sh',
      app,
    ];
    Future<void> stamp(String value) => tools.run([
      '/usr/bin/plutil',
      '-replace',
      'BloatFinalizerFixture',
      '-string',
      value,
      '$app/Contents/Info.plist',
    ], quiet: true);
    try {
      await Directory('${contents.path}/MacOS').create(recursive: true);
      await File('/usr/bin/true').copy('${contents.path}/MacOS/Bloat');
      await File('${contents.path}/Info.plist').writeAsString('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>dev.slopbot.bloat</string>
<key>CFBundleExecutable</key><string>Bloat</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>BloatFinalizerFixture</key><string>original</string>
</dict></plist>
''');
      await tools.run(
        [
          '/usr/bin/codesign',
          '--force',
          '--sign',
          signer,
          '--timestamp=none',
          '--requirements',
          '=designated => ${localDesignatedRequirement(signer)}',
          app,
        ],
        environment: environment,
        quiet: true,
      );
      await stamp('inferred-signer');
      final stale = await Process.run('/usr/bin/codesign', [
        '--verify',
        '--deep',
        '--strict',
        app,
      ]);
      if (stale.exitCode == 0) {
        throw const ToolFailure('The fixture did not invalidate its seal.');
      }
      await tools.run(finalizer, environment: environment, quiet: true);
      await verifyLocalSigner(tools, app, signer);
      await stamp('configured-signer');
      await tools.run(
        finalizer,
        environment: {...environment, 'BLOAT_CODE_SIGN_IDENTITY': signer},
        quiet: true,
      );
      await verifyLocalSigner(tools, app, signer);
      final downgrade = await Process.run(
        finalizer.first,
        finalizer.skip(1).toList(),
        environment: {...environment, 'BLOAT_CODE_SIGN_IDENTITY': '-'},
        includeParentEnvironment: false,
      );
      if (downgrade.exitCode == 0 ||
          !'${downgrade.stderr}'.contains('Refusing to replace')) {
        throw const ToolFailure('The finalizer accepted an ad-hoc downgrade.');
      }
      await verifyLocalSigner(tools, app, signer);
      stdout.writeln(
        'Certificate finalizer passed: post-plist repair, inferred/configured '
        'signer preservation, exact requirement and ad-hoc downgrade rejection.',
      );
    } finally {
      await scratch.delete(recursive: true);
    }
  });
}
