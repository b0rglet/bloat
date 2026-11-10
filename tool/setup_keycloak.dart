/// Integrity-locked distribution of the real optional Java identity provider.
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

import 'lib/tool_runtime.dart';

const keycloakVersion = '26.8.1';
const keycloakSha256 =
    '4e2740b181faa2ea623a1c2ecf00855935311e546046e2f857615a47ed24cbe8';
Future<String> _digest(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

const _completion = '.bloat-install-complete';
const _receipt = '$keycloakVersion\n$keycloakSha256\n';
const _stagePrefix = '.keycloak-$keycloakVersion-install-';

Future<bool> _usableDistribution(Directory target) async {
  if (await FileSystemEntity.type(target.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return false;
  }
  for (final name in ['bin/kc.sh', 'lib/quarkus-run.jar', 'version.txt']) {
    final file = File('${target.path}/$name');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() == 0) {
      return false;
    }
  }
  if (!Platform.isWindows &&
      (await File('${target.path}/bin/kc.sh').stat()).mode & 0x40 == 0) {
    return false;
  }
  try {
    return utf8
            .decode(await File('${target.path}/version.txt').readAsBytes())
            .trim() ==
        'Keycloak - Version $keycloakVersion';
  } on FormatException {
    return false;
  }
}

Future<bool> _installed(Directory target) async {
  final marker = File('${target.path}/$_completion');
  if (!await _usableDistribution(target) ||
      await FileSystemEntity.type(marker.path, followLinks: false) !=
          FileSystemEntityType.file) {
    return false;
  }
  try {
    return utf8.decode(await marker.readAsBytes()) == _receipt;
  } on FormatException {
    return false;
  }
}

Future<void> _removePath(String location) async {
  switch (await FileSystemEntity.type(location, followLinks: false)) {
    case FileSystemEntityType.directory:
      await Directory(location).delete(recursive: true);
    case FileSystemEntityType.link:
      await Link(location).delete();
    case FileSystemEntityType.notFound:
      break;
    default:
      await File(location).delete();
  }
}

/// Publish already verified, decoded distribution files. The installer owns
/// the installation lock; archive verification always happens before this step.
Future<Directory> publishKeycloakFiles(Archive files, Directory target) async {
  if (await _installed(target)) return target;
  final staging = await target.parent.createTemp(_stagePrefix);
  final staged = Directory('${staging.path}/keycloak-$keycloakVersion');
  try {
    for (final entry in files) {
      final destination = path.normalize(path.join(staging.path, entry.name));
      if (entry.isSymbolicLink ||
          !(path.isWithin(staged.path, destination) ||
              (!entry.isFile && path.equals(staged.path, destination)))) {
        throw const ToolFailure(
          'Unexpected path in verified identity-provider archive.',
        );
      }
      if (entry.isFile) {
        final file = File(destination);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.content as List<int>, flush: true);
        if (!Platform.isWindows) {
          PosixTools.instance.chmod(file.path, entry.mode & 0x1ff);
        }
      } else {
        await Directory(destination).create(recursive: true);
      }
    }
    if (!await _usableDistribution(staged)) {
      throw const ToolFailure('Identity-provider extraction is incomplete.');
    }
    // This receipt is absent from every interrupted extraction. Do not touch
    // an older incomplete tree until the replacement has fully finished.
    await writePrivate(File('${staged.path}/$_completion'), _receipt);
    await _removePath(target.path);
    return await staged.rename(target.path);
  } finally {
    await staging.delete(recursive: true);
  }
}

Future<Directory> installKeycloak() async {
  final cache = await privateDirectory(
    Directory('${repoRoot.path}/.tools/oidc-provider'),
  );
  return withFileLock(
    File('${cache.path}/keycloak-$keycloakVersion.install.lock'),
    () => _installKeycloak(cache),
  );
}

Future<Directory> _installKeycloak(Directory cache) async {
  // A killed installer can leave only its private staging tree behind.
  // The lock excludes another installer while these known stages are removed.
  await for (final entry in cache.list(followLinks: false)) {
    if (path.basename(entry.path).startsWith(_stagePrefix)) {
      await _removePath(entry.path);
    }
  }
  final target = Directory('${cache.path}/keycloak-$keycloakVersion');
  final archive = File('${target.path}.tar.gz'),
      temporary = File('${target.path}.tar.download');
  if (await temporary.exists() && await _digest(temporary) == keycloakSha256) {
    await temporary.rename(archive.path);
  }
  if (!await archive.exists() || await _digest(archive) != keycloakSha256) {
    final client = HttpClient();
    try {
      final request = await client.getUrl(
        Uri.parse(
          'https://repo.maven.apache.org/maven2/org/keycloak/keycloak-quarkus-dist/$keycloakVersion/keycloak-quarkus-dist-$keycloakVersion.tar.gz',
        ),
      );
      request.followRedirects = false;
      final response = await request.close().timeout(
        const Duration(seconds: 60),
      );
      if (response.statusCode != 200) {
        throw const ToolFailure('Identity-provider archive download failed.');
      }
      final out = temporary.openWrite();
      await out.addStream(response);
      await out.close();
    } finally {
      client.close(force: true);
    }
    if (await _digest(temporary) != keycloakSha256) {
      await temporary.delete();
      throw const ToolFailure('Identity-provider archive hash mismatch.');
    }
    await temporary.rename(archive.path);
  }
  if (await _installed(target)) return target;
  final files = TarDecoder().decodeBytes(
    GZipDecoder().decodeBytes(await archive.readAsBytes()),
  );
  return publishKeycloakFiles(files, target);
}

Future<void> main() => toolMain(() async {
  stdout.writeln((await installKeycloak()).path);
});
