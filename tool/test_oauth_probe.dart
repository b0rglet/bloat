import 'dart:io';

import 'package:test/test.dart';

import 'lib/oauth_probe.dart';
import 'lib/tool_runtime.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bloat-oauth-protocol-');
  });
  tearDown(() => root.delete(recursive: true));
  Future<File> script(String name, String source) async =>
      File('${root.path}/$name.dart').writeAsString(source);
  test('private session parsing and token lookup never include malformed records in failures', () {
    expect(
      findToken({
        'kind': 'OAuth',
        'session': {
          'tokens': {
            'access_token': 'synthetic-access',
            'refresh_token': 'synthetic-refresh',
          },
        },
      }, 'refresh_token'),
      'synthetic-refresh',
    );
    const malformed = '{synthetic-private-token';
    expect(
      () => privateSession(malformed),
      throwsA(
        isA<ToolFailure>().having(
          (e) => e.message,
          'message',
          isNot(contains(malformed)),
        ),
      ),
    );
  });
  test('private child protocol ignores startup output and carries JSON over owned pipes', () async {
    final child = await script('child', r'''
import 'dart:async'; import 'dart:convert'; import 'dart:io';
Future<void> main() async {
 final input = StreamIterator(stdin.transform(utf8.decoder).transform(const LineSplitter()));
 await input.moveNext(); final config = jsonDecode(input.current) as Map;
 stdout.writeln('startup text'); stderr.writeln('synthetic diagnostic must remain private');
 stdout.writeln(jsonEncode({'stage':'authorization','url':'http://127.0.0.1/authorize','ca':Platform.environment['BLOAT_MATRIX_TEST_CA']}));
 await input.moveNext(); final callback = jsonDecode(input.current) as Map;
 stdout.writeln(jsonEncode({'stage':'session','session':jsonEncode({'kind':'OAuth','callback':callback['callback'],'secret':config['secret']})}));
 await input.moveNext(); stdout.writeln(jsonEncode({'stage':'done'})); await input.cancel();
}
''');
    final probe = await OAuthProbe.start(
      {'secret': 'synthetic-secret', 'ca': '/synthetic-ca.pem'},
      command: [Platform.resolvedExecutable, child.path],
    );
    final authorization = await probe.receive('authorization');
    expect(authorization['ca'], '/synthetic-ca.pem');
    await probe.send({
      'callback': 'dev.slopbot.bloat:/auth/callback?code=synthetic',
    });
    final session = privateSession(
      (await probe.receive('session'))['session'] as String,
    );
    expect(session['secret'], 'synthetic-secret');
    await probe.send({'logout': false});
    await probe.receive('done');
    await probe.close();
    await probe.close();
  });
  test(
    'unexpected child error categories cannot disclose arbitrary payloads',
    () async {
      final child = await script('error', r'''
import 'dart:async'; import 'dart:convert'; import 'dart:io';
Future<void> main() async {final input=StreamIterator(stdin.transform(utf8.decoder).transform(const LineSplitter())); await input.moveNext(); stdout.writeln(jsonEncode({'stage':'error','category':'synthetic-private-token','session':'synthetic-private-session'})); await input.cancel();}
''');
      final probe = await OAuthProbe.start(
        {},
        command: [Platform.resolvedExecutable, child.path],
      );
      await expectLater(
        probe.receive('session'),
        throwsA(
          isA<ToolFailure>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('category=protocol'),
              isNot(contains('synthetic-private')),
            ),
          ),
        ),
      );
      await probe.close();
    },
  );
  test(
    'untrusted child removes inherited as well as configured CA trust',
    () async {
      final child = await script('ca_child', r'''
import 'dart:async'; import 'dart:convert'; import 'dart:io';
Future<void> main() async {final input=StreamIterator(stdin.transform(utf8.decoder).transform(const LineSplitter())); await input.moveNext(); stdout.writeln(jsonEncode({'stage':'session','ca':Platform.environment['BLOAT_MATRIX_TEST_CA']})); await input.cancel();}
''');
      final helper = await script('ca_parent', '''
import 'dart:io';
import '${Uri.file('${repoRoot.path}/tool/lib/oauth_probe.dart')}';
Future<void> main(List<String> args) async {
 final probe=await OAuthProbe.start({'ca':'/configured-ca.pem'},trustCa:false,command:[Platform.resolvedExecutable,args.single]);
 final value=await probe.receive('session');stdout.writeln(value['ca']==null);await probe.close();
}
''');
      final result = await Process.run(
        Platform.resolvedExecutable,
        [
          '--packages=${repoRoot.path}/.dart_tool/package_config.json',
          helper.path,
          child.path,
        ],
        environment: {
          ...Platform.environment,
          'BLOAT_MATRIX_TEST_CA': '/ambient-ca.pem',
        },
        includeParentEnvironment: false,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect((result.stdout as String).trim(), 'true');
    },
  );
  test('silent children have bounded reply and shutdown deadlines', () async {
    final child = await script('silent', r'''
import 'dart:async'; import 'dart:convert'; import 'dart:io';
Future<void> main() async {stdin.listen((_){ }); Timer.periodic(const Duration(seconds: 1), (_){}); stdout.writeln(jsonEncode({'stage':'ready'})); await Completer<void>().future;}
''');
    final probe = await OAuthProbe.start(
      {},
      command: [Platform.resolvedExecutable, child.path],
    );
    await probe.receive('ready');
    await expectLater(
      probe.receive('session', timeout: const Duration(milliseconds: 30)),
      throwsA(isA<ToolFailure>()),
    );
    await expectLater(
      probe.close(
        timeout: const Duration(milliseconds: 30),
        terminationTimeout: const Duration(seconds: 2),
      ),
      throwsA(isA<ToolFailure>()),
    );
    expect(await probe.process.exitCode, isNot(0));
  });
}
