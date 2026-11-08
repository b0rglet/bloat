import 'dart:convert';
import 'dart:io';

import '../packages/bloat_matrix/tool/audit_bundle.dart' as native;
import 'alpha_install.dart';
import 'lib/build_tools.dart';
import 'lib/native_license_artifacts.dart';
import 'lib/plist.dart';
import 'lib/tool_runtime.dart';

const identity = 'dev.slopbot.bloat';
const fixtureMarkers = [
  'BLOAT_RETENTION_',
  'BLOAT_SLEEP_',
  'BLOAT_HISTORY_',
  'BLOAT_NOTIFICATION_LIFECYCLE',
  'BLOAT_NOTIFICATION_LOCK_SCREEN',
  'BLOAT_GROWTH_',
  'BLOAT_ALPHA_UPGRADE_',
  'BLOAT_STARTUP_',
  'BLOAT_IDLE_',
  'BLOAT_SCALE_',
  'BLOAT_UI_PREVIEW_',
  'BLOAT_TEST_',
  'BLOAT_PROFILE_',
  'BLOAT_BROWSER_UI_READY',
  'BLOAT_THREAD_',
  'BLOAT_NOTIFICATION_ACCEPTANCE',
  'dev.slopbot.bloat/quit_probe',
  'BLOAT_MACOS_QUIT_',
  'IntegrationTestWidgetsFlutterBinding',
];

bool containsBytes(List<int> bytes, List<int> target) {
  for (var i = 0; i <= bytes.length - target.length; i++) {
    var matches = true;
    for (var j = 0; j < target.length; j++) {
      if (bytes[i + j] != target[j]) {
        matches = false;
        break;
      }
    }
    if (matches) return true;
  }
  return false;
}

Map<String, bool> releaseSigningPolicy(
  String signing,
  Map<String, dynamic> entitlements,
) {
  if (!RegExp(r'flags=0x[0-9a-f]+\([^)]*\bruntime\b').hasMatch(signing)) {
    throw const ToolFailure('Release must enable the hardened runtime.');
  }
  const forbidden = [
    'get-task-allow',
    'cs.debugger',
    'cs.allow-jit',
    'cs.allow-unsigned-executable-memory',
    'cs.allow-dyld-environment-variables',
    'cs.disable-executable-page-protection',
  ];
  bool enabled(Object? value) =>
      value != null &&
      value != false &&
      value != 0 &&
      value != '' &&
      (value is! List || value.isNotEmpty) &&
      (value is! Map || value.isNotEmpty);
  if (forbidden.any(
    (key) => enabled(entitlements['com.apple.security.$key']),
  )) {
    throw const ToolFailure(
      'Release must not grant debugging, injection or executable-memory exceptions.',
    );
  }
  final exception = enabled(
    entitlements['com.apple.security.cs.disable-library-validation'],
  );
  if (exception && !signing.contains('Signature=adhoc')) {
    throw const ToolFailure(
      'The library-validation exception is permitted only for the private ad-hoc prototype.',
    );
  }
  return {
    'hardened_runtime_verified': true,
    'debugger_access_absent': true,
    'library_validation_enabled': !exception,
    'local_adhoc_library_validation_exception': exception,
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
  final policy = releaseSigningPolicy(
    signing.stderr as String,
    parsePlist(entitlements.stdout as String),
  );
  final metadata = await readPlist(File('${app.path}/Contents/Info.plist'));
  if (metadata['CFBundleIdentifier'] != identity ||
      metadata['CFBundleExecutable'] != 'Bloat') {
    throw const ToolFailure(
      'The alpha must retain Bloat’s existing account and application identity.',
    );
  }
  final framework = File(
    '${app.path}/Contents/Frameworks/App.framework/Versions/A/App',
  );
  final mainBytes = await framework.readAsBytes();
  if (fixtureMarkers.any(
    (marker) => containsBytes(mainBytes, utf8.encode(marker)),
  )) {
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

  Future<Map<String, dynamic>> package() async {
    ensurePrivateUmask();
    final destination = Directory('${tools.root.path}/.tools/alpha');
    await destination.create(recursive: true);
    return tools.locked(
      () => withFileLock(File('${destination.path}/package.lock'), () async {
        await recover(destination.path);
        final environment = {
          ...Platform.environment,
          'DEVELOPER_DIR': '/Applications/Xcode.app/Contents/Developer',
          'FLUTTER_MACOS_ARM64_ONLY': 'true',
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
        await audit(source);
        final staged = await destination.createTemp('.stage-');
        var keepStaged = false;
        try {
          await tools.run([
            '/usr/bin/ditto',
            source.path,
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
            keepStaged = true;
            throw ToolFailure(
              'Close the local alpha before replacement. Validated stage: ${staged.path}',
            );
          }
          final app = Directory(await promote(destination.path, staged.path));
          await audit(app);
          final archive = File(
            '${destination.path}/.Bloat-macos-arm64.zip.tmp',
          );
          await tools.run([
            '/usr/bin/ditto',
            '-c',
            '-k',
            '--sequesterRsrc',
            '--keepParent',
            app.path,
            archive.path,
          ]);
          final finalArchive = await archive.rename(
            '${destination.path}/Bloat-macos-arm64.zip',
          );
          await writePrivate(
            File('${destination.path}/archive.json'),
            prettyJson({
              'file': 'Bloat-macos-arm64.zip',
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
          if (await staged.exists() && !keepStaged) {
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
  if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
    stdout.writeln('Usage: dart tool/package_alpha.dart [--audit-app APP]');
    return;
  }
  packager ??= AlphaPackager();
  if (arguments.length == 2 && arguments.first == '--audit-app') {
    stdout.writeln(jsonEncode(await packager.audit(Directory(arguments[1]))));
  } else if (arguments.isEmpty) {
    stdout.writeln(jsonEncode(await packager.package()));
  } else {
    throw const ToolFailure(
      'Usage: dart tool/package_alpha.dart [--audit-app APP]',
      exitCode: 2,
    );
  }
}

Future<void> main(List<String> arguments) async {
  exitCode = await reportTool(() => packageAlpha(arguments));
}
