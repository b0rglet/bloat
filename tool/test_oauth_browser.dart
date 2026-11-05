import 'dart:io';

import 'package:test/test.dart';

import 'oauth_browser.dart';

void main() {
  late HttpServer server;
  late LoopbackBrowser browser;
  late String base;
  late Map<String, List<Cookie>> replies;
  late Map<String, Duration> delays;
  late Map<String, List<(String, String)>> seen;
  setUp(() async {
    replies = {};
    delays = {};
    seen = {};
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    final requests = server.listen((request) async {
      seen[request.uri.path] = [
        for (final cookie in request.cookies) (cookie.name, cookie.value),
      ];
      await Future<void>.delayed(delays[request.uri.path] ?? Duration.zero);
      request.response.cookies.addAll(replies[request.uri.path] ?? []);
      await request.response.close();
    });
    browser = LoopbackBrowser();
    addTearDown(() async {
      browser.close();
      await requests.cancel();
      await server.close(force: true);
    });
  });
  Future<void> open(String path) async {
    await browser.open('$base$path');
  }

  test(
    'zero and negative Max-Age delete a cookie despite future Expires',
    () async {
      replies['/set'] = [Cookie('session', 'synthetic')..path = '/'];
      for (final age in [0, -1]) {
        replies['/delete'] = [
          Cookie('session', 'discarded')
            ..path = '/'
            ..maxAge = age
            ..expires = DateTime.utc(2099),
        ];
        await open('/set');
        await open('/delete');
        expect(seen['/delete'], [('session', 'synthetic')]);
        await open('/after');
        expect(seen['/after'], isEmpty);
      }
    },
  );

  test(
    'positive Max-Age overrides Expires and expires relative to receipt',
    () async {
      delays['/set'] = const Duration(milliseconds: 1100);
      replies['/set'] = [
        Cookie('past', 'synthetic')
          ..maxAge = 1
          ..expires = DateTime.utc(2000),
        Cookie('future', 'synthetic')
          ..maxAge = 1
          ..expires = DateTime.utc(2099),
        Cookie('expired', 'discarded')..expires = DateTime.utc(2000),
      ];
      await open('/set');
      await open('/before');
      expect(seen['/before']!.map((value) => value.$1).toSet(), {
        'past',
        'future',
      });
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      await open('/after');
      expect(seen['/after'], isEmpty);
    },
  );

  test(
    'explicit and default paths enforce exact matches and slash boundaries',
    () async {
      replies['/account/login'] = [
        Cookie('exact', 'synthetic')..path = '/account',
        Cookie('trailing', 'synthetic')..path = '/account/',
        Cookie('default', 'synthetic'),
        Cookie('invalid', 'synthetic')..path = 'relative',
      ];
      await open('/account/login');
      await open('/account');
      expect(seen['/account']!.map((value) => value.$1).toSet(), {
        'exact',
        'default',
        'invalid',
      });
      await open('/account/child');
      expect(seen['/account/child']!.map((value) => value.$1).toSet(), {
        'exact',
        'trailing',
        'default',
        'invalid',
      });
      await open('/accounting');
      expect(seen['/accounting'], isEmpty);
      await open('/');
      expect(seen['/'], isEmpty);
    },
  );

  test(
    'expiry removes only the matching name and path, with specific paths first',
    () async {
      replies['/set'] = [
        Cookie('session', 'root')..path = '/',
        Cookie('session', 'account')..path = '/account',
      ];
      replies['/delete'] = [
        Cookie('session', '')
          ..path = '/account'
          ..maxAge = 0,
      ];
      await open('/set');
      await open('/account/before');
      expect(seen['/account/before'], [
        ('session', 'account'),
        ('session', 'root'),
      ]);
      await open('/delete');
      await open('/account/after');
      expect(seen['/account/after'], [('session', 'root')]);
      await open('');
      expect(seen['/'], [('session', 'root')]);
    },
  );
}
