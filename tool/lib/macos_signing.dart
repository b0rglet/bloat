import 'dart:io';

import 'build_tools.dart';
import 'tool_runtime.dart';

const localSigningFile = '.tools/macos-signing-identity';
const localSigningXcconfig =
    'apps/bloat/macos/Runner/Configs/LocalSigning.xcconfig';

/// Public certificate fingerprint only. The private key stays in OS Keychain.
Future<String?> localSigningIdentity(Directory root) async {
  final file = File('${root.path}/$localSigningFile');
  final config = File('${root.path}/$localSigningXcconfig');
  String? cached, durable;
  if (await file.exists()) {
    cached = (await file.readAsString()).trim().toUpperCase();
    if (!RegExp(r'^[0-9A-F]{40}$').hasMatch(cached)) {
      throw const ToolFailure(
        'Invalid cached macOS signing certificate fingerprint.',
      );
    }
  }
  if (await config.exists()) {
    final settings = (await config.readAsLines())
        .where(
          (line) =>
              RegExp(r'^\s*BLOAT_LOCAL_SIGNING_IDENTITY\s*=').hasMatch(line),
        )
        .toList();
    if (settings.length == 1) {
      durable = RegExp(
        r'^\s*BLOAT_LOCAL_SIGNING_IDENTITY\s*=\s*([0-9A-Fa-f]{40})\s*(?://.*)?$',
      ).firstMatch(settings.single)?.group(1)?.toUpperCase();
    }
    if (durable == null) {
      throw const ToolFailure(
        'Invalid local macOS signing certificate in LocalSigning.xcconfig.',
      );
    }
  }
  if (cached != null && durable != null && cached != durable) {
    throw const ToolFailure(
      'The cached macOS signer and LocalSigning.xcconfig disagree. Preserve the existing Keychain identity and repair the public configuration before building.',
    );
  }
  // The Xcode include survives ordinary .tools cache cleanup and also controls
  // direct Flutter/Xcode builds. Never change identity because a cache vanished.
  return durable ?? cached;
}

Map<String, String> signingEnvironment(
  Map<String, String>? environment, {
  required String? identity,
}) => {
  ...(environment ?? Platform.environment),
  if (identity != null) ...{
    'BLOAT_CODE_SIGN_IDENTITY': identity,
    'FLUTTER_XCODE_BLOAT_LOCAL_SIGNING_IDENTITY': identity,
    'FLUTTER_XCODE_CODE_SIGN_IDENTITY': identity,
    'FLUTTER_XCODE_CODE_SIGN_STYLE': 'Manual',
    'FLUTTER_XCODE_OTHER_CODE_SIGN_FLAGS': '--timestamp=none',
  },
};

String localDesignatedRequirement(String fingerprint) =>
    'identifier "dev.slopbot.bloat" and certificate leaf = H"${fingerprint.toLowerCase()}"';

Future<void> verifyLocalSigner(
  BuildTools tools,
  String app,
  String fingerprint,
) async {
  // Validate the actual certificate, identifier and complete sealed code. A
  // matching certificate name alone is not an identity check.
  await tools.run([
    'codesign',
    '--verify',
    '--deep',
    '--strict',
    '--test-requirement',
    '=${localDesignatedRequirement(fingerprint)}',
    app,
  ]);
  final result = await tools.result([
    'codesign',
    '--display',
    '--requirements',
    '-',
    app,
  ]);
  final text = '${result.stdout}\n${result.stderr}';
  final designated = RegExp(
    r'^designated => (.+)$',
    multiLine: true,
  ).firstMatch(text)?.group(1)?.replaceAll(RegExp(r'\s+'), '').toLowerCase();
  final expected = localDesignatedRequirement(fingerprint)
      .replaceAll(RegExp(r'\s+'), '')
      .toLowerCase();
  if (designated != expected &&
      designated != expected.replaceFirst('certificateleaf', 'certificate0')) {
    throw const ToolFailure(
      'The local app must retain its certificate-bound designated requirement.',
    );
  }
}
