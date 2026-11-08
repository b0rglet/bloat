import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'lib/quit_auth_fixture.dart';

String initialAccount() => jsonEncode({
  'userId': '@fixture:invalid',
  'deviceId': 'fixture-device',
  'sessionJson': jsonEncode({
    'session': {'access_token': 'fixture-upstream'},
  }),
});

String refreshToken(String encoded) {
  final account = jsonDecode(encoded) as Map;
  final session = jsonDecode(account['sessionJson'] as String) as Map;
  return session['session']['user']['refresh_token'] as String;
}

Future<({int status, Map body})> refresh(
  QuitAuthFixture fixture,
  String token,
) async {
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  try {
    final request = await client.postUrl(Uri.parse('${fixture.url}/token'));
    request.headers.contentType = ContentType(
      'application',
      'x-www-form-urlencoded',
    );
    request.write(
      Uri(
        queryParameters: {
          'grant_type': 'refresh_token',
          'refresh_token': token,
        },
      ).query,
    );
    final response = await request.close();
    return (
      status: response.statusCode,
      body: jsonDecode(await utf8.decoder.bind(response).join()) as Map,
    );
  } finally {
    client.close(force: true);
  }
}

void main() {
  test(
    'strict issuer rejects consumed tokens and rotates each accepted token',
    () async {
      final fixture = await QuitAuthFixture.create(
        'http://127.0.0.1:1',
        strictRefreshTokens: true,
      );
      addTearDown(fixture.close);
      final original = refreshToken(fixture.oauthAccount(initialAccount()));
      final first = await refresh(fixture, original);
      expect(first.status, 200);
      expect((await refresh(fixture, original)).status, 400);
      final second = await refresh(
        fixture,
        first.body['refresh_token'] as String,
      );
      expect(second.status, 200);
      expect(
        first.body['refresh_token'] != second.body['refresh_token'],
        isTrue,
      );
      expect(
        (await refresh(fixture, first.body['refresh_token'] as String)).status,
        400,
      );
      expect(fixture.rejectedRefreshCalls, 2);
    },
  );

  test('default quit issuer still accepts interrupted-token reuse', () async {
    final fixture = await QuitAuthFixture.create('http://127.0.0.1:1');
    addTearDown(fixture.close);
    final original = refreshToken(fixture.oauthAccount(initialAccount()));
    expect((await refresh(fixture, original)).status, 200);
    expect((await refresh(fixture, original)).status, 200);
    expect(fixture.rejectedRefreshCalls, 0);
  });
}
