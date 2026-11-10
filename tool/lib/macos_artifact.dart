import 'dart:io';

import 'build_tools.dart';
import 'macos_signing.dart';
import 'native_windows.dart';
import 'tool_runtime.dart';

enum MacosArtifactKind { application, fixture }

/// The caller owns the desktop build lock through use and restoration of the
/// shared Flutter products. Alternate checkouts are used only for fixtures;
/// verification tools and the finalizer always come from [tools.root].
Future<String> buildMacosArtifact(
  BuildTools tools, {
  required String mode,
  required MacosArtifactKind kind,
  bool? nativeWindows,
  List<String> arguments = const [],
  Map<String, String>? environment,
  Directory? sourceRoot,
  File? buildLog,
  File? auditLog,
}) async {
  if (!{'debug', 'profile', 'release'}.contains(mode)) {
    throw const ToolFailure('Unsupported macOS build mode.');
  }
  if (sourceRoot != null && kind != MacosArtifactKind.fixture) {
    throw const ToolFailure('Alternate source roots are only for fixtures.');
  }
  if (nativeWindows != null && kind != MacosArtifactKind.fixture) {
    throw const ToolFailure('Native window overrides are only for fixtures.');
  }
  final enableWindows =
      kind == MacosArtifactKind.application || nativeWindows == true;
  final signer = kind == MacosArtifactKind.fixture
      ? '-'
      : await localSigningIdentity(tools.root);
  final signedEnvironment = signingEnvironment(environment, identity: signer);
  final buildEnvironment = {
    ...signedEnvironment,
    nativeWindowsBuildSetting: enableWindows ? 'YES' : 'NO',
  };
  final application = Directory(
    '${(sourceRoot ?? tools.root).path}/apps/bloat',
  );
  final product = '${mode[0].toUpperCase()}${mode.substring(1)}';
  final app =
      '${application.path}/build/macos/Build/Products/$product/Bloat.app';
  final build = ['flutter', 'build', 'macos', '--$mode', ...arguments];
  if (buildLog == null) {
    await tools.run(build, cwd: application, environment: buildEnvironment);
  } else {
    await tools.logged(
      build,
      buildLog,
      cwd: application,
      environment: buildEnvironment,
    );
  }
  // Explicitly stamp shared products before signing. This also supports old
  // source checkouts used by upgrade fixtures and avoids retaining fixture mode
  // when the normal application is restored over the same build directory.
  await tools.run([
    '/usr/bin/plutil',
    '-replace',
    'BloatMultiWindow',
    '-bool',
    '$enableWindows',
    '$app/Contents/Info.plist',
  ], environment: signedEnvironment);
  await tools.run([
    'bash',
    'tool/finalize_macos_app.sh',
    app,
  ], environment: signedEnvironment);
  if (signer != null && signer != '-') {
    await verifyLocalSigner(tools, app, signer);
  }
  final audit = kind == MacosArtifactKind.fixture
      ? ['codesign', '--verify', '--deep', '--strict', app]
      : [
          'dart',
          if (mode == 'release') ...[
            'tool/package_alpha.dart',
            '--audit-app',
          ] else
            'packages/bloat_matrix/tool/audit_bundle.dart',
          app,
        ];
  if (auditLog == null) {
    await tools.run(audit, environment: environment);
  } else {
    await tools.logged(audit, auditLog, environment: environment);
  }
  return app;
}
