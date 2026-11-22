// Audit and package an existing Linux Release bundle as a per-user installable
// archive (tool/linux/install.sh). Never downloads native code, builds with an
// unverified lock, signs, installs or uploads anything.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'lib/fixture_entrypoints.dart';
import 'lib/native_license_artifacts.dart';
import 'package_windows.dart' show WindowsPackageFailure, inspectWindowsAot;

class LinuxPackageFailure implements Exception {
  const LinuxPackageFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

Never _fail(String message) => throw LinuxPackageFailure(message);

const linuxDesktopEntry = 'share/applications/dev.slopbot.bloat.desktop';
const linuxMetainfo = 'share/metainfo/dev.slopbot.bloat.metainfo.xml';
const linuxIconSizes = [16, 32, 64, 128, 256, 512];

void validateLinuxBundlePath(String path) {
  if (path.isEmpty ||
      path.length > 4096 ||
      path.startsWith('/') ||
      RegExp(r'[\x00-\x1f\x7f\\]').hasMatch(path) ||
      path
          .split('/')
          .any((part) => part.isEmpty || part == '.' || part == '..')) {
    _fail('Invalid Linux bundle path.');
  }
}

/// The ELF machine of a 64-bit little-endian image, or null if [bytes] is
/// not an ELF file.
int? linuxElfMachine(Uint8List bytes) {
  if (bytes.length < 64 ||
      bytes[0] != 0x7f ||
      bytes[1] != 0x45 ||
      bytes[2] != 0x4c ||
      bytes[3] != 0x46) {
    return null;
  }
  if (bytes[4] != 2 || bytes[5] != 1) {
    _fail('Expected little-endian 64-bit ELF images.');
  }
  return ByteData.sublistView(bytes).getUint16(18, Endian.little);
}

Future<Map<String, Object>> auditLinuxBundle(
  Directory bundle,
  String architecture,
  Map<String, dynamic> lock, {
  required Directory repositoryRoot,
}) async {
  final machine = switch (architecture) {
    'x86_64' => 62,
    'arm64' => 183,
    _ => _fail('Choose x86_64 or arm64.'),
  };
  final triple = architecture == 'arm64'
      ? 'aarch64-unknown-linux-gnu'
      : 'x86_64-unknown-linux-gnu';
  final expected = (lock['files'] as Map)['$triple/libbloat_core.so'];
  if (expected is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) {
    _fail('The native lock has no reference for this CPU.');
  }
  final files = <String, Map<String, Object>>{};
  await for (final entity in bundle.list(recursive: true, followLinks: false)) {
    if (entity is Link) _fail('Bundle links are not permitted.');
    if (entity is Directory) continue;
    final stat = await entity.stat();
    if (entity is! File ||
        stat.type != FileSystemEntityType.file ||
        (!Platform.isWindows && (stat.mode & 0xf000) != 0x8000)) {
      _fail('Only regular files can be packaged.');
    }
    final relative = p
        .split(p.relative(entity.path, from: bundle.path))
        .join('/');
    validateLinuxBundlePath(relative);
    if (relative.endsWith('/kernel_blob.bin') ||
        relative.endsWith('.debug') ||
        relative.endsWith('.dSYM')) {
      _fail('Package a Release build without development artifacts.');
    }
    final bytes = await entity.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    final mode = stat.mode & 0x1ff;
    files[relative] = {'size': bytes.length, 'sha256': digest, 'mode': mode};
    if (relative == 'lib/libapp.so') {
      try {
        if (inspectWindowsAot(bytes) != machine) {
          _fail('Mixed architecture in the Flutter AOT snapshot.');
        }
      } on WindowsPackageFailure catch (error) {
        _fail(error.message);
      }
      if (containsFixtureEntrypoint(bytes)) {
        _fail('A fixture entry point is present in the Linux release.');
      }
      continue;
    }
    final elf = linuxElfMachine(bytes);
    if (elf != null && elf != machine) {
      _fail('Mixed architecture in $relative.');
    }
    if ((relative == 'bloat' || relative.endsWith('.so')) && elf == null) {
      _fail('$relative is not an ELF image.');
    }
    if (relative == 'lib/libbloat_core.so' && digest != expected) {
      _fail('Matrix library differs from dnix.lock.');
    }
  }
  for (final required in [
    'bloat',
    'lib/libflutter_linux_gtk.so',
    'lib/libapp.so',
    'lib/libbloat_core.so',
    'data/icudtl.dat',
    linuxDesktopEntry,
    linuxMetainfo,
    for (final size in linuxIconSizes)
      'share/icons/hicolor/${size}x$size/apps/dev.slopbot.bloat.png',
  ]) {
    if (!files.containsKey(required)) {
      _fail('Incomplete release bundle: missing $required.');
    }
  }
  if (!files.keys.any((name) => name.startsWith('data/flutter_assets/'))) {
    _fail('Flutter assets are missing.');
  }
  if ((files['bloat']!['mode'] as int) & 0x40 == 0) {
    _fail('The bloat executable is not executable.');
  }
  final entry = await File(p.join(bundle.path, linuxDesktopEntry))
      .readAsString();
  // D-Bus activation for GIO launchers, and an Exec line the installer makes
  // absolute for launchers that run it; both reach the running instance.
  final lines = entry.split('\n');
  if (!lines.contains('DBusActivatable=true') ||
      lines.where((line) => line.startsWith('Exec=')).toList().join() !=
          'Exec=bloat %u' ||
      !lines.contains('MimeType=x-scheme-handler/dev.slopbot.bloat;')) {
    _fail('The desktop entry does not route browser sign-in to Bloat.');
  }
  final Map<String, Object> licenses;
  try {
    licenses = await auditNativeLicenseArtifacts(
      repositoryRoot: repositoryRoot,
      bundledAssets: Directory(
        p.join(bundle.path, 'data/flutter_assets/assets/licenses'),
      ),
      targets: {triple},
    );
  } on NativeLicenseArtifactsFailure catch (error) {
    _fail(error.message);
  }
  return {
    'architecture': architecture,
    'native_release': lock['release'] as String,
    'files': files,
    'native_license_assets': licenses,
    'fixture_entrypoints_absent': true,
    'runtime_executed': false,
  };
}

/// Packages only audited bytes. SHA256SUMS lets install.sh verify the payload
/// before and after copying; the receipt covers the installer scripts too.
Future<Map<String, Object>> createLinuxPackage({
  required Directory bundle,
  required String architecture,
  required Map<String, dynamic> lock,
  required Directory repositoryRoot,
  required Directory installer,
  required Directory output,
}) async {
  if (await output.exists() ||
      p.isWithin(bundle.absolute.path, output.absolute.path) ||
      p.equals(bundle.absolute.path, output.absolute.path)) {
    _fail('Choose a new output directory outside the bundle.');
  }
  final report = await auditLinuxBundle(
    bundle,
    architecture,
    lock,
    repositoryRoot: repositoryRoot,
  );
  final root = 'bloat-linux-$architecture';
  final files = Map<String, Object>.from(report['files'] as Map);
  final archive = Archive();
  // Reproducible archives: fixed timestamps and sorted entries.
  const timestamp = 0;
  void add(String name, List<int> bytes, int mode) => archive.addFile(
    ArchiveFile('$root/$name', bytes.length, bytes)
      ..mode = mode
      ..lastModTime = timestamp,
  );
  final sums = StringBuffer();
  final entries = files.keys.toList()..sort();
  for (final relative in entries) {
    final bytes = await File(p.join(bundle.path, relative)).readAsBytes();
    final info = files[relative] as Map;
    if (sha256.convert(bytes).toString() != info['sha256']) {
      _fail('Bundle changed during packaging.');
    }
    add('bundle/$relative', bytes, (info['mode'] as int) | 0x124);
    sums.writeln('${info['sha256']}  bundle/$relative');
  }
  final installers = <String, Object>{};
  for (final script in ['install.sh', 'uninstall.sh']) {
    final bytes = await File(p.join(installer.path, script)).readAsBytes();
    add(script, bytes, 0x1ed);
    installers[script] = {
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    };
  }
  final checksums = utf8.encode(sums.toString());
  add('SHA256SUMS', checksums, 0x1a4);
  final receipt = utf8.encode(
    '${const JsonEncoder.withIndent('  ').convert({'installer': 'bloat-linux-v1', 'schema': 1, 'architecture': architecture, 'native_release': report['native_release'], 'files': files, 'installers': installers})}\n',
  );
  add('bloat-install.json', receipt, 0x1a4);
  final tarball = Uint8List.fromList(
    GZipEncoder().encode(TarEncoder().encode(archive)),
  );
  final result = {
    ...report,
    'installers': installers,
    'checksums_sha256': sha256.convert(checksums).toString(),
    'installation_manifest_sha256': sha256.convert(receipt).toString(),
    'archive_sha256': sha256.convert(tarball).toString(),
  };
  await output.create(recursive: true);
  await File('${output.path}/$root.tar.gz').writeAsBytes(tarball, flush: true);
  await File('${output.path}/manifest.json').writeAsString(
    '${const JsonEncoder.withIndent('  ').convert(result)}\n',
    flush: true,
  );
  return result;
}

Future<void> main(List<String> arguments) async {
  final parser = ArgParser()
    ..addOption('bundle', mandatory: true)
    ..addOption('arch', allowed: ['x86_64', 'arm64'], mandatory: true)
    ..addOption('output', mandatory: true);
  try {
    final args = parser.parse(arguments);
    final root = Directory.fromUri(Platform.script.resolve('../'));
    final bundle = Directory(args['bundle'] as String).absolute;
    final output = Directory(args['output'] as String).absolute;
    final lock = jsonDecode(
      await File('${root.path}/packages/bloat_matrix/dnix.lock').readAsString(),
    ) as Map<String, dynamic>;
    await createLinuxPackage(
      bundle: bundle,
      architecture: args['arch'] as String,
      lock: lock,
      repositoryRoot: root,
      installer: Directory('${root.path}/tool/linux'),
      output: output,
    );
    stdout.writeln(
      'Created local Linux ${args['arch']} package and audit manifest. Not signed, installed, executed or uploaded.',
    );
  } catch (error) {
    stderr.writeln(
      error is LinuxPackageFailure
          ? error.message
          : 'Linux packaging failed. Check arguments and file access.\n${parser.usage}',
    );
    exitCode = 1;
  }
}
