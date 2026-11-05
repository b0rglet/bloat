/// HTTP-only browser driver for real loopback login/consent/registration forms.
library;

import 'dart:convert';
import 'dart:io';

import 'package:html/parser.dart' as html;

import 'matrix_fixture.dart';

const browserCallback = 'dev.slopbot.bloat:/auth/callback';

class OAuthBrowserFailure implements Exception {
  const OAuthBrowserFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class BrowserPage {
  BrowserPage(this.url, this.body);
  final Uri url;
  final String body;
}

class _BrowserCookie {
  _BrowserCookie(this.value, this.path, this.expires);
  final Cookie value;
  final String path;
  final DateTime? expires;

  bool matches(String requestPath, DateTime now) =>
      (expires == null || expires!.isAfter(now)) &&
      (requestPath == path ||
          requestPath.startsWith(path) &&
              (path.endsWith('/') || requestPath[path.length] == '/'));
}

class LoopbackBrowser {
  LoopbackBrowser({SecurityContext? sslContext})
    : client = HttpClient(context: sslContext),
      allowHttps = sslContext != null {
    client.findProxy = (_) => 'DIRECT';
  }
  final HttpClient client;
  final bool allowHttps;
  final _cookies = <String, _BrowserCookie>{};
  String? callback;
  void _local(Uri uri) {
    loopbackUri(uri.toString(), allowHttps: allowHttps);
  }

  Future<BrowserPage> open(String url, {Map<String, String>? fields}) async {
    var target = Uri.parse(url);
    var method = fields == null ? 'GET' : 'POST';
    var body = fields == null
        ? null
        : utf8.encode(Uri(queryParameters: fields).query);
    for (var hop = 0; hop < 12; hop++) {
      if (target.toString().startsWith('$browserCallback?')) {
        callback = target.toString();
        return BrowserPage(target, '');
      }
      _local(target);
      final request = await client
          .openUrl(method, target)
          .timeout(const Duration(seconds: 30));
      request.followRedirects = false;
      final now = DateTime.now();
      final cookies =
          _cookies.values
              .where(
                (cookie) => cookie.matches(
                  target.path.isEmpty ? '/' : target.path,
                  now,
                ),
              )
              .toList()
            ..sort((a, b) => b.path.length.compareTo(a.path.length));
      // Secure cookies are relaxed only for this IPv4-loopback HTTP driver,
      // matching the old fixture. Production browser settings are untouched.
      if (cookies.isNotEmpty) {
        request.headers.set(
          HttpHeaders.cookieHeader,
          cookies.map((c) => '${c.value.name}=${c.value.value}').join('; '),
        );
      }
      if (body != null) {
        request.headers.contentType = ContentType(
          'application',
          'x-www-form-urlencoded',
        );
        request.add(body);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 30),
      );
      final received = DateTime.now();
      for (final cookie in response.cookies) {
        final domain = cookie.domain?.replaceFirst(RegExp(r'^\.'), '');
        if (domain != null && domain.isNotEmpty && domain != '127.0.0.1') {
          throw const OAuthBrowserFailure(
            'A fixture cookie left IPv4 loopback.',
          );
        }
        var path = cookie.path;
        if (path == null || !path.startsWith('/')) {
          final slash = target.path.lastIndexOf('/');
          path = slash <= 0 ? '/' : target.path.substring(0, slash);
        }
        var expires = cookie.expires;
        final maxAge = cookie.maxAge;
        if (maxAge != null) {
          // Max-Age takes precedence over Expires, including immediate deletion.
          final maximum = DateTime.utc(9999, 12, 31, 23, 59, 59);
          expires = maxAge <= 0
              ? received
              : maxAge >= maximum.difference(received).inSeconds
              ? maximum
              : received.add(Duration(seconds: maxAge));
        }
        final key = '$path:${cookie.name}';
        if (expires != null && !expires.isAfter(received)) {
          _cookies.remove(key);
        } else {
          _cookies[key] = _BrowserCookie(cookie, path, expires);
        }
      }
      final bytes = await readBounded(
        response,
        2 * 1024 * 1024,
      ).timeout(const Duration(seconds: 30));
      final location = response.headers.value(HttpHeaders.locationHeader);
      if ({301, 302, 303, 307, 308}.contains(response.statusCode) &&
          location != null) {
        target = target.resolve(location);
        if (response.statusCode == 303 ||
            ((response.statusCode == 301 || response.statusCode == 302) &&
                method == 'POST')) {
          method = 'GET';
          body = null;
        }
        continue;
      }
      if (response.statusCode >= 400) {
        throw OAuthBrowserFailure(
          'Provider browser request returned HTTP ${response.statusCode}.',
        );
      }
      return BrowserPage(target, utf8.decode(bytes, allowMalformed: true));
    }
    throw const OAuthBrowserFailure(
      'Provider browser redirect limit exceeded.',
    );
  }

  void close() => client.close(force: true);
}

class OAuthForm {
  OAuthForm(this.action, this.fields, this.types);
  final String action;
  final Map<String, String> fields, types;
}

List<OAuthForm> forms(String value) =>
    html.parse(value).querySelectorAll('form').map((element) {
      final fields = <String, String>{}, types = <String, String>{};
      for (final input in element.querySelectorAll('input')) {
        final name = input.attributes['name'];
        if (name == null) continue;
        fields[name] = input.attributes['value'] ?? '';
        types[name] = input.attributes['type'] ?? 'text';
      }
      for (final button in element.querySelectorAll('button')) {
        final name = button.attributes['name'],
            value = button.attributes['value'] ?? '';
        if (name != null && !{'reject', 'deny'}.contains(value)) {
          fields[name] = value;
        }
      }
      return OAuthForm(element.attributes['action'] ?? '', fields, types);
    }).toList();

Future<String?> driveOAuth(
  String url,
  String password, {
  String username = 'alice',
  bool registering = false,
  SecurityContext? sslContext,
}) async {
  final browser = LoopbackBrowser(sslContext: sslContext);
  var request = url;
  Map<String, String>? fields;
  final stages = <Map<String, dynamic>>[];
  try {
    for (var step = 0; step < 8; step++) {
      final response = await browser.open(request, fields: fields);
      if (browser.callback != null) return browser.callback;
      final available = forms(response.body);
      stages.add({
        'path': response.url.path.replaceAll(
          RegExp(r'/steps/[^/]+'),
          '/steps/[redacted]',
        ),
        'fields': available.map((f) => f.types.keys.toList()..sort()).toList(),
      });
      if (registering &&
          (response.url.path
                  .replaceFirst(RegExp(r'/$'), '')
                  .startsWith('/account') ||
              response.url.path == '/' && stages.length > 1)) {
        return null;
      }
      final callback = html
          .parse(response.body)
          .querySelectorAll('a')
          .map((e) => e.attributes['href'])
          .whereType<String>()
          .where((s) => s.startsWith('$browserCallback?'))
          .firstOrNull;
      if (callback != null) return callback;
      if (available.isEmpty) {
        throw const OAuthBrowserFailure(
          'The provider browser flow has no supported form.',
        );
      }
      var form =
          available.where((f) => f.types.containsKey('password')).firstOrNull ??
          available.where((f) => f.action.isEmpty).firstOrNull ??
          available.first;
      if (registering && form.types.values.contains('email')) {
        form =
            available
                .where((f) => !f.types.values.contains('email'))
                .firstOrNull ??
            form;
      }
      fields = Map.of(form.fields);
      for (final entry in form.types.entries) {
        if (entry.value == 'password') {
          fields[entry.key] = password;
        } else if (entry.key == 'username') {
          fields[entry.key] = username;
        } else if (entry.key == 'display_name') {
          fields[entry.key] = 'Local fixture';
        } else if (entry.value == 'checkbox') {
          fields[entry.key] = 'on';
        }
      }
      final target = response.url.resolve(form.action);
      loopbackUri(target.toString(), allowHttps: sslContext != null);
      request = target.toString();
    }
    throw OAuthBrowserFailure(
      'The provider browser flow exceeded its form limit: ${jsonEncode(stages)}',
    );
  } finally {
    browser.close();
  }
}

Future<String> masBrowserLogin(
  String url,
  String password, {
  String username = 'alice',
  SecurityContext? sslContext,
}) async {
  final callback = await driveOAuth(
    url,
    password,
    username: username,
    sslContext: sslContext,
  );
  if (callback == null) {
    throw const OAuthBrowserFailure(
      'Provider sign-in did not return a native callback.',
    );
  }
  return callback;
}

Future<void> registerUser(
  String base,
  String username,
  String password, {
  SecurityContext? sslContext,
}) async {
  await driveOAuth(
    Uri.parse(base).resolve('register').toString(),
    password,
    username: username,
    registering: true,
    sslContext: sslContext,
  );
}

Future<String> browserLogin(String url, String password) =>
    masBrowserLogin(url, password);
