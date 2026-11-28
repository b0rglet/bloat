// A Matrix push gateway for Bloat's Android UnifiedPush emulator test. It runs
// next to the disposable homeserver, answers UnifiedPush's gateway check, and
// hands every notification to the push test distributor
// (tool/android/push_test_distributor) on the device through adb, as a
// distributor's server would over its own connection.
//
//   dart tool/android_push_gateway.dart ADB [PORT]
//
// prints "PORT <port>" and serves on 127.0.0.1 until SIGINT or SIGTERM. The
// homeserver must allow requests to loopback (ip_range_denylist: []).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

const notifyPath = '/_matrix/push/v1/notify';
final _token = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

class AndroidPushGateway {
  AndroidPushGateway._(this._server, this._deliver);
  final HttpServer _server;
  final Future<bool> Function(String token, List<int> body) _deliver;
  final _notifications = StreamController<Map<String, Object?>>.broadcast();
  final _steps = StreamController<String>.broadcast();
  static final _step = RegExp(r'^/test/([a-z]{1,32})$');

  int get port => _server.port;

  /// Each notification the homeserver posted, after delivery was attempted.
  Stream<Map<String, Object?>> get notifications => _notifications.stream;

  /// Host actions the device test asks for with `GET /test/<step>`.
  Stream<String> get steps => _steps.stream;

  static Future<AndroidPushGateway> start({
    required Future<bool> Function(String token, List<int> body) deliver,
    int port = 0,
  }) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, port);
    final gateway = AndroidPushGateway._(server, deliver);
    server.listen(gateway._handle);
    return gateway;
  }

  /// Delivers through `adb shell am broadcast` to the test distributor.
  static Future<bool> Function(String, List<int>) adb(String executable) =>
      (token, body) async {
        final result = await Process.run(executable, [
          'shell',
          'am',
          'broadcast',
          '-n',
          'dev.slopbot.bloat.pushtest/.DistributorReceiver',
          '-a',
          'dev.slopbot.bloat.pushtest.DELIVER',
          '--es',
          'token',
          token,
          '--es',
          'body',
          base64.encode(body),
        ]);
        return result.exitCode == 0;
      };

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    try {
      final step = _step.firstMatch(request.uri.path)?.group(1);
      if (step != null) {
        // The device test asks the host for an action it cannot take itself,
        // such as pressing Home; its own prints reach only the test runner.
        _steps.add(step);
        response.statusCode = HttpStatus.noContent;
      } else if (request.uri.path != notifyPath) {
        response.statusCode = HttpStatus.notFound;
      } else if (request.method == 'GET') {
        // UnifiedPush's discovery: this server relays Matrix notifications.
        response.headers.contentType = ContentType.json;
        response.write(
          jsonEncode({
            'unifiedpush': {'gateway': 'matrix'},
          }),
        );
      } else if (request.method == 'POST') {
        final body = await request.fold<List<int>>(
          [],
          (all, part) => all..addAll(part),
        );
        final notification =
            (jsonDecode(utf8.decode(body)) as Map)['notification'] as Map;
        final rejected = <String>[];
        for (final device in notification['devices'] as List) {
          final pushkey = (device as Map)['pushkey'] as String;
          final token = Uri.parse(pushkey).pathSegments.last;
          if (!_token.hasMatch(token) || !await _deliver(token, body)) {
            rejected.add(pushkey);
          }
        }
        _notifications.add(Map<String, Object?>.from(notification));
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode({'rejected': rejected}));
      } else {
        response.statusCode = HttpStatus.methodNotAllowed;
      }
    } on FormatException {
      response.statusCode = HttpStatus.badRequest;
    } finally {
      await response.close();
    }
  }

  Future<void> close() async {
    await _server.close(force: true);
    await _notifications.close();
    await _steps.close();
  }
}

Future<void> main(List<String> args) async {
  if (args.isEmpty || args.length > 2) {
    stderr.writeln('usage: dart tool/android_push_gateway.dart ADB [PORT]');
    exitCode = 2;
    return;
  }
  final gateway = await AndroidPushGateway.start(
    deliver: AndroidPushGateway.adb(args.first),
    port: args.length == 2 ? int.parse(args[1]) : 0,
  );
  stdout.writeln('PORT ${gateway.port}');
  gateway.steps.listen((step) => stdout.writeln('STEP $step'));
  gateway.notifications.listen(
    (notification) => stdout.writeln(
      'NOTIFY event=${notification['event_id']} '
      'unread=${(notification['counts'] as Map?)?['unread']}',
    ),
  );
  await Future.any([
    ProcessSignal.sigterm.watch().first,
    ProcessSignal.sigint.watch().first,
  ]);
  await gateway.close();
}
