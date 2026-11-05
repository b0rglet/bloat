/// Real delegated OAuth across the public Dart API/manual ABI and cold processes.
library;

import 'dart:convert';
import 'dart:io';

import 'lib/oauth_probe.dart';
import 'lib/tool_runtime.dart';
import 'matrix_fixture.dart';
import 'matrix_oauth_fixture.dart';
import 'oauth_browser.dart';

Future<(int, dynamic)> providerRequest(
  Uri uri,
  SecurityContext context, {
  Map<String, String>? fields,
}) async {
  loopbackUri(uri.toString(), allowHttps: true);
  final client = HttpClient(context: context)..findProxy = (_) => 'DIRECT';
  try {
    final request = await client
        .openUrl(fields == null ? 'GET' : 'POST', uri)
        .timeout(const Duration(seconds: 10));
    request.followRedirects = false;
    if (fields != null) {
      request.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      request.add(utf8.encode(Uri(queryParameters: fields).query));
    }
    final response = await request.close().timeout(const Duration(seconds: 10));
    final bytes = await readBounded(
      response,
      1024 * 1024,
    ).timeout(const Duration(seconds: 10));
    Object? value;
    try {
      value = jsonDecode(utf8.decode(bytes));
    } catch (_) {
      throw const ToolFailure(
        'The local OAuth fixture returned malformed JSON.',
      );
    }
    return (response.statusCode, value);
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, Object>> manualOAuthAbi() async {
  final temporary = await Directory('/tmp').createTemp('bloat-dart-oauth-');
  registerToolCleanup(() async {
    if (await temporary.exists()) await temporary.delete(recursive: true);
  });
  try {
    final provider = await DelegatedAuthServer.create(
      Directory('${temporary.path}/provider'),
      tls: true,
      accessTokenTtl: 30,
    );
    registerToolCleanup(provider.close);
    try {
      await provider.start();
      await provider.register();
      final ca = provider.ca, context = provider.sslContext;
      if (ca == null ||
          context == null ||
          !await ca.exists() ||
          Uri.parse(provider.url).scheme != 'https') {
        throw const ToolFailure(
          'The manual OAuth revocation fixture must use real TLS.',
        );
      }
      final configuration = <String, dynamic>{
        'server': provider.server.url,
        'path': '${temporary.path}/store',
        'secret': secureHex(32),
        'client': provider.clientId,
        'mode': 'login',
        'ca': ca.path,
      };
      late Map<String, dynamic> saved;
      final first = await OAuthProbe.start(configuration);
      try {
        final authorization = await first.receive('authorization');
        await first.send({
          'callback': await masBrowserLogin(
            authorization['url'] as String,
            provider.password,
            sslContext: context,
          ),
        });
        saved = await first.receive('session');
        if (saved['shutdown_barrier'] != true) {
          throw const ToolFailure(
            'The public shutdown preparation did not resume.',
          );
        }
        if (saved['user'] != '@alice:bloat.oauth') {
          throw const ToolFailure('Wrong OAuth account.');
        }
        if (privateSession(saved['session'] as String)['kind'] != 'OAuth') {
          throw const ToolFailure(
            'Expected delegated OAuth, not a legacy fallback.',
          );
        }
        await first.send({'logout': false});
        await first.receive('done');
      } finally {
        await first.close();
      }
      final restore = {
        ...configuration,
        'mode': 'restore',
        'session': saved['session'],
      };
      final untrusted = await OAuthProbe.start(restore, trustCa: false);
      try {
        final kept = await untrusted.receive('session');
        await untrusted.send({'logout': true});
        if ((await untrusted.receive('error'))['category'] != 'network') {
          throw const ToolFailure(
            'Untrusted TLS did not fail at the SDK boundary.',
          );
        }
        final token = findToken(
          privateSession(kept['session'] as String),
          'access_token',
        );
        if (token == null) {
          throw const ToolFailure('The preserved session has no access token.');
        }
        await matrixRequest(
          provider.server.url,
          '/_matrix/client/v3/account/whoami',
          token: token,
        );
      } finally {
        await untrusted.close(expectedCode: 1);
      }
      late String access, refresh;
      final restored = await OAuthProbe.start(restore);
      try {
        final record = await restored.receive('session');
        if (record['shutdown_barrier'] != true) {
          throw const ToolFailure(
            'Cold-restored shutdown preparation did not resume.',
          );
        }
        if (record['device'] != saved['device']) {
          throw const ToolFailure('Cold restore changed the device.');
        }
        final state = privateSession(record['session'] as String);
        final accessValue = findToken(state, 'access_token'),
            refreshValue = findToken(state, 'refresh_token');
        if (accessValue == null || refreshValue == null) {
          throw const ToolFailure('OAuth tokens were not preserved.');
        }
        access = accessValue;
        refresh = refreshValue;
        await matrixRequest(
          provider.server.url,
          '/_matrix/client/v3/account/whoami',
          token: access,
        );
        await restored.send({'logout': true});
        await restored.receive('done');
      } finally {
        await restored.close();
      }
      var revoked = false;
      try {
        await matrixRequest(
          provider.server.url,
          '/_matrix/client/v3/account/whoami',
          token: access,
        );
      } on MatrixHttpException catch (error) {
        if (error.statusCode != 401) {
          throw const ToolFailure('Unexpected post-logout server status.');
        }
        revoked = true;
      }
      if (!revoked) {
        throw const ToolFailure('Logged-out access token is still valid.');
      }
      final issuer = Uri.parse(provider.url);
      final discovery = await providerRequest(
        Uri.parse(
          '${provider.url.replaceFirst(RegExp(r'/$'), '')}/.well-known/openid-configuration',
        ),
        context,
      );
      if (discovery.$1 != 200 || discovery.$2 is! Map) {
        throw const ToolFailure('Could not read local OAuth discovery.');
      }
      final endpoint = Uri.parse(
        (discovery.$2 as Map)['token_endpoint'] as String,
      );
      if (endpoint.origin != issuer.origin) {
        throw const ToolFailure('Token endpoint left the fixture.');
      }
      if (endpoint.scheme != 'https') {
        throw const ToolFailure(
          'Successful revocation requires the actual TLS fixture.',
        );
      }
      final reply = await providerRequest(
        endpoint,
        context,
        fields: {
          'grant_type': 'refresh_token',
          'refresh_token': refresh,
          'client_id': provider.clientId,
        },
      );
      if (reply.$1 != 400 ||
          reply.$2 is! Map ||
          (reply.$2 as Map)['error'] != 'invalid_grant') {
        throw const ToolFailure(
          'Logout did not revoke the refresh token with the expected invalid_grant response.',
        );
      }
      return {
        'passed': true,
        'manual_abi_browser_login': true,
        'fresh_process_restore': true,
        'same_device': true,
        'untrusted_tls_rejected_without_logout': true,
        'access_revoked': true,
        'refresh_revoked': true,
      };
    } finally {
      await provider.close();
    }
  } finally {
    await temporary.delete(recursive: true);
  }
}

Future<void> main(List<String> arguments) async {
  await toolMain(() async {
    if (arguments.length == 1 && {'--help', '-h'}.contains(arguments.single)) {
      stdout.writeln('Usage: dart tool/test_oauth_manual_abi.dart');
      return;
    }
    if (arguments.isNotEmpty) {
      throw const ToolFailure(
        'Usage: dart tool/test_oauth_manual_abi.dart',
        exitCode: 2,
      );
    }
    stdout.writeln(jsonEncode(await manualOAuthAbi()));
  });
}
