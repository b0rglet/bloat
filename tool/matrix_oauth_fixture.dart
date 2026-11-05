/// Real, disposable Rust Matrix issuer with MAS or Keycloak upstream identity.
/// All listeners are loopback-only; no operating-system trust/account is used.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:yaml/yaml.dart';

import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'oauth_browser.dart';
import 'oauth_tls_proxy.dart';
import 'setup_keycloak.dart';
import 'setup_oauth.dart';

enum FixtureIdentityProvider { mas, keycloak }

/// Discovery must expose the fresh issuer written into this child's private
/// configuration, and the owned process must still be alive after the reply.
Future<void> waitForIdentityProvider(
  Process child,
  String base,
  String discovery, {
  required String expectedIssuer,
  Duration timeout = const Duration(seconds: 120),
}) async {
  int? childExit;
  unawaited(child.exitCode.then((code) => childExit = code));
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (childExit != null) {
      throw const ToolFailure(
        'Disposable identity provider exited; inspect its private fixture log.',
      );
    }
    try {
      final data = await matrixRequest(base, discovery);
      await Future<void>.delayed(Duration.zero);
      if (childExit == null &&
          data is Map &&
          data['issuer'] == expectedIssuer) {
        return;
      }
    } on SocketException {
      // The actual owned provider has not bound its loopback port yet.
    } on HttpException {
      // The HTTP router has not finished starting.
    } on MatrixHttpException {
      // Realm import is still completing.
    } on TimeoutException {
      // Retry within the overall owned-child startup deadline.
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw const ToolFailure('Disposable identity provider did not become ready.');
}

class DelegatedAuthServer {
  DelegatedAuthServer._(this.root, this.accessTokenTtl, this.identityProvider);

  static Future<DelegatedAuthServer> create(
    Directory root, {
    bool tls = false,
    int accessTokenTtl = 5,
    FixtureIdentityProvider identityProvider = FixtureIdentityProvider.mas,
  }) async {
    await privateDirectory(root);
    final fixture = DelegatedAuthServer._(
      root,
      accessTokenTtl,
      identityProvider,
    );
    fixture.listenUrl = 'http://127.0.0.1:${await freePort()}/';
    fixture.url = fixture.listenUrl;
    if (tls) {
      fixture._tls = await OAuthTlsProxy.create(
        Directory('${root.path}/tls'),
        fixture.listenUrl,
      );
      fixture.url = fixture._tls!.url;
    }
    return fixture;
  }

  final Directory root;
  final int accessTokenTtl;
  final FixtureIdentityProvider identityProvider;
  final password = secureHex(24);
  late String listenUrl, url, clientId;
  late LocalMatrixServer server;
  SecurityContext? get sslContext => _tls?.clientContext;
  File? get ca => _tls?.ca;
  OAuthTlsProxy? _tls;
  Process? _identityProcess;
  IOSink? _identityLog;
  Future<void>? _logOutput, _logError;
  Directory? _postgres, _database;
  File? _masConfig;
  bool _serverCreated = false, _pgStarted = false, _closed = false;
  String? upstreamUrl;
  late String identityIssuer;

  Future<void> _run(
    List<String> command, {
    Map<String, String>? environment,
    Object? input,
    Duration timeout = const Duration(seconds: 45),
  }) async {
    final child = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: root.path,
      environment: environment,
    );
    final out = child.stdout.drain<void>(), err = child.stderr.drain<void>();
    if (input != null) child.stdin.write(jsonEncode(input));
    await child.stdin.close();
    final code = await child.exitCode.timeout(
      timeout,
      onTimeout: () {
        child.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    await Future.wait([out, err]);
    if (code != 0) {
      throw ToolFailure(
        'Disposable ${command.first.split('/').last} failed (exit $code).',
      );
    }
  }

  Future<void> _spawn(
    List<String> command, {
    Map<String, String>? environment,
  }) async {
    _identityLog = File('${root.path}/identity.log').openWrite();
    try {
      _identityProcess = await Process.start(
        command.first,
        command.skip(1).toList(),
        workingDirectory: root.path,
        environment: environment,
      );
    } catch (_) {
      await _identityLog!.close();
      _identityLog = null;
      rethrow;
    }
    _logOutput = _identityProcess!.stdout.forEach(_identityLog!.add);
    _logError = _identityProcess!.stderr.forEach(_identityLog!.add);
  }

  Future<void> _waitForProvider(String discovery) => waitForIdentityProvider(
    _identityProcess!,
    upstreamUrl!,
    discovery,
    expectedIssuer: identityIssuer,
  );

  Future<DelegatedAuthServer> start() async {
    try {
      final providerPort = await freePort();
      final readinessNonce = secureHex(16);
      upstreamUrl = identityProvider == FixtureIdentityProvider.mas
          ? 'http://127.0.0.1:$providerPort/'
          : 'http://127.0.0.1:$providerPort/realms/bloat_$readinessNonce';
      identityIssuer = identityProvider == FixtureIdentityProvider.mas
          ? '${upstreamUrl}issuer/$readinessNonce'
          : upstreamUrl!;
      const upstreamClient = '00000000000000000000000001';
      final shared = secureHex(32);
      server = await LocalMatrixServer.create(
        Directory('${root.path}/server'),
        name: identityProvider == FixtureIdentityProvider.mas
            ? 'bloat.oauth'
            : 'bloat.local',
        port: Uri.parse(listenUrl).port,
        extraConfig: {
          'public_baseurl': url,
          'well_known': {'client': url},
          'access_token_ttl': accessTokenTtl,
          'refresh_token_ttl': 3600,
          'ip_range_denylist': <String>[],
          'oidc_native_auth': false,
          if (identityProvider == FixtureIdentityProvider.mas)
            'mas_secret': shared,
          'identity_provider': [
            {
              'brand': identityProvider.name,
              'client_id': upstreamClient,
              'client_secret': shared,
              'issuer_url': identityIssuer,
              if (identityProvider == FixtureIdentityProvider.mas)
                'discovery_url': '$upstreamUrl.well-known/openid-configuration',
              'callback_url':
                  '${url}_matrix/client/unstable/login/sso/callback/$upstreamClient',
              'userid_claims': [
                identityProvider == FixtureIdentityProvider.mas
                    ? 'username'
                    : 'preferred_username',
              ],
              'trusted': true,
              'unique_id_fallbacks': false,
            },
          ],
        },
      );
      _serverCreated = true;
      if (identityProvider == FixtureIdentityProvider.mas) {
        await _startMas(providerPort, upstreamClient, shared);
      } else {
        await _startKeycloak(providerPort, upstreamClient, shared);
      }
      await server.start();
      final registration = await matrixRequest(
        server.url,
        '/_tuwunel/oidc/registration',
        body: {
          'client_name': 'Bloat fixture',
          'application_type': 'native',
          'token_endpoint_auth_method': 'none',
          'redirect_uris': [browserCallback],
          'grant_types': ['authorization_code', 'refresh_token'],
          'response_types': ['code'],
        },
      );
      clientId = (registration as Map)['client_id'] as String;
      return this;
    } catch (_) {
      await close();
      rethrow;
    }
  }

  Future<void> _startMas(int port, String upstreamClient, String shared) async {
    final pathsFile = File('${repoRoot.path}/.tools/oauth-tools.paths');
    final paths = await pathsFile.exists()
        ? (await pathsFile.readAsLines())
              .where((s) => s.isNotEmpty)
              .map(Directory.new)
              .toList()
        : await setupOAuth();
    final mas = paths
        .where((p) => File('${p.path}/bin/mas-cli').existsSync())
        .first;
    _postgres = paths
        .where((p) => File('${p.path}/bin/postgres').existsSync())
        .first;
    _database = Directory('${root.path}/database');
    // PostgreSQL's socket path is also bounded by sockaddr_un on macOS.
    final sockets = await Directory('/tmp').createTemp('bloat-pg-');
    _pgSockets = sockets;
    await privateDirectory(sockets);
    final pgPort = await freePort();
    await _run([
      '${_postgres!.path}/bin/initdb',
      '-D',
      _database!.path,
      '--auth=trust',
      '--no-locale',
      '-E',
      'UTF8',
    ]);
    await File('${_database!.path}/postgresql.conf').writeAsString(
      "\nlisten_addresses = ''\nunix_socket_directories = '${sockets.path}'\nport = $pgPort\n",
      mode: FileMode.append,
    );
    await _run([
      '${_postgres!.path}/bin/pg_ctl',
      '-D',
      _database!.path,
      '-l',
      '${root.path}/postgres.log',
      '-w',
      'start',
    ]);
    _pgStarted = true;
    await _run([
      '${_postgres!.path}/bin/createdb',
      '-h',
      sockets.path,
      '-p',
      '$pgPort',
      'mas',
    ]);
    final generated = loadYaml(
      await capture(['${mas.path}/bin/mas-cli', 'config', 'generate']),
    );
    final config = jsonDecode(jsonEncode(generated)) as Map<String, dynamic>;
    final share = '${mas.path}/share/matrix-authentication-service';
    (config['http'] as Map<String, dynamic>).addAll({
      'public_base': upstreamUrl,
      'issuer': identityIssuer,
      'listeners': [
        {
          'name': 'web',
          'binds': [
            {'address': '127.0.0.1:$port'},
          ],
          'resources': [
            for (final name in [
              'discovery',
              'human',
              'oauth',
              'compat',
              'graphql',
            ])
              {'name': name},
            {'name': 'assets', 'path': '$share/assets'},
          ],
        },
      ],
    });
    config['database'] = {
      'host': sockets.path,
      'port': pgPort,
      'database': 'mas',
      'username': Platform.environment['USER'],
      'ssl_mode': 'disable',
    };
    (config['matrix'] as Map<String, dynamic>).addAll({
      'kind': 'synapse',
      'homeserver': server.name,
      'endpoint': server.url,
      'secret': shared,
    });
    config['templates'] = {
      'path': '$share/templates',
      'assets_manifest': '$share/manifest.json',
      'translations_path': '$share/translations',
    };
    config['policy'] = {
      'wasm_module': '$share/policy.wasm',
      'data': {
        'client_registration': {
          'allow_missing_client_uri': true,
          'allow_insecure_uris': true,
        },
      },
    };
    config['clients'] = [
      {
        'client_id': upstreamClient,
        'client_name': 'Disposable Tuwunel',
        'application_type': 'web',
        'client_auth_method': 'client_secret_post',
        'client_secret': shared,
        'redirect_uris': [
          '${url}_matrix/client/unstable/login/sso/callback/$upstreamClient',
        ],
        'grant_types': ['authorization_code', 'refresh_token'],
        'response_types': ['code'],
      },
    ];
    config['account'] = {
      'password_registration_enabled': true,
      'password_registration_email_required': false,
    };
    _masConfig = File('${root.path}/mas.json');
    await writePrivate(_masConfig!, jsonEncode(config));
    await _spawn(
      ['${mas.path}/bin/mas-cli', 'server', '--config', _masConfig!.path],
      environment: {...Platform.environment, 'RUST_LOG': 'warn'},
    );
    await _waitForProvider('.well-known/openid-configuration');
  }

  Directory? _pgSockets;

  Future<void> _startKeycloak(
    int port,
    String upstreamClient,
    String shared,
  ) async {
    final source = await installKeycloak();
    final provider = Directory('${root.path}/keycloak');
    await _run(['/bin/cp', '-R', source.path, provider.path]);
    final java =
        Platform.environment['BLOAT_TEST_JAVA_HOME'] ??
        Platform.environment['JAVA_HOME'];
    if (java == null || java.isEmpty) {
      throw const ToolFailure(
        'Set BLOAT_TEST_JAVA_HOME to a local JDK 21 or newer.',
      );
    }
    final environment = {...Platform.environment, 'JAVA_HOME': java};
    final realm = {
      'realm': Uri.parse(identityIssuer).pathSegments.last,
      'enabled': true,
      'sslRequired': 'none',
      'clients': [
        {
          'clientId': upstreamClient,
          'enabled': true,
          'publicClient': false,
          'secret': shared,
          'redirectUris': [
            '${url}_matrix/client/unstable/login/sso/callback/$upstreamClient',
          ],
          'standardFlowEnabled': true,
          'protocol': 'openid-connect',
          'defaultClientScopes': ['profile', 'email', 'roles'],
        },
      ],
      'users': [
        {
          'username': 'alice',
          'enabled': true,
          'firstName': 'Local',
          'lastName': 'Test',
          'email': 'alice@bloat.local',
          'emailVerified': true,
          'requiredActions': <String>[],
          'credentials': [
            {'type': 'password', 'value': password, 'temporary': false},
          ],
        },
      ],
    };
    // Java reads the real realm through stdin. Neither the test password nor
    // client secret is placed in an environment variable or realm JSON file.
    await _run(
      ['${provider.path}/bin/kc.sh', 'import', '--file', '/dev/stdin'],
      input: realm,
      environment: environment,
      timeout: const Duration(seconds: 120),
    );
    await _spawn([
      '${provider.path}/bin/kc.sh',
      'start-dev',
      '--http-host=127.0.0.1',
      '--http-port=$port',
      '--health-enabled=false',
      '--metrics-enabled=false',
    ], environment: environment);
    await _waitForProvider('${upstreamUrl!}/.well-known/openid-configuration');
  }

  Future<void> register([String username = 'alice']) async {
    if (identityProvider == FixtureIdentityProvider.mas) {
      await registerUser(upstreamUrl!, username, password);
    } else if (username != 'alice') {
      throw const ToolFailure(
        'The private Keycloak realm contains only alice.',
      );
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    Object? failure;
    Future<void> clean(Future<void> Function() action) async {
      try {
        await action();
      } catch (error) {
        failure ??= error;
      }
    }

    if (_serverCreated) await clean(server.stop);
    final process = _identityProcess;
    if (process != null) {
      await clean(() async {
        process.kill();
        await process.exitCode.timeout(
          const Duration(seconds: 20),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            return process.exitCode;
          },
        );
        await Future.wait([?_logOutput, ?_logError]);
      });
    }
    if (_identityLog != null) await clean(_identityLog!.close);
    if (_pgStarted) {
      await clean(
        () => _run([
          '${_postgres!.path}/bin/pg_ctl',
          '-D',
          _database!.path,
          '-m',
          'immediate',
          '-w',
          'stop',
        ]),
      );
    }
    if (_pgSockets != null) {
      await clean(() => _pgSockets!.delete(recursive: true));
    }
    if (_tls != null) await clean(_tls!.close);
    if (failure != null) {
      throw const ToolFailure(
        'Disposable authentication fixture cleanup failed.',
      );
    }
  }
}
