/// Owned loopback Matrix fixtures and controllable real transport failures.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'lib/tool_runtime.dart' as runtime;
import 'lib/media_proxy.dart';
import 'setup_tuwunel.dart';

const readinessField = 'dev.slopbot.bloat.fixture_readiness';

Directory get matrixRepoRoot => runtime.repoRoot;

String fixtureSecret(int bytes) => runtime.secureHex(bytes);

Future<int> freePort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<void> fixturePrivateDirectory(Directory directory) async =>
    runtime.privateDirectory(directory);

Future<void> fixturePrivateFile(File file, String value) =>
    runtime.writePrivate(file, value);

class MatrixHttpException implements Exception {
  const MatrixHttpException(this.statusCode, this.body);
  final int statusCode;
  final dynamic body;
  @override
  String toString() => 'Local Matrix HTTP request failed (status $statusCode).';
}

Future<Uint8List> readBounded(Stream<List<int>> stream, int maximum) async {
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (bytes.length + chunk.length > maximum) {
      throw const FormatException('Fixture response exceeded its byte limit.');
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

Uri loopbackUri(String value, {bool allowHttps = false}) {
  final uri = Uri.parse(value);
  if (uri.host != '127.0.0.1' ||
      uri.userInfo.isNotEmpty ||
      !(uri.scheme == 'http' || allowHttps && uri.scheme == 'https')) {
    throw ArgumentError('The fixture accepts only IPv4 loopback HTTP.');
  }
  return uri;
}

Future<dynamic> matrixRequest(
  String base,
  String path, {
  Object? body,
  String? token,
  String? method,
  HttpClient Function()? createClient,
}) async {
  final upstream = loopbackUri(base);
  final target = upstream.resolve(path);
  if (target.origin != upstream.origin) {
    throw ArgumentError(
      'A Matrix fixture request must stay on its owned origin.',
    );
  }
  final client = (createClient?.call() ?? HttpClient())
    ..findProxy = (_) => 'DIRECT';
  try {
    final request = await client
        .openUrl(method ?? (body == null ? 'GET' : 'POST'), target)
        .timeout(const Duration(seconds: 15));
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    if (token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    }
    if (body != null) request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close().timeout(const Duration(seconds: 15));
    final bytes = await readBounded(
      response,
      64 * 1024 * 1024,
    ).timeout(const Duration(seconds: 15));
    final value = bytes.isEmpty ? null : jsonDecode(utf8.decode(bytes));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw MatrixHttpException(response.statusCode, value);
    }
    return value;
  } finally {
    client.close(force: true);
  }
}

/// The public port belongs to this Dart gateway, while the actual Rust
/// homeserver owns a fresh Unix socket in an inaccessible private directory.
/// Readiness metadata is added only after a real response from that socket.
class LocalMatrixServer {
  LocalMatrixServer.protected(
    this.directory,
    this.name,
    this.port,
    this.configurationFile, {
    this.commandOverride,
    this.processEnvironment = const {},
    this.privateRegistration = false,
    this.socketRoot,
  });

  static Future<LocalMatrixServer> create(
    Directory directory, {
    int port = 0,
    bool privateRegistration = false,
    String name = 'bloat.local',
    Map<String, dynamic> extraConfig = const {},
    List<String>? commandOverride,
    Map<String, String> processEnvironment = const {},
    Directory? socketRoot,
  }) async {
    runtime.ensurePrivateUmask();
    await fixturePrivateDirectory(directory);
    final actualPort = port == 0 ? await freePort() : port;
    final file = File('${directory.path}/fixture.json');
    if (!await file.exists()) {
      await fixturePrivateFile(
        file,
        jsonEncode({
          'server_name': name,
          'public_baseurl': 'http://127.0.0.1:$actualPort/',
          'extra_well_known_client_content': <String, dynamic>{},
          ...jsonDecode(jsonEncode(extraConfig)) as Map,
        }),
      );
    }
    return LocalMatrixServer.protected(
      directory,
      name,
      actualPort,
      file,
      commandOverride: commandOverride,
      privateRegistration: privateRegistration,
      processEnvironment: Map.unmodifiable(processEnvironment),
      socketRoot: socketRoot,
    );
  }

  final Directory directory;
  final String name;
  final int port;
  final File configurationFile;
  final bool privateRegistration;
  final List<String>? commandOverride;
  final Map<String, String> processEnvironment;
  final Directory? socketRoot;
  String get url => 'http://127.0.0.1:$port';
  Process? process;
  IOSink? log;
  int? lastExitCode;
  HttpServer? _gateway;
  StreamSubscription<HttpRequest>? _requests;
  StreamSubscription<List<int>>? _out, _err;
  Directory? _socketDirectory;
  String? socketPath, readinessNonce;
  final _backendClients = <HttpClient>{};
  Map<String, dynamic> _configuration = {};
  bool get isRunning => process != null && lastExitCode == null;
  Map<String, dynamic> get configuration => Map.unmodifiable(_configuration);
  HttpClient ownBackendClient(HttpClient client) {
    _backendClients.add(client);
    return client;
  }

  Future<void> updateConfiguration(Map<String, dynamic> values) async {
    final current = Map<String, dynamic>.from(
      jsonDecode(await configurationFile.readAsString()) as Map,
    );
    current.addAll(jsonDecode(jsonEncode(values)) as Map<String, dynamic>);
    await fixturePrivateFile(configurationFile, jsonEncode(current));
  }

  Future<List<String>> prepareCommand() async {
    final extra =
        <String, dynamic>{
            'grant_admin_to_first_user': false,
            // Preserve the requested 50ms sync used by the core roundtrip;
            // production-like SDK long polls retain their requested duration.
            'client_sync_timeout_min': 0,
            // Historical event contexts must include the latest edit, matching
            // the Matrix context behavior exercised by existing thread tests.
            'bundle_edit_relations': true,
            ..._configuration,
          }
          ..remove('server_name')
          ..remove('public_baseurl')
          ..remove('extra_well_known_client_content');
    final prepared = await prepareTuwunel(
      directory,
      name: _configuration['server_name'] as String? ?? name,
      unixSocketPath: socketPath!,
      publicBaseUrl: _configuration['public_baseurl'] as String? ?? '$url/',
      extraConfig: extra,
      federationCa: processEnvironment.containsKey('BLOAT_FIXTURE_TLS_CA'),
    );
    return prepared.command;
  }

  Future<HttpClient> backendClient() async => ownBackendClient(_socketClient());

  HttpClient _socketClient() {
    final client = HttpClient()..autoUncompress = false;
    client.findProxy = (_) => 'DIRECT';
    client.connectionFactory = (uri, proxyHost, proxyPort) =>
        Socket.startConnect(
          InternetAddress(socketPath!, type: InternetAddressType.unix),
          0,
        );
    return client;
  }

  Uri backendTarget(Uri requested) =>
      Uri.parse(url).resolve(requested.toString());

  Future<LocalMatrixServer> start() async {
    if (process != null || _gateway != null) {
      throw StateError('This server is already running.');
    }
    if (Platform.isWindows) {
      throw const runtime.ToolFailure(
        'Owned Matrix fixtures require Unix sockets on macOS or Linux.',
      );
    }
    _configuration = Map<String, dynamic>.from(
      jsonDecode(await configurationFile.readAsString()) as Map,
    );
    final extra = _configuration['extra_well_known_client_content'];
    if (extra is! Map || _configuration['public_baseurl'] is! String) {
      throw StateError(
        'Fixture readiness requires client well-known metadata.',
      );
    }
    readinessNonce = fixtureSecret(32);
    _configuration['extra_well_known_client_content'] = {
      ...extra,
      readinessField: readinessNonce,
    };
    await fixturePrivateFile(configurationFile, jsonEncode(_configuration));
    // Keep the socket below Darwin's sockaddr_un pathname limit.
    _socketDirectory = await (socketRoot ?? Directory('/tmp')).createTemp(
      'bloat-hs-socket-',
    );
    await fixturePrivateDirectory(_socketDirectory!);
    socketPath = '${_socketDirectory!.path}/server.sock';
    lastExitCode = null;
    try {
      _gateway = await HttpServer.bind(
        InternetAddress.loopbackIPv4,
        port,
        shared: false,
      );
      _requests = _gateway!.listen((request) {
        unawaited(
          _forward(request).catchError((Object _) async {
            try {
              request.response.statusCode = 502;
              await request.response.close();
            } catch (_) {}
          }),
        );
      });
      final command = commandOverride ?? await prepareCommand();
      log = File('${directory.path}/server.log')
          .openWrite(mode: FileMode.append);
      process = await Process.start(
        command.first,
        command.skip(1).toList(),
        workingDirectory: directory.path,
        environment: {
          ...Platform.environment,
          ...processEnvironment,
          'BLOAT_FIXTURE_SOCKET': socketPath!,
        },
      );
      _out = process!.stdout.listen(log!.add);
      _err = process!.stderr.listen(log!.add);
      unawaited(
        process!.exitCode.then((code) {
          lastExitCode = code;
        }),
      );
      final watch = Stopwatch()..start();
      while (watch.elapsed < const Duration(seconds: 60)) {
        if (lastExitCode != null) {
          throw StateError(
            'The owned homeserver exited; inspect its private fixture log.',
          );
        }
        try {
          final client = HttpClient()..findProxy = (_) => 'DIRECT';
          try {
            final request = await client
                .getUrl(Uri.parse('$url/.well-known/matrix/client'))
                .timeout(const Duration(seconds: 1));
            request.followRedirects = false;
            final response = await request.close().timeout(
              const Duration(seconds: 1),
            );
            final bytes = await readBounded(
              response,
              65536,
            ).timeout(const Duration(seconds: 1));
            if (response.statusCode == 200) {
              final metadata = jsonDecode(utf8.decode(bytes));
              if (metadata is Map &&
                  metadata[readinessField] == readinessNonce) {
                await matrixRequest(url, '/_matrix/client/versions');
                if (lastExitCode == null) return this;
              }
            }
          } finally {
            client.close(force: true);
          }
        } on SocketException {
          /* The owned child is still binding its socket. */
        } on HttpException {
          /* The owned child is still starting. */
        } on TimeoutException {
          /* The next bounded attempt also checks child death. */
        } on FormatException {
          /* An unrelated body never establishes readiness. */
        } on MatrixHttpException {
          /* Backend startup may temporarily reject requests. */
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      throw StateError('The owned homeserver did not become ready.');
    } catch (_) {
      await stop();
      rethrow;
    }
  }

  Future<void> _forward(HttpRequest request) async {
    if (request.uri.hasScheme ||
        request.uri.hasAuthority ||
        !request.uri.path.startsWith('/')) {
      request.response.statusCode = HttpStatus.badRequest;
      await request.response.close();
      return;
    }
    final client = await backendClient();
    try {
      final target = backendTarget(request.uri);
      final segments = target.normalizePath().pathSegments;
      if (privateRegistration &&
          segments.length >= 4 &&
          segments[0] == '_matrix' &&
          segments[1] == 'client' &&
          segments[3] == 'register') {
        request.response.statusCode = HttpStatus.forbidden;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'errcode': 'M_FORBIDDEN',
            'error': 'Registration is private.',
          }),
        );
        await request.response.close();
        return;
      }
      if (isFixtureMediaPath(target.path)) {
        await forwardFixtureMedia(
          request,
          client,
          target,
          requestHeaders: {HttpHeaders.acceptEncodingHeader: 'identity'},
        );
        return;
      }
      final body = await readBounded(request, 17 * 1024 * 1024);
      final forwarded = await client.openUrl(request.method, target);
      forwarded.followRedirects = false;
      request.headers.forEach((key, values) {
        if (!{
          'connection',
          'transfer-encoding',
          'content-length',
        }.contains(key.toLowerCase())) {
          forwarded.headers.set(key, values);
        }
      });
      forwarded.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      forwarded.contentLength = body.length;
      if (body.isNotEmpty) forwarded.add(body);
      final response = await forwarded.close();
      var bytes = await readBounded(response, 64 * 1024 * 1024);
      if (request.uri.path == '/.well-known/matrix/client' &&
          response.statusCode == 200 &&
          lastExitCode == null) {
        final value = Map<String, dynamic>.from(
          jsonDecode(utf8.decode(bytes)) as Map,
        );
        value.addAll(
          Map<String, dynamic>.from(
            _configuration['extra_well_known_client_content'] as Map,
          ),
        );
        bytes = Uint8List.fromList(utf8.encode(jsonEncode(value)));
      }
      request.response.statusCode = response.statusCode;
      response.headers.forEach((key, values) {
        if (!{
          'connection',
          'transfer-encoding',
          'content-length',
        }.contains(key.toLowerCase())) {
          request.response.headers.set(key, values);
        }
      });
      request.response.contentLength = bytes.length;
      if (request.method != 'HEAD') request.response.add(bytes);
      await request.response.close();
    } finally {
      _backendClients.remove(client);
      client.close(force: true);
    }
  }

  Future<String> register(String username, String password) async {
    final body = <String, dynamic>{
      'username': username,
      'password': password,
      'auth': {'type': 'm.login.dummy'},
    };
    dynamic result;
    try {
      result = await matrixRequest(
        url,
        '/_matrix/client/v3/register',
        createClient: privateRegistration ? _socketClient : null,
        body: body,
      );
    } on MatrixHttpException catch (error) {
      final value = error.body;
      if (error.statusCode == 401 && value is Map && value['session'] != null) {
        (body['auth'] as Map)['session'] = value['session'];
        result = await matrixRequest(
          url,
          '/_matrix/client/v3/register',
          createClient: privateRegistration ? _socketClient : null,
          body: body,
        );
      } else if (value is Map && value['errcode'] == 'M_USER_IN_USE') {
        result = await matrixRequest(
          url,
          '/_matrix/client/v3/login',
          body: {
            'type': 'm.login.password',
            'identifier': {'type': 'm.id.user', 'user': username},
            'password': password,
          },
        );
      } else {
        throw StateError('Could not provision the local Matrix account.');
      }
    }
    await matrixRequest(
      url,
      '/_matrix/client/v3/logout',
      body: {},
      token: result['access_token'] as String,
    );
    return result['user_id'] as String;
  }

  Future<void> stop() async {
    for (final client in _backendClients.toList()) {
      client.close(force: true);
    }
    _backendClients.clear();
    await _gateway?.close(force: true);
    _gateway = null;
    await _requests?.cancel();
    _requests = null;
    final child = process;
    if (child != null) {
      child.kill(ProcessSignal.sigterm);
      try {
        await child.exitCode.timeout(const Duration(seconds: 10));
      } on TimeoutException {
        child.kill(ProcessSignal.sigkill);
        await child.exitCode.timeout(const Duration(seconds: 10));
      }
      process = null;
    }
    await _out?.cancel();
    await _err?.cancel();
    _out = null;
    _err = null;
    await log?.flush();
    await log?.close();
    log = null;
    if (_socketDirectory != null) {
      try {
        await _socketDirectory!.delete(recursive: true);
      } on FileSystemException {
        /* A failed child can leave no socket. */
      }
    }
    _socketDirectory = null;
    socketPath = null;
  }
}

/// Reusable one-shot coordination with the same reset semantics as an event.
class FixtureSignal {
  Completer<void> _ready = Completer<void>();
  bool get isSet => _ready.isCompleted;
  void set() {
    if (!_ready.isCompleted) _ready.complete();
  }

  void clear() {
    if (_ready.isCompleted) _ready = Completer<void>();
  }

  Future<void> wait({Duration? timeout}) =>
      timeout == null ? _ready.future : _ready.future.timeout(timeout);
}

class _ProxyConnection {
  _ProxyConnection(this.response, this.client);
  final HttpResponse response;
  final HttpClient client;
  Future<void> interrupt() async {
    client.close(force: true);
    try {
      final socket = await response.detachSocket(writeHeaders: false);
      socket.destroy();
    } catch (_) {
      /* The client may already have cancelled this request. */
    }
  }
}

/// Every normal request reaches the real homeserver. Faults change transport
/// behavior only; the proxy never invents sync events or pagination cursors.
class FaultProxy {
  FaultProxy._(
    this.upstream,
    this.http,
    this.controlSecret,
    this.setupRoom,
    this.onRequest,
  );

  static Future<FaultProxy> create(
    String upstream, {
    String? controlSecret,
    FutureOr<Map<String, dynamic>> Function(Map<String, dynamic>)? setupRoom,
    void Function(String category)? onRequest,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = FaultProxy._(
      loopbackUri(upstream),
      server,
      controlSecret,
      setupRoom,
      onRequest,
    );
    proxy._requests = server.listen((request) {
      unawaited(
        proxy._handle(request).catchError((Object _) async {
          try {
            await request.response.close();
          } catch (_) {}
        }),
      );
    });
    return proxy;
  }

  final Uri upstream;
  final HttpServer http;
  final String? controlSecret;
  final FutureOr<Map<String, dynamic>> Function(Map<String, dynamic>)?
  setupRoom;
  final void Function(String category)? onRequest;
  late final StreamSubscription<HttpRequest> _requests;
  String get url => 'http://127.0.0.1:${http.port}';
  bool online = true;
  int? syncTimelineLimit;
  int limitedSyncBatches = 0, filteredSyncRequests = 0;
  double latencySeconds = 0;
  bool holdNextSend = false, holdNextUpload = false;
  bool hideOidcDiscovery = false;
  bool rejectNextMutation = false, rejectNextUpload = false;
  bool sendServiceUnavailable = false;
  // Preserve published cross-signing keys while rejecting the final device
  // signature upload, to exercise resumable first-device initialization.
  bool rejectSignatureUploads = false;
  bool servePreviewFixture = false;
  String? redactedNameHistoryRoot;
  int completedNameHistoryWalks = 0;
  int rejectedSignatureUploads = 0;
  bool holdSyncResponses = false;
  final releaseSync = FixtureSignal();
  String? _signingPassword, _signingUser;
  final _signingSessions = <String>{};
  int signingChallenges = 0,
      rejectedSigningPasswords = 0,
      acceptedSigningPasswords = 0;
  bool corruptNextDownload = false, oversizeNextDownload = false;
  bool chunkedOversizeNextDownload = false;
  final acceptedUpload = FixtureSignal(), releaseUpload = FixtureSignal();
  final acceptedSend = FixtureSignal(), releaseSend = FixtureSignal();
  final sendTransactions = <String>[], rejectedTransactions = <String>[];
  final reactionTransactions = <String>[];
  final _connections = <_ProxyConnection>{};
  bool _closed = false;

  /// Simulated password UIAA contract, independent of homeserver policy.
  /// Valid requests still reach the real server for token/key validation.
  void requireSigningPassword({
    required String userId,
    required String password,
  }) {
    _signingUser = userId;
    _signingPassword = password;
    _signingSessions.clear();
  }

  Future<bool> _authorizeSigningUpload(
    HttpResponse response,
    Uint8List body,
  ) async {
    Map value;
    try {
      value = jsonDecode(utf8.decode(body)) as Map;
    } catch (_) {
      await _json(response, 400, {
        'errcode': 'M_BAD_JSON',
        'error': 'Invalid JSON.',
      });
      return false;
    }
    final auth = value['auth'] is Map ? value['auth'] as Map : null;
    final supplied = auth?['session'];
    final knownSession =
        supplied is String && _signingSessions.contains(supplied);
    final passwordStage = knownSession && auth?['type'] == 'm.login.password';
    if (passwordStage) {
      final identifier = auth?['identifier'];
      if (identifier is Map &&
          identifier['type'] == 'm.id.user' &&
          identifier['user'] == _signingUser &&
          auth?['password'] == _signingPassword) {
        acceptedSigningPasswords++;
        return true;
      }
      rejectedSigningPasswords++;
    }
    final session = knownSession ? supplied : fixtureSecret(24);
    if (!knownSession) {
      if (_signingSessions.length >= 32) {
        _signingSessions.remove(_signingSessions.first);
      }
      _signingSessions.add(session);
    }
    signingChallenges++;
    await _json(response, 401, {
      'flows': [
        {
          'stages': ['m.login.password'],
        },
      ],
      'params': <String, Object?>{},
      'session': session,
      if (passwordStage) ...{
        'errcode': 'M_FORBIDDEN',
        'error': 'Invalid account credentials.',
      },
    });
    return false;
  }

  bool _equalSecret(String? value) {
    if (controlSecret == null || value == null) return false;
    final a = utf8.encode(controlSecret!), b = utf8.encode(value);
    var different = a.length ^ b.length;
    for (var i = 0; i < max(a.length, b.length); i++) {
      different |= (i < a.length ? a[i] : 0) ^ (i < b.length ? b[i] : 0);
    }
    return different == 0;
  }

  Future<void> _json(HttpResponse response, int status, Object body) async {
    final bytes = utf8.encode(jsonEncode(body));
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.contentLength = bytes.length;
    response.add(bytes);
    await response.close();
  }

  Future<void> _handle(HttpRequest request) async {
    if (request.uri.hasScheme ||
        request.uri.hasAuthority ||
        !request.uri.path.startsWith('/')) {
      await _json(request.response, HttpStatus.badRequest, {
        'error': 'Only an origin request target is accepted.',
      });
      return;
    }
    final path = request.uri.path;
    onRequest?.call(
      path.endsWith('/sync')
          ? 'sync'
          : path.endsWith('/messages')
          ? 'messages'
          : path.contains('/context/')
          ? 'context'
          : path.contains('/relations/')
          ? 'relations'
          : path.contains('/keys/')
          ? 'keys'
          : path.contains('/pushrules/')
          ? 'push_rules'
          : path.contains('/media/') && path.contains('/download/')
          ? 'media_download'
          : 'other',
    );
    final response = request.response;
    if (path == '/__bloat_test__/network' || path == '/__bloat_test__/room') {
      if (!_equalSecret(request.headers.value('X-Bloat-Test-Control'))) {
        await _json(response, 403, {
          'error': 'Fixture control is not authorized.',
        });
        return;
      }
      Map<String, dynamic> value;
      try {
        final bytes = await readBounded(request, 1024);
        if (bytes.isEmpty) throw const FormatException();
        value = (jsonDecode(utf8.decode(bytes)) as Map).cast<String, dynamic>();
      } catch (_) {
        await _json(response, 400, {'error': 'Invalid fixture control.'});
        return;
      }
      if (path == '/__bloat_test__/network') {
        await setOnline(value['online'] == true);
        await _json(response, 200, <String, dynamic>{});
      } else if (setupRoom != null) {
        try {
          await _json(response, 200, await setupRoom!(value));
        } catch (_) {
          await _json(response, 500, {
            'error': 'Could not prepare the local room fixture.',
          });
        }
      } else {
        await _json(response, 404, {'error': 'Unknown fixture control.'});
      }
      return;
    }
    if (latencySeconds > 0) {
      await Future<void>.delayed(
        Duration(microseconds: (latencySeconds * 1000000).round()),
      );
    }
    if (!online) {
      await _json(response, 503, {
        'error': 'Local test connection is offline.',
      });
      return;
    }
    if (hideOidcDiscovery &&
        {
          '/_matrix/client/v1/auth_issuer',
          '/_matrix/client/unstable/org.matrix.msc2965/auth_issuer',
          '/_matrix/client/v1/auth_metadata',
          '/_matrix/client/unstable/org.matrix.msc2965/auth_metadata',
        }.contains(path)) {
      await _json(response, 404, {
        'errcode': 'M_UNRECOGNIZED',
        'error': 'This fixture capability is unavailable.',
      });
      return;
    }
    if (servePreviewFixture &&
        path.endsWith('/preview_url') &&
        request.uri.queryParameters['url'] == 'https://preview.invalid/probe') {
      await _json(response, 200, {
        'og:title': 'Fixture preview',
        'og:description': 'A bounded description from the homeserver.',
      });
      return;
    }
    final client = HttpClient()
      ..autoUncompress = false
      ..connectionTimeout = const Duration(seconds: 40)
      ..findProxy = (_) => 'DIRECT';
    final connection = _ProxyConnection(response, client);
    _connections.add(connection);
    try {
      Uint8List body;
      try {
        body = await readBounded(request, 17 * 1024 * 1024);
      } on FormatException {
        await _json(response, 413, {'error': 'Fixture request is too large.'});
        return;
      }
      final upload = path.contains('/upload') && path.contains('/media/');
      if (_signingPassword != null &&
          request.method == 'POST' &&
          path.endsWith('/keys/device_signing/upload') &&
          !await _authorizeSigningUpload(response, body)) {
        return;
      }
      if (rejectSignatureUploads &&
          request.method == 'POST' &&
          path.endsWith('/keys/signatures/upload')) {
        rejectedSignatureUploads++;
        await _json(response, 403, {
          'errcode': 'M_FORBIDDEN',
          'error': 'Synthetic local signature upload rejection',
        });
        return;
      }
      if (sendServiceUnavailable && path.contains('/send/')) {
        await _json(response, HttpStatus.serviceUnavailable, {
          'errcode': 'M_UNKNOWN',
          'error': 'The fixture send endpoint is temporarily unavailable.',
        });
        return;
      }
      var reject =
          rejectNextMutation &&
          (path.contains('/send/') || path.contains('/redact/'));
      if (upload && rejectNextUpload) {
        reject = true;
        rejectNextUpload = false;
      }
      if (reject) {
        rejectNextMutation = false;
        rejectedTransactions.add(path.split('/').last);
        await _json(response, 403, {
          'errcode': 'M_FORBIDDEN',
          'error': 'Synthetic local mutation rejection',
        });
        return;
      }
      final sync =
          path == '/_matrix/client/v3/sync' ||
          path == '/_matrix/client/r0/sync';
      var target = upstream.resolve(request.uri.toString());
      final segments = request.uri.pathSegments;
      if (redactedNameHistoryRoot != null &&
          segments.length >= 3 &&
          segments[segments.length - 3] == 'relations' &&
          segments[segments.length - 2] == redactedNameHistoryRoot &&
          segments.last == 'moe.crafty.matrix.thread_name') {
        const cursor = 'bloat-redacted-names-';
        final from = target.queryParameters['from'];
        final offset = from == null
            ? 0
            : from.startsWith(cursor)
            ? int.tryParse(from.substring(cursor.length))
            : null;
        if (offset != null && offset >= 0 && offset < 100) {
          await _json(response, 200, {
            'chunk': [
              for (var i = offset; i < offset + 20; i++)
                {
                  'event_id': '\$redactedName$i',
                  'type': 'moe.crafty.matrix.thread_name',
                  'content': <String, dynamic>{},
                  'sender': '@previous:localhost',
                  'origin_server_ts': i,
                  'unsigned': {
                    'redacted_because': {'type': 'm.room.redaction'},
                  },
                },
            ],
            'next_batch': '$cursor${offset + 20}',
          });
          return;
        }
        if (offset == 100) {
          completedNameHistoryWalks++;
          final query = Map.of(target.queryParameters)..remove('from');
          target = target.replace(queryParameters: query);
        }
      }
      if (sync && syncTimelineLimit != null) {
        final query = Map<String, List<String>>.from(target.queryParametersAll);
        final definition = (jsonDecode(query['filter']?.first ?? '{}') as Map)
            .cast<String, dynamic>();
        final room = (definition['room'] ??= <String, dynamic>{}) as Map;
        final timeline = (room['timeline'] ??= <String, dynamic>{}) as Map;
        timeline['limit'] = syncTimelineLimit;
        query['filter'] = [jsonEncode(definition)];
        target = target.replace(queryParameters: query);
        filteredSyncRequests++;
      }
      final forwarded = await client.openUrl(request.method, target);
      forwarded.followRedirects = false;
      request.headers.forEach((key, values) {
        if (!{
          'host',
          'connection',
          'transfer-encoding',
          'content-length',
        }.contains(key.toLowerCase())) {
          forwarded.headers.set(key, values);
        }
      });
      forwarded.contentLength = body.length;
      if (body.isNotEmpty) forwarded.add(body);
      final upstreamResponse = await forwarded.close().timeout(
        const Duration(seconds: 40),
      );
      var data = await readBounded(
        upstreamResponse,
        64 * 1024 * 1024,
      ).timeout(const Duration(seconds: 40));
      if (sync && upstreamResponse.statusCode == 200) {
        final joined =
            ((jsonDecode(utf8.decode(data)) as Map)['rooms'] as Map?)?['join']
                as Map?;
        for (final room in joined?.values ?? const []) {
          if ((room as Map)['timeline']?['limited'] == true) {
            limitedSyncBatches++;
          }
        }
      }
      final download = path.contains('/download/') && path.contains('/media/');
      if (download && oversizeNextDownload) {
        oversizeNextDownload = false;
        response.statusCode = 200;
        response.contentLength = 17 * 1024 * 1024;
        final socket = await response.detachSocket(writeHeaders: true);
        await socket.flush();
        await socket.close();
        return;
      }
      if (download && chunkedOversizeNextDownload) {
        chunkedOversizeNextDownload = false;
        response.statusCode = 200;
        response.bufferOutput = false;
        final chunk = Uint8List(65536)..fillRange(0, 65536, 120);
        for (var i = 0; i < 257; i++) {
          response.add(chunk);
          await response.flush();
        }
        await response.close();
        return;
      }
      if (download && corruptNextDownload && data.isNotEmpty) {
        corruptNextDownload = false;
        data[0] ^= 1;
      }
      if (path == '/.well-known/matrix/client' &&
          upstreamResponse.statusCode == 200) {
        final discovery = (jsonDecode(utf8.decode(data)) as Map)
            .cast<String, dynamic>();
        discovery['m.homeserver'] = {'base_url': url};
        data = Uint8List.fromList(utf8.encode(jsonEncode(discovery)));
      }
      if (path == '/_matrix/client/v3/login' &&
          upstreamResponse.statusCode == 200) {
        final login = (jsonDecode(utf8.decode(data)) as Map)
            .cast<String, dynamic>();
        if (login['well_known'] is Map) {
          login['well_known']['m.homeserver'] = {'base_url': url};
        }
        data = Uint8List.fromList(utf8.encode(jsonEncode(login)));
      }
      final success =
          upstreamResponse.statusCode >= 200 &&
          upstreamResponse.statusCode < 300;
      if (upload && success && holdNextUpload) {
        holdNextUpload = false;
        acceptedUpload.set();
        try {
          await releaseUpload.wait(timeout: const Duration(seconds: 30));
        } on TimeoutException {
          /* Deliberately lose the acknowledgement. */
        }
      }
      final send = path.contains('/send/m.room.encrypted/');
      final reaction = path.contains('/send/m.reaction/');
      if (send) sendTransactions.add(path.split('/').last);
      if (reaction) reactionTransactions.add(path.split('/').last);
      if ((send || reaction) && success && holdNextSend) {
        holdNextSend = false;
        acceptedSend.set();
        try {
          await releaseSend.wait(timeout: const Duration(seconds: 30));
        } on TimeoutException {
          /* Deliberately lose the acknowledgement. */
        }
      }
      if (sync && holdSyncResponses) {
        await releaseSync.wait(timeout: const Duration(seconds: 30));
      }
      if (!online) return;
      response.statusCode = upstreamResponse.statusCode;
      upstreamResponse.headers.forEach((key, values) {
        if (!{
          'connection',
          'transfer-encoding',
          'content-length',
        }.contains(key.toLowerCase())) {
          response.headers.set(key, values);
        }
      });
      response.contentLength = data.length;
      response.add(data);
      await response.close();
    } finally {
      _connections.remove(connection);
      client.close(force: true);
    }
  }

  Future<void> setOnline(bool value) async {
    online = value;
    if (!value) {
      await Future.wait(
        _connections.toList().map((connection) => connection.interrupt()),
      );
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    releaseUpload.set();
    releaseSend.set();
    releaseSync.set();
    _signingPassword = null;
    _signingUser = null;
    _signingSessions.clear();
    await setOnline(false);
    await http.close(force: true);
    await _requests.cancel();
  }
}
