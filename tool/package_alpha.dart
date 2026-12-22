import 'dart:convert';
import 'dart:io';

import '../packages/bloat_matrix/tool/audit_bundle.dart' as native;
import 'alpha_install.dart';
import 'lib/build_tools.dart';
import 'lib/fixture_entrypoints.dart';
import 'lib/macos_signing.dart';
import 'lib/native_license_artifacts.dart';
import 'lib/native_windows.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';

const identity = 'dev.slopbot.bloat';

Map<String, bool> releaseSigningPolicy(
  String signing,
  Map<String, dynamic> entitlements, {
  bool verifiedLocalSigner = false,
}) {
  if (!RegExp(r'flags=0x[0-9a-f]+\([^)]*\bruntime\b').hasMatch(signing)) {
    throw const ToolFailure('Release must enable the hardened runtime.');
  }
  const allowed = {
    'com.apple.security.app-sandbox',
    'com.apple.security.device.audio-input',
    'com.apple.security.device.camera',
    'com.apple.security.network.client',
    'com.apple.security.files.user-selected.read-write',
    'com.apple.security.cs.disable-library-validation',
  };
  bool enabled(Object? value) =>
      value != null &&
      value != false &&
      value != 0 &&
      value != '' &&
      (value is! List || value.isNotEmpty) &&
      (value is! Map || value.isNotEmpty);
  if (entitlements['com.apple.security.app-sandbox'] != true ||
      entitlements.entries.any(
        (entry) => enabled(entry.value) && !allowed.contains(entry.key),
      )) {
    throw const ToolFailure(
      'Release requires the sandbox and the reviewed alpha entitlements.',
    );
  }
  final exception = enabled(
    entitlements['com.apple.security.cs.disable-library-validation'],
  );
  if (exception &&
      !signing.contains('Signature=adhoc') &&
      !verifiedLocalSigner) {
    throw const ToolFailure(
      'The library-validation exception requires ad-hoc signing or the verified configured local certificate.',
    );
  }
  return {
    'hardened_runtime_verified': true,
    'debugger_access_absent': true,
    'library_validation_enabled': !exception,
    'local_adhoc_library_validation_exception':
        exception && signing.contains('Signature=adhoc'),
    'local_certificate_library_validation_exception':
        exception && verifiedLocalSigner,
  };
}

Future<Map<String, dynamic>> auditApplication(
  Directory app, {
  BuildTools? tools,
  Future<Map<String, Object>> Function(Directory)? nativeAudit,
}) async {
  tools ??= BuildTools();
  await tools.run(['codesign', '--verify', '--deep', '--strict', app.path]);
  final signing = await tools.result([
    'codesign',
    '--display',
    '--verbose=4',
    app.path,
  ]);
  final entitlements = await tools.result([
    'codesign',
    '--display',
    '--entitlements',
    ':-',
    app.path,
  ]);
  final localSigner = await localSigningIdentity(tools.root);
  if (localSigner != null) {
    await verifyLocalSigner(tools, app.path, localSigner);
  }
  final policy = releaseSigningPolicy(
    signing.stderr as String,
    parsePlist(entitlements.stdout as String),
    verifiedLocalSigner: localSigner != null,
  );
  final metadata = await readPlist(File('${app.path}/Contents/Info.plist'));
  if (metadata['CFBundleIdentifier'] != identity ||
      metadata['CFBundleExecutable'] != 'Bloat') {
    throw const ToolFailure(
      'The alpha must retain Bloat’s existing account and application identity.',
    );
  }
  if (metadata['BloatMultiWindow'] != true &&
      metadata['BloatMultiWindow'] != 'YES') {
    throw const ToolFailure(
      'The alpha must use the production native window host.',
    );
  }
  final framework = File(
    '${app.path}/Contents/Frameworks/App.framework/Versions/A/App',
  );
  final mainBytes = await framework.readAsBytes();
  if (containsFixtureEntrypoint(mainBytes)) {
    throw const ToolFailure('A fixture entry point is present in the alpha.');
  }
  final audited =
      await (nativeAudit?.call(app) ??
          native.auditBundle(
            app,
            package: Directory('${tools.root.path}/packages/bloat_matrix'),
          ));
  final targets = (audited['native_sections_sha256'] as Map).keys
      .cast<String>()
      .toSet();
  final Map<String, Object> licenses;
  try {
    licenses = await auditNativeLicenseArtifacts(
      repositoryRoot: tools.root,
      bundledAssets: Directory(
        '${app.path}/Contents/Frameworks/App.framework/Versions/A/Resources/flutter_assets/assets/licenses',
      ),
      targets: targets,
    );
  } on NativeLicenseArtifactsFailure catch (error) {
    throw ToolFailure(error.message);
  }
  final library = File(
    '${app.path}/Contents/Frameworks/bloat_core.framework/Versions/A/bloat_core',
  );
  return {
    'bundle_identifier': identity,
    'version': metadata['CFBundleShortVersionString'],
    'build': metadata['CFBundleVersion'],
    'minimum_macos': metadata['LSMinimumSystemVersion'],
    'native_abi': audited['abi'],
    'native_license_assets': licenses,
    'native_loader_matches_locked_source':
        audited['native_loader_matches_locked_source'],
    'native_code_matches_locked_source':
        audited['native_code_matches_locked_source'],
    'native_sections_match_locked_source':
        audited['native_sections_match_locked_source'],
    'native_sections_sha256': audited['native_sections_sha256'],
    'native_code_sha256': audited['native_code_sha256'],
    'native_external_build_paths_absent':
        audited['external_build_paths_absent'],
    'main_sha256': native.digest(mainBytes),
    'native_bundled_sha256': native.digest(await library.readAsBytes()),
    ...policy,
    'signature_verified': true,
    'fixture_entrypoints_absent': true,
  };
}

class AlphaPackager {
  AlphaPackager({BuildTools? tools}) : tools = tools ?? BuildTools();
  final BuildTools tools;
  Future<Map<String, dynamic>> audit(Directory app) =>
      auditApplication(app, tools: tools);

  Future<void> _createDiskImage(Directory app, File image) async {
    // Keep the private manifest and build files off the installation volume.
    final payload = await Directory('${image.parent.path}/payload').create();
    await tools.run(['/bin/chmod', '-R', 'a+rX', payload.path]);
    final copy = Directory('${payload.path}/Bloat.app');
    await tools.run(['/usr/bin/ditto', app.path, copy.path]);
    await audit(copy);
    await Link('${payload.path}/Applications').create('/Applications');
    await tools.run([
      '/usr/bin/hdiutil',
      'create',
      '-quiet',
      '-format',
      'UDZO',
      '-volname',
      'Bloat Beta',
      '-srcfolder',
      payload.path,
      image.path,
    ]);
    await tools.run(['/usr/bin/hdiutil', 'verify', '-quiet', image.path]);
  }

  Future<Map<String, dynamic>> package({bool dmg = false}) async {
    ensurePrivateUmask();
    final destination = Directory('${tools.root.path}/.tools/alpha');
    await destination.create(recursive: true);
    return tools.locked(
      () => withFileLock(File('${destination.path}/package.lock'), () async {
        await recover(destination.path);
        final signer = await localSigningIdentity(tools.root);
        final environment = {
          ...signingEnvironment(Platform.environment, identity: signer),
          'FLUTTER_MACOS_ARM64_ONLY': 'true',
          nativeWindowsBuildSetting: 'YES',
        };
        await tools.logged(
          ['flutter', 'build', 'macos', '--release', '--target=lib/main.dart'],
          File('${destination.path}/build.log'),
          cwd: Directory('${tools.root.path}/apps/bloat'),
          environment: environment,
        );
        final source = Directory(
          '${tools.root.path}/apps/bloat/build/macos/Build/Products/Release/Bloat.app',
        );
        await tools.run([
          'bash',
          'tool/finalize_macos_app.sh',
          source.path,
        ], environment: environment);
        await audit(source);
        final staged = await destination.createTemp('.stage-');
        try {
          await tools.run([
            '/usr/bin/ditto',
            source.path,
            '${staged.path}/Bloat.app',
          ]);
          // The staging directory stays private. The distributed bundle must be readable and runnable by its recipient.
          await tools.run([
            '/bin/chmod',
            '-R',
            'a+rX',
            '${staged.path}/Bloat.app',
          ]);
          final receipt = {
            'installer': 'bloat-private-alpha-v1',
            'created': DateTime.now().toUtc().toIso8601String(),
            ...await audit(Directory('${staged.path}/Bloat.app')),
            'source_native_lock': jsonDecode(
              await File('${tools.root.path}/packages/bloat_matrix/dnix.lock')
                  .readAsString(),
            ),
            'signing':
                'local development signing; not a notarized public release',
          };
          await writePrivate(
            File('${staged.path}/manifest.json'),
            prettyJson(receipt),
          );
          final target =
              '${destination.path}/current/Bloat.app/Contents/MacOS/Bloat';
          final processes = await tools.output([
            '/bin/ps',
            '-ww',
            '-axo',
            'pid=,comm=',
          ]);
          if (const LineSplitter()
              .convert(processes)
              .any(
                (line) =>
                    RegExp(r'^\s*\d+\s+').hasMatch(line) &&
                    line.replaceFirst(RegExp(r'^\s*\d+\s+'), '') == target,
              )) {
            throw const ToolFailure(
              'Close the local alpha before replacement.',
            );
          }
          final app = Directory(await promote(destination.path, staged.path));
          await audit(app);
          final name = dmg
              ? 'Bloat-beta-macos-arm64.dmg'
              : 'Bloat-macos-arm64.zip';
          final scratch = await destination.createTemp('.archive-');
          final finalArchive = File('${destination.path}/$name');
          try {
            final archive = File('${scratch.path}/$name');
            if (dmg) {
              await _createDiskImage(app, archive);
            } else {
              await tools.run([
                '/usr/bin/ditto',
                '-c',
                '-k',
                '--sequesterRsrc',
                '--keepParent',
                app.path,
                archive.path,
              ]);
            }
            await archive.rename(finalArchive.path);
          } finally {
            await scratch.delete(recursive: true);
          }
          await writePrivate(
            File('${destination.path}/archive.json'),
            prettyJson({
              'file': name,
              'sha256': native.digest(await finalArchive.readAsBytes()),
              'bytes': await finalArchive.length(),
            }),
          );
          return {
            'app': app.path,
            'archive': finalArchive.path,
            'native_abi': receipt['native_abi'],
          };
        } finally {
          if (await staged.exists()) {
            await staged.delete(recursive: true);
          }
        }
      }),
    );
  }
}

Future<void> packageAlpha(
  List<String> arguments, {
  AlphaPackager? packager,
}) async {
  const usage = 'Usage: dart tool/package_alpha.dart [--dmg | --audit-app APP]';
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln(usage);
    return;
  }
  packager ??= AlphaPackager();
  if (arguments.length == 2 && arguments.first == '--audit-app') {
    stdout.writeln(jsonEncode(await packager.audit(Directory(arguments[1]))));
  } else if (arguments.isEmpty ||
      (arguments.length == 1 && arguments.single == '--dmg')) {
    stdout.writeln(
      jsonEncode(await packager.package(dmg: arguments.isNotEmpty)),
    );
  } else {
    throw const ToolFailure(usage, exitCode: 2);
  }
}

Future<void> main(List<String> arguments) async {
  exitCode = await reportTool(() => packageAlpha(arguments));
}
