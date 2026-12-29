// Audit and package an existing Windows Release bundle as a ZIP and an NSIS
// setup. Never downloads native code, builds with an unverified lock, signs,
// installs, executes or uploads anything. NSIS comes only from the pinned Nix
// package (see lib/nsis.dart).
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'lib/native_license_artifacts.dart';
import 'lib/fixture_entrypoints.dart';
import 'lib/nsis.dart';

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

/// Bounds-checked PE32+ headers, usable on every build host.
class _PeImage {
  _PeImage(this.bytes) : data = ByteData.sublistView(bytes) {
    if (word(0) != 0x5a4d) _fail('Expected a Windows executable image.');
    final pe = dword(0x3c);
    if (pe < 0x40 || dword(pe) != 0x4550) {
      _fail('Invalid Windows image signature.');
    }
    machine = word(pe + 4);
    sections = word(pe + 6);
    optional = pe + 24;
    size = word(pe + 20);
    if (size < 112 ||
        word(optional) != 0x20b ||
        sections < 1 ||
        sections > 96) {
      _fail('Expected a bounded PE32+ image.');
    }
    bounds(optional, size + sections * 40);
    directoryCount = dword(optional + 108);
    if (directoryCount > 16 || 112 + directoryCount * 8 > size) {
      _fail('Invalid PE data directories.');
    }
  }

  final Uint8List bytes;
  final ByteData data;
  late final int machine, sections, optional, size, directoryCount;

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

  /// The RVA and length of data directory [index], or null when it is unused.
  ({int rva, int length})? directory(int index) {
    if (index >= directoryCount) return null;
    final rva = dword(optional + 112 + index * 8);
    final length = dword(optional + 116 + index * 8);
    return rva == 0 && length == 0 ? null : (rva: rva, length: length);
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
}

/// Bounds-checked PE32+ loader metadata, usable on every build host.
({int machine, List<String> imports}) inspectWindowsImage(Uint8List bytes) {
  final image = _PeImage(bytes);
  String name(int rva) {
    final out = <int>[];
    for (var i = 0; i < 256; i++) {
      final byte = bytes[image.offset(rva + i, 1)];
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
    final entry = image.directory(directory);
    if (entry == null) continue;
    final (:rva, :length) = entry;
    if (rva == 0 || length < stride || length > 1024 * 1024) {
      _fail('Invalid DLL import directory.');
    }
    var terminated = false;
    for (var index = 0; (index + 1) * stride <= length; index++) {
      final at = image.offset(rva + index * stride, stride);
      if (bytes.sublist(at, at + stride).every((byte) => byte == 0)) {
        terminated = true;
        break;
      }
      if (directory == 13 && image.dword(at) != 1) {
        _fail('Unsupported absolute delay-import address.');
      }
      imports.add(name(image.dword(at + nameOffset)));
    }
    if (!terminated) _fail('Unterminated DLL import directory.');
  }
  return (machine: image.machine, imports: imports.toList()..sort());
}

/// Numeric product version (a.b.c.d) from the image's VERSIONINFO resource.
String windowsImageVersion(Uint8List bytes) {
  const invalid = 'bloat.exe has no valid version resource.';
  final image = _PeImage(bytes);
  final resources = image.directory(2);
  if (resources == null || resources.length < 16) _fail(invalid);
  // Resource directories are type, name and language levels. Bloat's version
  // resource has one name and one language; anything else is ambiguous.
  int child(int directory, {int? id, required bool subdirectory}) {
    final header = image.offset(resources.rva + directory, 16);
    final count = image.word(header + 12) + image.word(header + 14);
    if (count < 1 || count > 256) _fail(invalid);
    final entries = image.offset(resources.rva + directory + 16, count * 8);
    final matches = [
      for (var i = 0; i < count; i++)
        if (id == null || image.dword(entries + i * 8) == id)
          image.dword(entries + i * 8 + 4),
    ];
    if (matches.length != 1 ||
        (matches.single & 0x80000000 != 0) != subdirectory) {
      _fail(invalid);
    }
    return matches.single & 0x7fffffff;
  }

  final names = child(0, id: 16, subdirectory: true); // RT_VERSION
  final languages = child(names, subdirectory: true);
  final data = image.offset(
    resources.rva + child(languages, subdirectory: false),
    16,
  );
  final length = image.dword(data + 4);
  if (length < 92) _fail(invalid);
  // VS_VERSIONINFO: three words, the UTF-16 key, then VS_FIXEDFILEINFO at
  // the next 32-bit boundary.
  final info = image.offset(image.dword(data), length);
  const key = 'VS_VERSION_INFO\u0000';
  for (var i = 0; i < key.length; i++) {
    if (image.word(info + 6 + i * 2) != key.codeUnitAt(i)) _fail(invalid);
  }
  final fixed = info + 40;
  if (image.word(info + 2) < 52 || image.dword(fixed) != 0xfeef04bd) {
    _fail(invalid);
  }
  final high = image.dword(fixed + 16), low = image.dword(fixed + 20);
  return [high >> 16, high & 0xffff, low >> 16, low & 0xffff].join('.');
}

/// Windows' four-part numeric form of a `major.minor.patch+build` app version.
String windowsFileVersion(String version) {
  final match = RegExp(r'^(\d{1,5})\.(\d{1,5})\.(\d{1,5})(?:\+(\d{1,5}))?$')
      .firstMatch(version);
  final parts = [
    for (var group = 1; group <= 4; group++)
      int.parse(match?.group(group) ?? '0'),
  ];
  if (match == null || parts.any((part) => part > 65535)) {
    _fail(
      'Windows packages need a numeric major.minor.patch+build app version.',
    );
  }
  return parts.join('.');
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

/// Absolute Windows `file:` URIs recorded in a Flutter AOT snapshot that do
/// not start at the root of a drive mapped to the checkout. The snapshot keeps
/// the absolute path of the generated plugin registrant
/// (flutter/flutter#140558). A release built through a drive letter mapped to
/// the checkout records `file:///Z:/apps/bloat/...`; one built from the
/// checkout's own path records that path, usually with the Windows user name.
List<String> windowsAotCheckoutPaths(List<int> bytes) {
  final text = latin1.decode(bytes);
  return {
    for (final match in RegExp(
      r'file:///[A-Za-z]:/[\x21-\x7e]*',
    ).allMatches(text))
      if (!RegExp(r'^file:///[A-Za-z]:/apps/bloat/').hasMatch(match[0]!))
        match[0]!,
  }.toList()..sort();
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
      final leaked = windowsAotCheckoutPaths(bytes);
      if (leaked.isNotEmpty) {
        _fail(
          'The Flutter AOT snapshot records the build path ${leaked.first}. '
          'Build the release with build_windows_release.sh or '
          'tool/validate_windows.dart, which build through a drive letter '
          'mapped to the checkout.',
        );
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

const _installerScripts = ['install.ps1', 'uninstall.ps1', 'install_lib.ps1'];

/// The NSIS release that THIRD_PARTY_NOTICES.txt and docs/releases.md name.
const pinnedNsisVersion = 'v3.12';
const _uninstaller = 'uninstall.exe';
const _receipt = 'bloat-install.json';

String _nsisText(String value) => value.replaceAll(r'$', r'$$');

/// NSIS commands that extract staged `payload/<index>` files to the audited
/// relative [names] beneath the setup's private candidate directory. Staged
/// files have neutral names because NSIS cannot escape `$` in source paths.
String nsisPayload(List<String> names) {
  final lines = [
    '; Generated by tool/package_windows.dart from audited candidate bytes.',
  ];
  String? current;
  for (final (index, name) in names.indexed) {
    validateWindowsBundlePath(name);
    final parts = name.split('/').map(_nsisText).toList();
    final directory = [
      r'$PLUGINSDIR\candidate\Bloat',
      ...parts.take(parts.length - 1),
    ].join(r'\');
    if (directory != current) {
      lines.add('SetOutPath "$directory"');
      current = directory;
    }
    lines.add('File "/oname=$directory\\${parts.last}" "payload/$index"');
  }
  return '${lines.join('\n')}\n';
}

/// Reads an NSIS output, which is always a 32-bit x86 Windows executable.
Future<Uint8List> _nsisImage(File file) async {
  if (!await file.exists()) {
    _fail('NSIS did not produce ${p.basename(file.path)}.');
  }
  final bytes = await file.readAsBytes();
  final data = ByteData.sublistView(bytes);
  final pe = bytes.length < 0x40 ? 0 : data.getUint32(0x3c, Endian.little);
  if (bytes.length < 0x40 ||
      data.getUint16(0, Endian.little) != 0x5a4d ||
      pe < 0x40 ||
      pe > bytes.length - 6 ||
      data.getUint32(pe, Endian.little) != 0x4550 ||
      data.getUint16(pe + 4, Endian.little) != 0x014c) {
    _fail('NSIS produced an unexpected ${p.basename(file.path)}.');
  }
  return bytes;
}

/// Packages only audited bytes as a ZIP candidate and an NSIS setup. Both
/// carry one receipt covering the payload, installer scripts and uninstaller,
/// so either installs the same files through the same transaction.
/// [lock] is supplied by the CLI from the checked-in dnix.lock without overrides.
/// [version] is the app version from apps/bloat/pubspec.yaml; bloat.exe must
/// carry the same numeric version.
Future<Map<String, Object>> createWindowsPackage({
  required Directory bundle,
  required String architecture,
  required String version,
  required Map<String, dynamic> lock,
  required Directory repositoryRoot,
  required Directory installer,
  required WindowsInstallerCompiler compiler,
  required Directory output,
}) async {
  if (await output.exists() ||
      p.isWithin(bundle.absolute.path, output.absolute.path) ||
      p.equals(bundle.absolute.path, output.absolute.path)) {
    _fail('Choose a new output directory outside the bundle.');
  }
  final fileVersion = windowsFileVersion(version);
  final report = await auditWindowsBundle(
    bundle,
    architecture,
    lock,
    repositoryRoot: repositoryRoot,
  );
  final files = Map<String, Object>.from(report['files'] as Map);
  for (final name in files.keys) {
    if ({
      ..._installerScripts,
      _uninstaller,
      _receipt,
    }.contains(name.toLowerCase())) {
      _fail('Release bundle contains a reserved installer path.');
    }
  }
  final payload = <String, Uint8List>{};
  for (final relative in files.keys.toList()..sort()) {
    final bytes = await File(p.join(bundle.path, relative)).readAsBytes();
    if (sha256.convert(bytes).toString() !=
        (files[relative] as Map)['sha256']) {
      _fail('Bundle changed during packaging.');
    }
    payload[relative] = bytes;
  }
  final executableVersion = windowsImageVersion(payload['bloat.exe']!);
  if (executableVersion != fileVersion) {
    _fail(
      'bloat.exe has version $executableVersion, but apps/bloat/pubspec.yaml '
      'has $version. Rebuild the Release bundle.',
    );
  }
  for (final script in _installerScripts) {
    payload[script] = await File(p.join(installer.path, script)).readAsBytes();
  }
  final script = await File(p.join(installer.path, 'bloat.nsi')).readAsBytes();
  final icon = await File(
    p.join(
      repositoryRoot.path,
      'apps/bloat/windows/runner/resources/app_icon.ico',
    ),
  ).readAsBytes();
  final defines = {
    'BLOAT_ARCH': architecture,
    'BLOAT_VERSION': version,
    'BLOAT_FILE_VERSION': fileVersion,
  };
  final stage = await Directory.systemTemp.createTemp('bloat-nsis-');
  final Uint8List receipt, zip, setup;
  final Map<String, Object> nsis;
  try {
    await File(p.join(stage.path, 'bloat.nsi')).writeAsBytes(script);
    await File(p.join(stage.path, 'app_icon.ico')).writeAsBytes(icon);
    await File(p.join(stage.path, 'payload.nsh')).writeAsString('');
    // The uninstaller is compiled first so its exact bytes are an ordinary
    // receipt entry. Its installer stage output is discarded.
    nsis = await compiler.compile(stage, {
      ...defines,
      'BLOAT_STAGE': 'uninstaller',
    });
    // flake.lock pins NSIS only through its nixpkgs revision. A lock update
    // must not silently change the stubs shipped in setup.exe and
    // uninstall.exe, or leave THIRD_PARTY_NOTICES.txt naming another release.
    if (nsis['version'] != pinnedNsisVersion) {
      _fail(
        'Nix provided NSIS ${nsis['version']}, not the pinned $pinnedNsisVersion. '
        'Update pinnedNsisVersion, THIRD_PARTY_NOTICES.txt and docs/releases.md '
        'together.',
      );
    }
    payload[_uninstaller] = await _nsisImage(
      File(p.join(stage.path, _uninstaller)),
    );
    for (final name in [..._installerScripts, _uninstaller]) {
      files[name] = {
        'size': payload[name]!.length,
        'sha256': sha256.convert(payload[name]!).toString(),
      };
    }
    receipt = utf8.encode(
      // Files in sorted order, independent of how the volume lists them.
      '${const JsonEncoder.withIndent('  ').convert({
        'installer': 'bloat-windows-v1',
        'schema': 1,
        'architecture': architecture,
        'native_release': report['native_release'],
        'files': {for (final name in files.keys.toList()..sort()) name: files[name]},
      })}\n',
    );
    payload[_receipt] = receipt;
    final names = payload.keys.toList()..sort();
    // Reproducible archives: fixed timestamps and sorted entries. Each entry
    // otherwise records the time it was added.
    final archive = Archive();
    for (final name in names) {
      final bytes = payload[name]!;
      archive.addFile(
        ArchiveFile('Bloat/$name', bytes.length, bytes)..lastModTime = 0,
      );
    }
    // ZIP cannot store a date before 1980; the encoder writes this one for
    // every entry in place of the local time.
    zip = Uint8List.fromList(
      ZipEncoder().encode(archive, modified: DateTime.utc(1980)),
    );
    final staged = await Directory(p.join(stage.path, 'payload')).create();
    for (final (index, name) in names.indexed) {
      await File(p.join(staged.path, '$index')).writeAsBytes(payload[name]!);
    }
    await File(p.join(stage.path, 'payload.nsh'))
        .writeAsString(nsisPayload(names));
    final identity = await compiler.compile(stage, {
      ...defines,
      'BLOAT_STAGE': 'installer',
    });
    if (jsonEncode(identity) != jsonEncode(nsis)) {
      _fail('The NSIS compiler changed during packaging.');
    }
    setup = await _nsisImage(File(p.join(stage.path, 'installer-stage.exe')));
  } on NsisFailure catch (error) {
    _fail(error.message);
  } finally {
    await stage.delete(recursive: true);
  }
  final setupName = 'bloat-windows-$architecture-setup.exe';
  final result = {
    ...report,
    'version': version,
    'files': files,
    'installation_manifest_sha256': sha256.convert(receipt).toString(),
    'archive_sha256': sha256.convert(zip).toString(),
    'installer': {
      'file': setupName,
      'size': setup.length,
      'sha256': sha256.convert(setup).toString(),
      'script_sha256': sha256.convert(script).toString(),
      'nsis': nsis,
    },
  };
  await output.create(recursive: true);
  await File('${output.path}/bloat-windows-$architecture.zip')
      .writeAsBytes(zip, flush: true);
  await File('${output.path}/$setupName').writeAsBytes(setup, flush: true);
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
    ..addOption('output', mandatory: true)
    ..addOption(
      'wsl-distribution',
      help:
          'WSL2 distribution with Nix for the NSIS build on Windows. Defaults '
          'to the bloat_matrix wsl_distribution hook setting.',
    );
  try {
    final args = parser.parse(arguments);
    final root = Directory.fromUri(Platform.script.resolve('../'));
    final bundle = Directory(args['bundle'] as String).absolute;
    final output = Directory(args['output'] as String).absolute;
    final lock = jsonDecode(
      await File('${root.path}/packages/bloat_matrix/dnix.lock').readAsString(),
    ) as Map<String, dynamic>;
    final version = (loadYaml(
      await File('${root.path}/apps/bloat/pubspec.yaml').readAsString(),
    ) as Map)['version'];
    if (version is! String) _fail('apps/bloat/pubspec.yaml has no version.');
    final flakeLock = jsonDecode(
      await File('${root.path}/packages/bloat_matrix/flake.lock')
          .readAsString(),
    ) as Map<String, dynamic>;
    final compiler = PinnedNsisCompiler(
      nixpkgs: pinnedNixpkgs(flakeLock),
      wslDistribution:
          args['wsl-distribution'] as String? ?? workspaceWslDistribution(root),
    );
    await createWindowsPackage(
      bundle: bundle,
      architecture: args['arch'] as String,
      version: version,
      lock: lock,
      repositoryRoot: root,
      installer: Directory('${root.path}/tool/windows'),
      compiler: compiler,
      output: output,
    );
    stdout.writeln(
      'Created local Windows ${args['arch']} ZIP and NSIS setup candidates '
      'with an audit manifest. Not signed, installed, executed or uploaded.',
    );
  } catch (error) {
    stderr.writeln(switch (error) {
      WindowsPackageFailure(:final message) ||
      NsisFailure(:final message) => message,
      _ =>
        'Windows packaging failed. Check arguments and file access.\n${parser.usage}',
    });
    exitCode = 1;
  }
}
