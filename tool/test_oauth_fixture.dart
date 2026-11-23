// Adversarial provider ownership/cleanup tests with disposable Dart children.
// No full identity provider, accounts, Keychain, GUI, or external endpoints.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/tool_runtime.dart';
import 'matrix_oauth_fixture.dart';

class _Child {
  _Child(this.process, this.output, this.errors);
  final Process process;
  final Future<void> output, errors;

  Future<void> close() async {
    process.kill();
    await process.exitCode.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
    await Future.wait([output, errors]);
  }
}

void main() {
  late Directory root;
  late File source;
  setUp(() async {
    ensurePrivateUmask();
    root = await Directory.systemTemp.createTemp('bloat-oauth-ownership-test-');
    addTearDown(() => root.delete(recursive: true));
    source = File('${root.path}/provider.dart');
    await source.writeAsString(r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  if (args.first == 'delayed-bind') {
    await Future<void>.delayed(const Duration(milliseconds:600));
    try { await HttpServer.bind(InternetAddress.loopbackIPv4,int.parse(args[1])); }
    on SocketException { exit(23); }
    exit(24);
  }
  final config = jsonDecode(await File(args[1]).readAsString()) as Map;
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4,0);
  final base = 'http://127.0.0.1:${server.port}/';
  final issuer = '${base}issuer/${config['nonce']}';
  stdout.writeln(jsonEncode({'base':base,'issuer':issuer}));
  server.listen((request)async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({'issuer':issuer}));
    await request.response.close();
  });
}
''');
  });

  Future<_Child> child(
    List<String> arguments, {
    void Function(String)? onLine,
  }) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      [source.path, ...arguments],
      environment: {
        if (Platform.isWindows)
          'SystemRoot': Platform.environment['SystemRoot']!,
      },
      includeParentEnvironment: false,
    );
    final output = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .forEach((line) => onLine?.call(line));
    final errors = process.stderr.drain<void>();
    final owned = _Child(process, output, errors);
    addTearDown(owned.close);
    await process.stdin.close();
    return owned;
  }

  Future<({_Child child, String base, String issuer})> freshChild() async {
    final config = File('${root.path}/${secureHex(8)}.json');
    await writePrivate(config, jsonEncode({'nonce': secureHex(16)}));
    final ready = Completer<Map<String, dynamic>>();
    final owned = await child(
      ['owned', config.path],
      onLine: (line) {
        if (!ready.isCompleted) {
          ready.complete(jsonDecode(line) as Map<String, dynamic>);
        }
      },
    );
    final info = await ready.future.timeout(const Duration(seconds: 5));
    return (
      child: owned,
      base: info['base'] as String,
      issuer: info['issuer'] as String,
    );
  }

  test(
    'an unrelated old issuer cannot hide delayed owned bind failure',
    () async {
      final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => other.close(force: true));
      final base = 'http://127.0.0.1:${other.port}/';
      var hits = 0;
      other.listen((request) async {
        hits++;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'issuer': base}));
        await request.response.close();
      });
      final owned = await child(['delayed-bind', '${other.port}']);
      await expectLater(
        waitForIdentityProvider(
          owned.process,
          base,
          '.well-known/openid-configuration',
          expectedIssuer: '${base}issuer/${secureHex(16)}',
          timeout: const Duration(seconds: 4),
        ),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'cause',
            contains('exited'),
          ),
        ),
      );
      expect(hits, greaterThan(0));
      expect(await owned.process.exitCode, 23);
    },
  );

  test('the live owned child with its fresh configured issuer becomes ready', () async {
    final owned = await freshChild();
    await waitForIdentityProvider(
      owned.child.process,
      owned.base,
      '.well-known/openid-configuration',
      expectedIssuer: owned.issuer,
      timeout: const Duration(seconds: 3),
    );
    // A successful probe must leave the owned provider running for actual auth.
    expect(owned.child.process.kill(), isTrue);
  });

  test(
    'a matching discovery reply after child exit cannot establish readiness',
    () async {
      final owned = await freshChild();
      final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => other.close(force: true));
      other.listen((request) async {
        owned.child.process.kill();
        await owned.child.process.exitCode;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({'issuer': owned.issuer}));
        await request.response.close();
      });
      await expectLater(
        waitForIdentityProvider(
          owned.child.process,
          'http://127.0.0.1:${other.port}/',
          '.well-known/openid-configuration',
          expectedIssuer: owned.issuer,
          timeout: const Duration(seconds: 3),
        ),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'cause',
            contains('exited'),
          ),
        ),
      );
    },
  );

  test('a failed provider spawn closes the actual private log sink', () async {
    // The standalone JIT helper can inspect this private failure path using
    // mirrors, while the Flutter workspace's analyzer has no dart:mirrors SDK.
    // It captures and closes the actual IOSink, including on regression/failure.
    final helper = File('${root.path}/failed_spawn.dart');
    await helper.writeAsString(
      "import 'dart:async'; import 'dart:convert'; import 'dart:io'; import 'dart:mirrors';\n"
      'import ${jsonEncode(repoRoot.uri.resolve('tool/matrix_oauth_fixture.dart').toString())};\n'
      r'''
Future<void> main(List<String> args) async {
  final fixture = await DelegatedAuthServer.create(Directory(args.single));
  final mirror = reflect(fixture);
  final library = reflectClass(DelegatedAuthServer).owner as LibraryMirror;
  Symbol private(String name) => MirrorSystem.getSymbol(name, library);
  IOSink? log;
  var rejected = false, closed = false;
  try {
    final spawn = mirror.invoke(private('_spawn'), [[args.single+'/missing-provider']]).reflectee as Future<void>;
    log = mirror.getField(private('_identityLog')).reflectee as IOSink;
    try { await spawn; } on ProcessException { rejected = true; }
    try { await log.done.timeout(const Duration(seconds:2)); closed = true; }
    on TimeoutException { /* Report the regression after releasing the actual sink. */ }
    await fixture.close();
    stdout.writeln(jsonEncode({'spawn_rejected':rejected,'log_closed':closed}));
  } finally {
    await log?.close();
    await fixture.close();
  }
}
''',
    );
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        '--packages=${repoRoot.path}/.dart_tool/package_config.json',
        helper.path,
        root.path,
      ],
      environment: {
        if (Platform.isWindows)
          'SystemRoot': Platform.environment['SystemRoot']!,
      },
      includeParentEnvironment: false,
    ).timeout(const Duration(seconds: 15));
    expect(result.exitCode, 0);
    expect(jsonDecode(result.stdout as String), {
      'spawn_rejected': true,
      'log_closed': true,
    });
  });
}
