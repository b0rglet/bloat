/// Integrity-locked distribution of the real optional Java identity provider.
library;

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
Future<Directory> installKeycloak() async {
  final cache = await privateDirectory(
    Directory('${repoRoot.path}/.tools/oidc-provider'),
  );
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
  if (!await target.exists()) {
    final files = TarDecoder().decodeBytes(
      GZipDecoder().decodeBytes(await archive.readAsBytes()),
    );
    for (final entry in files) {
      final destination = path.normalize(path.join(cache.path, entry.name));
      if (!path.isWithin(cache.path, destination) || entry.isSymbolicLink) {
        throw const ToolFailure(
          'Unexpected path in verified identity-provider archive.',
        );
      }
      if (entry.isFile) {
        final file = File(destination);
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.content as List<int>);
        if (!Platform.isWindows) {
          PosixTools.instance.chmod(file.path, entry.mode & 0x1ff);
        }
      } else {
        await Directory(destination).create(recursive: true);
      }
    }
  }
  return target;
}

Future<void> main() => toolMain(() async {
  stdout.writeln((await installKeycloak()).path);
});
