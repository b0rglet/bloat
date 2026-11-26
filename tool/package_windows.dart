// Audit and package an existing Windows Release bundle. Never downloads native
// code, builds with an unverified lock, signs, installs, or uploads anything.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'lib/native_license_artifacts.dart';
import 'lib/fixture_entrypoints.dart';

class WindowsPackageFailure implements Exception {
  const WindowsPackageFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

Never _fail(String message) => throw WindowsPackageFailure(message);

void validateWindowsBundlePath(String path) {
  if (path.length > 4096 ||
      RegExp(r'[\\:\x00-\x1f<>"|?*]').hasMatch(path) ||
      path
          .split('/')
          .any(
            (part) =>
                part.isEmpty ||
                part == '.' ||
                part == '..' ||
                RegExp(r'[. ]$').hasMatch(part) ||
                RegExp(
                  r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
                  caseSensitive: false,
                ).hasMatch(part),
          )) {
    _fail('Invalid Windows bundle path.');
  }
}

/// Bounds-checked PE32+ loader metadata, usable on every build host.
({int machine, List<String> imports}) inspectWindowsImage(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  void bounds(int at, int count) {
    if (at < 0 || count < 0 || at > bytes.length || count > bytes.length - at) {
      _fail('Truncated Windows image.');
    }
  }

  int word(int at) {
    bounds(at, 2);
    return data.getUint16(at, Endian.little);
  }

  int dword(int at) {
    bounds(at, 4);
    return data.getUint32(at, Endian.little);
  }

  if (word(0) != 0x5a4d) _fail('Expected a Windows executable image.');
  final pe = dword(0x3c);
  if (pe < 0x40 || dword(pe) != 0x4550) {
    _fail('Invalid Windows image signature.');
  }
  final machine = word(pe + 4), sections = word(pe + 6);
  final optional = pe + 24, size = word(pe + 20);
  if (size < 112 || word(optional) != 0x20b || sections < 1 || sections > 96) {
    _fail('Expected a bounded PE32+ image.');
  }
  bounds(optional, size + sections * 40);
  final directoryCount = dword(optional + 108);
  if (directoryCount > 16 || 112 + directoryCount * 8 > size) {
    _fail('Invalid PE data directories.');
  }
  int offset(int rva, int count) {
    for (var index = 0; index < sections; index++) {
      final section = optional + size + index * 40;
      final address = dword(section + 12), rawSize = dword(section + 16);
      final raw = dword(section + 20);
      bounds(raw, rawSize);
      if (rva >= address &&
          rva - address <= rawSize &&
          count <= rawSize - (rva - address)) {
        final at = raw + rva - address;
        bounds(at, count);
        return at;
      }
    }
    _fail('Invalid PE import address.');
  }

  String name(int rva) {
    final out = <int>[];
    for (var i = 0; i < 256; i++) {
      final byte = bytes[offset(rva + i, 1)];
      if (byte == 0) {
        final value = ascii.decode(out, allowInvalid: false).toLowerCase();
        if (!RegExp(r'^[a-z0-9_.-]+\.(dll|drv)$').hasMatch(value)) {
          _fail('Invalid DLL import name.');
        }
        return value;
      }
      if (byte > 127) _fail('Invalid DLL import name.');
      out.add(byte);
    }
    _fail('Unbounded DLL import name.');
  }

  final imports = <String>{};
  for (final (directory, stride, nameOffset) in [(1, 20, 12), (13, 32, 4)]) {
    if (directory >= directoryCount) continue;
    final rva = dword(optional + 112 + directory * 8);
    final length = dword(optional + 116 + directory * 8);
    if (rva == 0 && length == 0) continue;
    if (rva == 0 || length < stride || length > 1024 * 1024) {
      _fail('Invalid DLL import directory.');
    }
    var terminated = false;
    for (var index = 0; (index + 1) * stride <= length; index++) {
      final at = offset(rva + index * stride, stride);
      if (bytes.sublist(at, at + stride).every((byte) => byte == 0)) {
        terminated = true;
        break;
      }
      if (directory == 13 && dword(at) != 1) {
        _fail('Unsupported absolute delay-import address.');
      }
      imports.add(name(dword(at + nameOffset)));
    }
    if (!terminated) _fail('Unterminated DLL import directory.');
  }
  return (machine: machine, imports: imports.toList()..sort());
}

const _systemDlls = {
  'advapi32.dll',
  'avrt.dll',
  'bcrypt.dll',
  'bcryptprimitives.dll',
  'cfgmgr32.dll',
  'combase.dll',
  'comctl32.dll',
  'comdlg32.dll',
  'crypt32.dll',
  'd3d11.dll',
  'd3d12.dll',
  'dcomp.dll',
  'dbghelp.dll',
  'dwmapi.dll',
  'dwrite.dll',
  'dxgi.dll',
  'gdi32.dll',
  'hid.dll',
  'imm32.dll',
  'iphlpapi.dll',
  'kernel32.dll',
  'ksuser.dll',
  'mf.dll',
  'mfplat.dll',
  'mfreadwrite.dll',
  'mfuuid.dll',
  'msacm32.dll',
  'msvcrt.dll',
  'ncrypt.dll',
  'netapi32.dll',
  'normaliz.dll',
  'ntdll.dll',
  'ole32.dll',
  'oleacc.dll',
  'oleaut32.dll',
  'opengl32.dll',
  'powrprof.dll',
  'propsys.dll',
  'psapi.dll',
  'rpcrt4.dll',
  'secur32.dll',
  'setupapi.dll',
  'shell32.dll',
  'shlwapi.dll',
  'ucrtbase.dll',
  'uiautomationcore.dll',
  'urlmon.dll',
  'user32.dll',
  'userenv.dll',
  'usp10.dll',
  'uxtheme.dll',
  'version.dll',
  'windowscodecs.dll',
  'winhttp.dll',
  'wininet.dll',
  'winmm.dll',
  'winspool.drv',
  'wintrust.dll',
  'ws2_32.dll',
  'wtsapi32.dll',
  'wldap32.dll',
};

/// Flutter uses Dart's ELF AOT loader on Windows as well as Linux. app.so is
/// not a PE DLL and its CPU identifiers belong to the ELF namespace.
int inspectWindowsAot(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  void bounds(int at, int size) {
    if (at < 0 || size < 0 || at > bytes.length || size > bytes.length - at) {
      _fail('Truncated Flutter AOT snapshot.');
    }
  }

  bounds(0, 64);
  int word(int at) => data.getUint16(at, Endian.little);
  int dword(int at) => data.getUint32(at, Endian.little);
  int qword(int at) => data.getUint64(at, Endian.little);
  if (bytes[0] != 0x7f ||
      bytes[1] != 0x45 ||
      bytes[2] != 0x4c ||
      bytes[3] != 0x46 ||
      bytes[4] != 2 ||
      bytes[5] != 1 ||
      bytes[6] != 1 ||
      word(16) != 3 ||
      dword(20) != 1 ||
      word(52) != 64 ||
      word(54) != 56) {
    _fail('Expected a little-endian ELF64 Flutter AOT snapshot.');
  }
  final machine = word(18), count = word(56), table = qword(32);
  if (!{62, 183}.contains(machine) || count < 1 || count > 128 || table < 64) {
    _fail('Invalid Flutter AOT architecture or program headers.');
  }
  bounds(table, count * 56);
  var executable = false;
  for (var i = 0; i < count; ++i) {
    final at = table + i * 56;
    final type = dword(at), flags = dword(at + 4);
    final offset = qword(at + 8),
        fileSize = qword(at + 32),
        memorySize = qword(at + 40);
    bounds(offset, fileSize);
    if (type == 1) {
      if (memorySize < fileSize) _fail('Invalid Flutter AOT load segment.');
      executable |= fileSize > 0 && flags & 1 != 0;
    }
  }
  if (!executable) _fail('Flutter AOT snapshot has no executable segment.');
  return machine;
}

Future<Map<String, Object>> auditWindowsBundle(
  Directory bundle,
  String architecture,
  Map<String, dynamic> lock, {
  required Directory repositoryRoot,
}) async {
  final machine = switch (architecture) {
    'x86_64' => 0x8664,
    'arm64' => 0xaa64,
    _ => _fail('Choose x86_64 or arm64.'),
  };
  final triple = architecture == 'arm64'
      ? 'aarch64-pc-windows-msvc'
      : 'x86_64-pc-windows-msvc';
  final expected = (lock['files'] as Map)['$triple/bloat_core.dll'];
  if (expected is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(expected)) {
    _fail('The native lock has no reference for this CPU.');
  }
  final files = <String, Map<String, Object>>{};
  final libraries = <String>{};
  final images = <String, List<String>>{};
  await for (final entity in bundle.list(recursive: true, followLinks: false)) {
    if (entity is Link) _fail('Bundle links are not permitted.');
    if (entity is! File) continue;
    final relative = p
        .split(p.relative(entity.path, from: bundle.path))
        .join('/');
    validateWindowsBundlePath(relative);
    final lower = relative.toLowerCase();
    if (files.keys.any((name) => name.toLowerCase() == lower)) {
      _fail('Case-colliding bundle paths.');
    }
    if (lower.endsWith('.pdb') ||
        lower.endsWith('.ilk') ||
        lower.endsWith('.lib') ||
        lower.endsWith('.exp')) {
      _fail('Remove development artifacts from the release bundle.');
    }
    final bytes = await entity.readAsBytes();
    final digest = sha256.convert(bytes).toString();
    files[relative] = {'size': bytes.length, 'sha256': digest};
    if (lower == 'data/app.so') {
      if (inspectWindowsAot(bytes) != (architecture == 'arm64' ? 183 : 62)) {
        _fail('Mixed architecture in the Flutter AOT snapshot.');
      }
      if (containsFixtureEntrypoint(bytes)) {
        _fail('A fixture entry point is present in the Windows release.');
      }
    } else if (lower.endsWith('.dll') || lower.endsWith('.exe')) {
      final image = inspectWindowsImage(bytes);
      if (image.machine != machine) _fail('Mixed architecture in $relative.');
      images[relative] = image.imports;
      // Loader dependencies must be beside the executable, not hidden in data/.
      if (!relative.contains('/')) libraries.add(p.basename(lower));
      if (p.basename(lower) == 'bloat_core.dll' && digest != expected) {
        _fail('Matrix DLL differs from dnix.lock.');
      }
    } else if (lower.endsWith('.so')) {
      _fail('Unexpected shared object in the Windows bundle.');
    }
  }
  for (final required in [
    'bloat.exe',
    'flutter_windows.dll',
    'bloat_core.dll',
    'data/app.so',
    'data/icudtl.dat',
  ]) {
    if (!files.containsKey(required)) {
      _fail('Incomplete release bundle: missing $required.');
    }
  }
  if (!files.keys.any((name) => name.startsWith('data/flutter_assets/'))) {
    _fail('Flutter assets are missing.');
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
  for (final imports in images.values) {
    for (final name in imports) {
      if (!libraries.contains(name) &&
          !_systemDlls.contains(name) &&
          !name.startsWith('api-ms-win-') &&
          !name.startsWith('ext-ms-win-')) {
        _fail('Unbundled DLL dependency: $name.');
      }
    }
  }
  return {
    'architecture': architecture,
    'native_release': lock['release'] as String,
    'files': files,
    'imports': images,
    'native_license_assets': licenses,
    'fixture_entrypoints_absent': true,
    'runtime_executed': false,
    'authenticode_verified': false,
  };
}

/// Packages only audited bytes; the receipt covers the payload and installer.
/// [lock] is supplied by the CLI from the checked-in dnix.lock without overrides.
Future<Map<String, Object>> createWindowsPackage({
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
  final report = await auditWindowsBundle(
    bundle,
    architecture,
    lock,
    repositoryRoot: repositoryRoot,
  );
  final files = Map<String, Object>.from(report['files'] as Map);
  const scripts = ['install.ps1', 'uninstall.ps1', 'install_lib.ps1'];
  for (final name in files.keys) {
    if ({...scripts, 'bloat-install.json'}.contains(name.toLowerCase())) {
      _fail('Release bundle contains a reserved installer path.');
    }
  }
  final archive = Archive();
  // Reproducible archives: fixed timestamps and sorted entries. Each entry
  // otherwise records the time it was added.
  void add(String name, List<int> bytes) => archive.addFile(
    ArchiveFile('Bloat/$name', bytes.length, bytes)..lastModTime = 0,
  );
  final entries = files.keys.toList()..sort();
  for (final relative in entries) {
    final bytes = await File(p.join(bundle.path, relative)).readAsBytes();
    if (sha256.convert(bytes).toString() !=
        (files[relative] as Map)['sha256']) {
      _fail('Bundle changed during packaging.');
    }
    add(relative, bytes);
  }
  for (final script in scripts) {
    final bytes = await File(p.join(installer.path, script)).readAsBytes();
    add(script, bytes);
    files[script] = {
      'size': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    };
  }
  final receipt = utf8.encode(
    '${const JsonEncoder.withIndent('  ').convert({'installer': 'bloat-windows-v1', 'schema': 1, 'architecture': architecture, 'native_release': report['native_release'], 'files': files})}\n',
  );
  add('bloat-install.json', receipt);
  // ZIP cannot store a date before 1980; the encoder writes this one for
  // every entry in place of the local time.
  final zip = Uint8List.fromList(
    ZipEncoder().encode(archive, modified: DateTime.utc(1980)),
  );
  final result = {
    ...report,
    'files': files,
    'installation_manifest_sha256': sha256.convert(receipt).toString(),
    'archive_sha256': sha256.convert(zip).toString(),
  };
  await output.create(recursive: true);
  await File('${output.path}/bloat-windows-$architecture.zip')
      .writeAsBytes(zip, flush: true);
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
    await createWindowsPackage(
      bundle: bundle,
      architecture: args['arch'] as String,
      lock: lock,
      repositoryRoot: root,
      installer: Directory('${root.path}/tool/windows'),
      output: output,
    );
    stdout.writeln(
      'Created local Windows ${args['arch']} candidate and audit manifest. Not signed, installed, executed or uploaded.',
    );
  } catch (error) {
    stderr.writeln(
      error is WindowsPackageFailure
          ? error.message
          : 'Windows packaging failed. Check arguments and file access.\n${parser.usage}',
    );
    exitCode = 1;
  }
}
