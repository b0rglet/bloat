// Checks that Android packages carry the Matrix libraries dnix.lock records.
//
// The Nix build strips each Android library before it is hashed, and the build
// hook checks it against the lock. Gradle must then package it unchanged
// (keepDebugSymbols in apps/bloat/android/app/build.gradle.kts); if packaging
// stripped or otherwise rewrote it, the APK would ship bytes nobody checked.
// This tool reads every libbloat_core.so in each APK or app bundle and
// compares it with the lock entry for its ABI.
//
//   dart tool/audit_android_apk.dart PACKAGE...
//
// For example, after `flutter build apk --release --flavor unifiedpush`:
//
//   dart tool/audit_android_apk.dart \
//     apps/bloat/build/app/outputs/flutter-apk/app-unifiedpush-release.apk
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';

import 'lib/tool_runtime.dart' as runtime;

/// The Android ABIs Bloat ships, with the dnix target that builds each.
const androidAbiTargets = {
  'arm64-v8a': 'aarch64-linux-android',
  'x86_64': 'x86_64-linux-android',
};

final _library = RegExp(r'^(?:base/)?lib/([^/]+)/libbloat_core\.so$');

/// Compares each libbloat_core.so in [archive] with [lockFiles] and returns
/// the checked entries with their targets. Throws if one differs, has no lock
/// entry, or if the package holds none.
Map<String, String> auditAndroidPackage(
  Archive archive,
  Map<String, dynamic> lockFiles,
) {
  final checked = <String, String>{};
  for (final file in archive.files) {
    final name = file.name;
    if (name.endsWith('libbloat_core.so') && !_library.hasMatch(name)) {
      throw runtime.ToolFailure('Unexpected Matrix library location: $name.');
    }
    final abi = _library.firstMatch(name)?.group(1);
    if (abi == null) continue;
    final target = androidAbiTargets[abi];
    if (target == null) {
      throw runtime.ToolFailure('Bloat ships no Matrix library for $abi.');
    }
    final expected = lockFiles['$target/libbloat_core.so'];
    if (expected is! String) {
      throw runtime.ToolFailure('dnix.lock has no entry for $target.');
    }
    final actual = sha256.convert(file.readBytes() ?? const []).toString();
    if (actual != expected) {
      throw runtime.ToolFailure(
        '$name differs from dnix.lock ($target). Packaging changed the '
        'checked library; keep its symbols in build.gradle.kts.',
      );
    }
    checked[name] = target;
  }
  if (checked.isEmpty) {
    throw const runtime.ToolFailure('The package has no Matrix library.');
  }
  return checked;
}

Future<void> main(List<String> arguments) => runtime.toolMain(() async {
  if (arguments.isEmpty) {
    throw const runtime.ToolFailure(
      'Usage: dart tool/audit_android_apk.dart PACKAGE...',
      exitCode: 2,
    );
  }
  final lock = jsonDecode(
    await File('${runtime.repoRoot.path}/packages/bloat_matrix/dnix.lock')
        .readAsString(),
  ) as Map<String, dynamic>;
  final files = Map<String, dynamic>.from(lock['files'] as Map);
  for (final path in arguments) {
    final input = InputFileStream(path);
    try {
      final checked = auditAndroidPackage(
        ZipDecoder().decodeStream(input),
        files,
      );
      for (final MapEntry(key: name, value: target) in checked.entries) {
        stdout.writeln('$path: $name matches dnix.lock ($target).');
      }
    } finally {
      await input.close();
    }
  }
});
