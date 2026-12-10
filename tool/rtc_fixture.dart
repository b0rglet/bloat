/// Disposable loopback MatrixRTC backend for automated tests: a Tuwunel
/// fixture, a LiveKit SFU and the MatrixRTC authorization service
/// (lk-jwt-service), all bound to 127.0.0.1 and owned by one run directory.
///
/// The homeserver advertises the authorization service both through
/// `/_matrix/client/unstable/org.matrix.msc4143/rtc/transports` and the
/// `org.matrix.msc4143.rtc_foci` client well-known field. The service validates
/// OpenID tokens at `https://<server_name>/_matrix/federation/v1/openid/userinfo`.
/// Federation stays disabled: the server name is `127.0.0.1:<port>` of a
/// loopback TLS front that forwards only that one endpoint to the fixture.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'lib/managed_process.dart';
import 'lib/tool_runtime.dart' as runtime;
import 'matrix_fixture.dart';
import 'test_matrix_federation.dart' show federationCertificates;

/// Versions provided by the nixpkgs revision locked through dnix in
/// `packages/bloat_matrix/flake.lock`. A lock update that changes them must
/// review the authorization-service API before updating these constants.
const livekitServerVersion = '1.13.10';
const lkJwtServiceVersion = '0.9.0';
const livekitCliVersion = '2.18.8';

const _userinfoPath = '/_matrix/federation/v1/openid/userinfo';
// Outbound HTTP(S) from the fixture services to anything but 127.0.0.1 goes
// to this closed loopback port, so an unauthenticated server name in a token
// request can never make the authorization service reach another host.
const _blackholeProxy = 'http://127.0.0.1:9';

class RtcTools {
  const RtcTools({
    required this.livekitServer,
    required this.authService,
    required this.lk,
  });
  final String livekitServer, authService, lk;
}

Future<RtcTools>? _rtcTools;

/// Nix-built LiveKit server, lk-jwt-service and `lk` from the pinned nixpkgs.
Future<RtcTools> rtcTools() =>
    _rtcTools ??= _resolveRtcTools().catchError((Object error) {
      _rtcTools = null;
      throw error;
    });

Future<RtcTools> _resolveRtcTools() async {
  if (Platform.isWindows) {
    throw const runtime.ToolFailure(
      'The MatrixRTC fixture is built with Nix and needs macOS or Linux.',
    );
  }
  final tools = await runtime.privateDirectory(
    Directory('${runtime.repoRoot.path}/.tools/rtc-tools'),
  );
  final uri = jsonEncode(
    'git+${runtime.repoRoot.uri}?dir=packages/bloat_matrix',
  );
  final paths = await runtime.capture([
    'nix',
    '--extra-experimental-features',
    'nix-command flakes',
    'build',
    '--builders',
    '',
    '--no-write-lock-file',
    '--impure',
    '--print-out-paths',
    '--out-link',
    '${tools.path}/packages',
    '--expr',
    'let f = builtins.getFlake $uri; '
        'p = import f.inputs.dnix.inputs.nixpkgs { system = builtins.currentSystem; }; '
        'in [ p.livekit p.lk-jwt-service p.livekit-cli ]',
  ]);
  String binary(String package, String version, String name) {
    final store = paths
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.endsWith('-$package-$version'));
    final file = File('${store.isEmpty ? '' : store.single}/bin/$name');
    if (store.isEmpty || !file.existsSync()) {
      throw runtime.ToolFailure(
        'The pinned nixpkgs no longer provides $package $version; review '
        'tool/rtc_fixture.dart before updating it.',
      );
    }
    return file.path;
  }

  return RtcTools(
    livekitServer: binary('livekit', livekitServerVersion, 'livekit-server'),
    authService: binary(
      'lk-jwt-service',
      lkJwtServiceVersion,
      'lk-jwt-service',
    ),
    lk: binary('livekit-cli', livekitCliVersion, 'lk'),
  );
}

/// LiveKit's configuration: every listener is loopback-only. ICE/TCP is off
/// because LiveKit binds its TCP mux on all interfaces; ICE uses one loopback
/// UDP port. Room auto-creation is off, so only the authorization service
/// creates rooms (for full-access users), as in a real deployment.
Map<String, Object> livekitConfiguration({
  required int signalPort,
  required int udpPort,
  required int authPort,
  required String apiKey,
}) => {
  'port': signalPort,
  'bind_addresses': ['127.0.0.1'],
  'rtc': {
    'tcp_port': 0,
    'udp_port': udpPort,
    'use_external_ip': false,
    'enable_loopback_candidate': true,
    'use_mdns': false,
    'ips': {
      'includes': ['127.0.0.1/32'],
    },
  },
  'room': {'auto_create': false},
  'turn': {'enabled': false},
  'webhook': {
    'api_key': apiKey,
    'urls': ['http://127.0.0.1:$authPort/sfu_webhook'],
  },
  'logging': {'level': 'info'},
};

Map<String, String> _serviceEnvironment(Directory directory) => {
  'HOME': directory.path,
  'TMPDIR': '${directory.path}/tmp',
  'PATH': '/usr/bin:/bin',
  for (final name in ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY'])
    name: _blackholeProxy,
  'NO_PROXY': '127.0.0.1',
};

Future<int> _freeUdpPort() async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  socket.close();
  return port;
}

class RtcFixtureUser {
  const RtcFixtureUser(this.userId, this.accessToken, this.deviceId);
  final String userId, accessToken, deviceId;
  @override
  String toString() => 'RtcFixtureUser($userId, $deviceId)';
}

/// The authorization service's answer: the SFU URL and a LiveKit JWT.
class LiveKitGrant {
  const LiveKitGrant(this.url, this.jwt);
  final String url, jwt;

  /// Decoded JWT claims, notably `sub` (identity) and `video.room`.
  Map<String, dynamic> get claims => jsonDecode(
    utf8.decode(base64Url.decode(base64Url.normalize(jwt.split('.')[1]))),
  ) as Map<String, dynamic>;

  @override
  String toString() => 'LiveKitGrant($url)';
}

class _OwnedService {
  _OwnedService(this.process, this.log)
    : _output = [
        process.process.stdout.listen(log.add, onError: (Object _) {}),
        process.process.stderr.listen(log.add, onError: (Object _) {}),
      ];
  final ManagedProcess process;
  final IOSink log;
  final List<StreamSubscription<List<int>>> _output;
  bool get running => process.code == null;
  Future<void> stop() async {
    try {
      await process.stop(grace: const Duration(seconds: 5));
    } finally {
      for (final subscription in _output) {
        await subscription.cancel();
      }
      try {
        await log.flush();
        await log.close();
      } catch (_) {}
    }
  }
}

/// One disposable MatrixRTC stack. Everything lives in [directory]; [stop]
/// terminates the owned processes and deletes the directory with its keys.
class LocalRtcStack {
  LocalRtcStack._(
    this.directory,
    this.tools,
    this.serverName,
    this.signalPort,
    this.udpPort,
    this.authPort,
    this._apiKey,
    this._apiSecret,
  );

  /// Starts the stack in a fresh private directory under [parent] (default:
  /// the system temporary directory). [homeserverConfig] adds Tuwunel
  /// `global` settings.
  static Future<LocalRtcStack> start({
    Directory? parent,
    Map<String, dynamic> homeserverConfig = const {},
  }) async {
    runtime.ensurePrivateUmask();
    final tools = await rtcTools();
    final root = await (parent ?? Directory.systemTemp).createTemp(
      'bloat-rtc-',
    );
    await runtime.privateDirectory(root);
    await runtime.privateDirectory(Directory('${root.path}/tmp'));
    LocalRtcStack? stack;
    HttpServer? front;
    try {
      final certificates = await federationCertificates(
        await runtime.privateDirectory(Directory('${root.path}/tls')),
      );
      front = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext(withTrustedRoots: false)
          ..useCertificateChain(certificates.certificate.path)
          ..usePrivateKey(certificates.key.path),
      );
      final gatewayPort = await freePort();
      var authPort = await freePort(), signalPort = await freePort();
      while ({gatewayPort, front.port, signalPort}.length < 3) {
        signalPort = await freePort();
      }
      while ({gatewayPort, front.port, signalPort, authPort}.length < 4) {
        authPort = await freePort();
      }
      stack = LocalRtcStack._(
        root,
        tools,
        '127.0.0.1:${front.port}',
        signalPort,
        await _freeUdpPort(),
        authPort,
        'bloat${runtime.secureHex(8)}',
        runtime.secureHex(32),
      );
      stack._front = front;
      stack._frontRequests = front.listen(
        (request) => unawaited(stack!._serveUserinfo(request, gatewayPort)),
        onError: (Object _) {},
      );
      await stack._startLivekit();
      await stack._startAuthService();
      final homeserver = await LocalMatrixServer.create(
        Directory('${root.path}/homeserver'),
        port: gatewayPort,
        name: stack.serverName,
        extraConfig: {
          ...homeserverConfig,
          'well_known': {
            'client': 'http://127.0.0.1:$gatewayPort/',
            'livekit_url': stack.authServiceUrl,
          },
        },
      );
      stack._homeserver = homeserver;
      await homeserver.start();
      return stack;
    } catch (_) {
      if (stack != null) {
        await stack.stop();
      } else {
        await front?.close(force: true);
        if (await root.exists()) await root.delete(recursive: true);
      }
      rethrow;
    }
  }

  final Directory directory;
  final RtcTools tools;

  /// The Matrix server name, `127.0.0.1:<TLS front port>`.
  final String serverName;
  final int signalPort, udpPort, authPort;
  final String _apiKey, _apiSecret;
  LocalMatrixServer? _homeserver;
  HttpServer? _front;
  StreamSubscription<HttpRequest>? _frontRequests;
  _OwnedService? _livekit, _authService;
  Future<void>? _stopping;

  /// OpenID userinfo lookups forwarded by the loopback TLS front to the real
  /// homeserver (the authorization service's token validations).
  int userinfoRequests = 0;

  LocalMatrixServer get homeserver => _homeserver!;
  String get homeserverUrl => homeserver.url;

  /// The `livekit_service_url` advertised to clients.
  String get authServiceUrl => 'http://127.0.0.1:$authPort';

  /// The SFU signalling URL that grants name (`LIVEKIT_URL`).
  String get livekitUrl => 'ws://127.0.0.1:$signalPort';
  String get livekitHttpUrl => 'http://127.0.0.1:$signalPort';
  File get _keyFile => File('${directory.path}/livekit.keys');

  /// The disposable CA that signed the TLS front's `127.0.0.1` certificate.
  File get certificateAuthority => File('${directory.path}/tls/ca.pem');
  bool get isRunning =>
      _stopping == null &&
      (_livekit?.running ?? false) &&
      (_authService?.running ?? false) &&
      (_homeserver?.isRunning ?? false);

  Future<_OwnedService> _spawn(
    String name,
    List<String> command,
    Map<String, String> environment,
  ) async {
    final log = File('${directory.path}/$name.log').openWrite();
    try {
      final process = await ManagedProcess.start(
        command,
        directory: directory.path,
        groupWrapper: '${runtime.repoRoot.path}/tool/lib/process_group.dart',
        environment: environment,
      );
      return _OwnedService(process, log);
    } catch (_) {
      await log.close();
      rethrow;
    }
  }

  Future<void> _waitUntil(
    String name,
    _OwnedService service,
    Future<bool> Function() ready,
  ) async {
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 60)) {
      if (!service.running) {
        throw runtime.ToolFailure(
          'The owned $name exited; inspect its log in the fixture directory.',
        );
      }
      try {
        if (await ready().timeout(const Duration(seconds: 2)) &&
            service.running) {
          return;
        }
      } on SocketException {
        /* The owned child is still binding. */
      } on HttpException {
        /* The owned child is still starting. */
      } on TimeoutException {
        /* The next attempt also checks for child death. */
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw runtime.ToolFailure('The owned $name did not become ready.');
  }

  Future<void> _startLivekit() async {
    await runtime.writePrivate(_keyFile, '$_apiKey: $_apiSecret\n');
    final config = File('${directory.path}/livekit.yaml');
    // JSON is YAML; LiveKit's parser accepts it unchanged.
    await runtime.writePrivate(
      config,
      jsonEncode(
        livekitConfiguration(
          signalPort: signalPort,
          udpPort: udpPort,
          authPort: authPort,
          apiKey: _apiKey,
        ),
      ),
    );
    final service = _livekit = await _spawn('livekit', [
      tools.livekitServer,
      '--config',
      config.path,
      '--key-file',
      _keyFile.path,
      '--node-ip',
      '127.0.0.1',
    ], _serviceEnvironment(directory));
    // Only the server holding this run's secret accepts the signed request.
    await _waitUntil('LiveKit server', service, () async {
      await roomService('ListRooms', {});
      return true;
    });
  }

  Future<void> _startAuthService() async {
    final service = _authService = await _spawn(
      'auth-service',
      [tools.authService],
      {
        ..._serviceEnvironment(directory),
        'LIVEKIT_URL': livekitUrl,
        'LIVEKIT_KEY_FILE': _keyFile.path,
        'LIVEKIT_JWT_BIND': '127.0.0.1:$authPort',
        'LIVEKIT_FULL_ACCESS_HOMESERVERS': serverName,
        // The service always validates OpenID tokens over https. On macOS its
        // verifier only trusts the OS store; trusting the disposable CA would
        // modify the Keychain. Verification is skipped for this loopback-only
        // process instead; the proxy blackhole confines it to 127.0.0.1.
        'LIVEKIT_INSECURE_SKIP_VERIFY_TLS': 'YES_I_KNOW_WHAT_I_AM_DOING',
        'LIVEKIT_LOG_LEVEL': 'info',
      },
    );
    await _waitUntil('authorization service', service, () async {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final request = await client.getUrl(
          Uri.parse('$authServiceUrl/healthz'),
        );
        final response = await request.close();
        await response.drain<void>();
        return response.statusCode == HttpStatus.ok;
      } finally {
        client.close(force: true);
      }
    });
  }

  /// Forwards only the OpenID userinfo lookup to the real homeserver.
  Future<void> _serveUserinfo(HttpRequest request, int gatewayPort) async {
    final response = request.response;
    try {
      if (request.method != 'GET' || request.uri.path != _userinfoPath) {
        response.statusCode = HttpStatus.notFound;
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({'errcode': 'M_UNRECOGNIZED', 'error': 'Not served.'}),
        );
        return;
      }
      userinfoRequests++;
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      try {
        final upstream = await client
            .getUrl(
              Uri(
                scheme: 'http',
                host: '127.0.0.1',
                port: gatewayPort,
                path: _userinfoPath,
                query: request.uri.query,
              ),
            )
            .timeout(const Duration(seconds: 10));
        upstream.followRedirects = false;
        final answer = await upstream.close().timeout(
          const Duration(seconds: 10),
        );
        final bytes = await readBounded(
          answer,
          65536,
        ).timeout(const Duration(seconds: 10));
        response.statusCode = answer.statusCode;
        response.headers.contentType = ContentType.json;
        response.add(bytes);
      } finally {
        client.close(force: true);
      }
    } catch (_) {
      try {
        response.statusCode = HttpStatus.badGateway;
      } catch (_) {}
    } finally {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  /// A short-lived LiveKit server-API token signed with this run's secret.
  String serverApiToken({
    String? room,
    Duration ttl = const Duration(minutes: 5),
  }) {
    String encode(Object value) =>
        base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final header = encode({'alg': 'HS256', 'typ': 'JWT'});
    final payload = encode({
      'iss': _apiKey,
      'sub': 'bloat-rtc-fixture',
      'nbf': now - 5,
      'exp': now + ttl.inSeconds,
      'video': {
        'roomAdmin': true,
        'roomList': true,
        'roomCreate': true,
        'room': ?room,
      },
    });
    final signature = base64Url
        .encode(
          Hmac(
            sha256,
            utf8.encode(_apiSecret),
          ).convert(utf8.encode('$header.$payload')).bytes,
        )
        .replaceAll('=', '');
    return '$header.$payload.$signature';
  }

  /// Calls LiveKit's RoomService server API (Twirp JSON), e.g.
  /// `roomService('ListParticipants', {'room': name}, room: name)`.
  Future<Map<String, dynamic>> roomService(
    String method,
    Map<String, Object?> body, {
    String? room,
  }) async {
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    try {
      final request = await client
          .postUrl(
            Uri.parse('$livekitHttpUrl/twirp/livekit.RoomService/$method'),
          )
          .timeout(const Duration(seconds: 10));
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${serverApiToken(room: room)}',
      );
      request.add(utf8.encode(jsonEncode(body)));
      final response = await request.close().timeout(
        const Duration(seconds: 10),
      );
      final bytes = await readBounded(
        response,
        1 << 20,
      ).timeout(const Duration(seconds: 10));
      final value = bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));
      if (response.statusCode != HttpStatus.ok) {
        throw MatrixHttpException(response.statusCode, value);
      }
      return Map<String, dynamic>.from(value as Map? ?? const {});
    } finally {
      client.close(force: true);
    }
  }

  /// Runs the pinned `lk` CLI against this SFU. The API key and secret are
  /// passed through its environment, never its arguments.
  Future<ProcessResult> lk(List<String> arguments) async {
    final home = await runtime.privateDirectory(
      Directory('${directory.path}/lk-home'),
    );
    return runtime.captureResult(
      [tools.lk, ...arguments],
      cwd: home,
      environment: {
        ..._serviceEnvironment(directory),
        'HOME': home.path,
        'LIVEKIT_URL': livekitHttpUrl,
        'LIVEKIT_API_KEY': _apiKey,
        'LIVEKIT_API_SECRET': _apiSecret,
      },
    );
  }

  /// Registers [localpart] with a random password and returns a logged-in
  /// session. The password is not retained.
  Future<RtcFixtureUser> createUser(String localpart) async {
    final password = runtime.secureHex(24);
    await homeserver.register(localpart, password);
    final login = await matrixRequest(
      homeserverUrl,
      '/_matrix/client/v3/login',
      body: {
        'type': 'm.login.password',
        'identifier': {'type': 'm.id.user', 'user': localpart},
        'password': password,
        'initial_device_display_name': 'Bloat RTC fixture',
      },
    );
    return RtcFixtureUser(
      login['user_id'] as String,
      login['access_token'] as String,
      login['device_id'] as String,
    );
  }

  /// `POST /_matrix/client/v3/user/{userId}/openid/request_token`.
  Future<Map<String, dynamic>> openIdToken(
    RtcFixtureUser user,
  ) async => Map<String, dynamic>.from(
    await matrixRequest(
      homeserverUrl,
      '/_matrix/client/v3/user/${Uri.encodeComponent(user.userId)}/openid/request_token',
      body: {},
      token: user.accessToken,
    ) as Map,
  );

  /// The authorization service's standalone `POST /get_token` (MSC4195
  /// without homeserver proxying). Throws [MatrixHttpException] on refusal.
  Future<LiveKitGrant> requestLiveKitToken({
    required Map<String, dynamic> openIdToken,
    required String roomId,
    required String memberId,
    required String claimedUserId,
    required String claimedDeviceId,
    String slotId = 'm.call#ROOM',
  }) async {
    final value = await matrixRequest(
      authServiceUrl,
      '/get_token',
      body: {
        'room_id': roomId,
        'slot_id': slotId,
        'openid_token': openIdToken,
        'member': {
          'id': memberId,
          'claimed_user_id': claimedUserId,
          'claimed_device_id': claimedDeviceId,
        },
      },
    );
    return LiveKitGrant(value['url'] as String, value['jwt'] as String);
  }

  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    Object? failure;
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (error) {
        failure ??= error;
      }
    }

    await attempt(() async => _homeserver?.stop());
    await attempt(() async => _authService?.stop());
    await attempt(() async => _livekit?.stop());
    await attempt(() async => _frontRequests?.cancel());
    await attempt(() async => _front?.close(force: true));
    await attempt(() async {
      if (await directory.exists()) await directory.delete(recursive: true);
    });
    if (failure != null) throw failure!;
  }
}
