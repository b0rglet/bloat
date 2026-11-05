/// Independent, real Go homeserver, confined to loopback and private storage.
library;

import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import 'matrix_fixture.dart';
import 'setup_dendrite.dart';

class LocalDendriteServer extends LocalMatrixServer {
  LocalDendriteServer._(
    super.directory,
    super.name,
    super.port,
    super.configurationFile,
  ) : super.protected();
  static Future<LocalDendriteServer> create(
    Directory directory, {
    int port = 0,
    String name = 'bloat.local',
  }) async {
    final base = await LocalMatrixServer.create(
      directory,
      port: port,
      name: name,
    );
    return LocalDendriteServer._(
      base.directory,
      base.name,
      base.port,
      base.configurationFile,
    );
  }

  late int _backendPort;
  int? _ownedPid;
  @override
  Future<List<String>> prepareCommand() async {
    final binaries = await dendriteBinaries();
    _backendPort = await freePort();
    _ownedPid = null;
    final generated = await Process.run('${binaries.path}/generate-config', [
      '-server',
      name,
      '-dir',
      directory.path,
    ]);
    if (generated.exitCode != 0) {
      throw StateError(
        'Could not generate the private Dendrite configuration.',
      );
    }
    final config = jsonDecode(
      jsonEncode(loadYaml(generated.stdout as String)),
    ) as Map<String, dynamic>;
    (config['global'] as Map<String, dynamic>).addAll({
      'server_name': name,
      'private_key': '${directory.path}/signing.pem',
      'disable_federation': true,
      'trusted_third_party_id_servers': <String>[],
      'well_known_client_name': '$url/',
    });
    for (final key in ['report_stats', 'metrics', 'sentry']) {
      config['global'][key]['enabled'] = false;
    }
    config['global']['jetstream']['in_memory'] = true;
    config['federation_api']['key_perspectives'] = <dynamic>[];
    (config['client_api'] as Map<String, dynamic>).addAll({
      'registration_disabled': false,
      'guests_disabled': true,
      'registration_shared_secret': '',
    });
    config['client_api']['rate_limiting']['enabled'] = false;
    config['user_api']['bcrypt_cost'] = 4;
    config['tracing']['enabled'] = false;
    config['logging'] = [
      {'type': 'std', 'level': 'warn'},
    ];
    await fixturePrivateFile(
      File('${directory.path}/dendrite.yaml'),
      jsonEncode(config),
    );
    if (!await File('${directory.path}/signing.pem').exists()) {
      final keys = await Process.run('${binaries.path}/generate-keys', [
        '-private-key',
        '${directory.path}/signing.pem',
      ]);
      if (keys.exitCode != 0) {
        throw StateError(
          'Could not create the disposable federation signing key.',
        );
      }
    }
    return [
      '${binaries.path}/dendrite',
      '-config',
      '${directory.path}/dendrite.yaml',
      '-http-bind-address',
      '127.0.0.1:$_backendPort',
      '-https-bind-address',
      '127.0.0.1:0',
      '-really-enable-open-registration',
    ];
  }

  Future<bool> _ownsEndpoint() async {
    final child = process;
    if (child == null || lastExitCode != null) return false;
    if (_ownedPid == child.pid) return true;
    if (Platform.isLinux) {
      final sockets = <String>{};
      try {
        await for (final entry in Directory('/proc/${child.pid}/fd').list()) {
          try {
            final target = await Link(entry.path).target();
            final match = RegExp(r'^socket:\[(\d+)\]$').firstMatch(target);
            if (match != null) sockets.add(match.group(1)!);
          } on FileSystemException {
            /* A file descriptor can close concurrently. */
          }
        }
        for (final file in ['tcp', 'tcp6']) {
          for (final line in await File('/proc/net/$file').readAsLines()) {
            final fields = line.trim().split(RegExp(r'\s+'));
            if (fields.length > 9 &&
                fields[3] == '0A' &&
                int.tryParse(fields[1].split(':').last, radix: 16) ==
                    _backendPort &&
                sockets.contains(fields[9])) {
              _ownedPid = child.pid;
              return true;
            }
          }
        }
      } on FileSystemException {
        return false;
      }
      return false;
    }
    final result = await Process.run('lsof', [
      '-n',
      '-a',
      '-p',
      '${child.pid}',
      '-iTCP:$_backendPort',
      '-sTCP:LISTEN',
      '-Fn',
    ]);
    final owns =
        result.exitCode == 0 &&
        (result.stdout as String).split('\n').contains('p${child.pid}');
    if (owns) _ownedPid = child.pid;
    return owns;
  }

  @override
  Future<HttpClient> backendClient() async {
    if (!await _ownsEndpoint()) {
      throw const SocketException(
        'The owned independent backend is not listening yet.',
      );
    }
    final client = HttpClient()..autoUncompress = false;
    client.findProxy = (_) => 'DIRECT';
    return ownBackendClient(client);
  }

  @override
  Uri backendTarget(Uri requested) =>
      Uri.parse('http://127.0.0.1:$_backendPort').resolve(requested.toString());
}
