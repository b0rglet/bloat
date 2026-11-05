import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'matrix_oauth_fixture.dart';
import 'native_desktop_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/native_browser_policy.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final build = await buildHost();
    await withTemporaryDirectory('bloat-ui-oauth-', (directory) async {
      final provider = await DelegatedAuthServer.create(
        Directory('$directory/provider'),
      );
      try {
        await provider.start();
        await provider.register();
        final origins = nativeBrowserOrigins(
          issuer: provider.url,
          identityProvider: provider.upstreamUrl!,
        );
        var stopped = false, ready = false;
        final stages = <String>{};
        final driver = (() async {
          while (!stopped) {
            await Future<void>.delayed(const Duration(milliseconds: 400));
            if (stopped || !ready) continue;
            try {
              final value = await commandJson(
                [build.driver],
                input:
                    '${jsonEncode({'name': 'Bloat', 'origins': origins, 'password': provider.password})}\n',
                timeout: const Duration(seconds: 15),
              );
              if (value['acted'] == true && stages.add('${value['stage']}')) {
                stdout.writeln('Bloat browser action: ${value['stage']}');
              }
            } catch (_) {
              /* UI controls can disappear between inspections. */
            }
          }
        })();
        try {
          await fixtureRun(
            [
              'flutter',
              'test',
              'integration_test/browser_login_test.dart',
              '-d',
              'macos',
            ],
            directory: atRoot('apps/bloat'),
            environment: desktopEnvironment({
              'BLOAT_OAUTH_SERVER': provider.server.url,
              'BLOAT_OAUTH_CLIENT': provider.clientId,
              'BLOAT_OAUTH_RUN': randomHex(8),
            }),
            timeout: const Duration(seconds: 300),
            requireFlutterCompletion: true,
            onLine: (line) {
              if (line.contains('BLOAT_BROWSER_UI_READY')) ready = true;
            },
          );
          requireTool(
            stages.contains('loopback_web'),
            'Native provider login was not exercised',
          );
          stdout.writeln(
            jsonEncode({
              'passed': true,
              'real_bloat_window': true,
              'native_browser': true,
              'cancel': true,
              'isolated_keychain': true,
              'ui_stages': stages.toList()..sort(),
            }),
          );
        } finally {
          stopped = true;
          await driver;
        }
      } finally {
        await provider.close();
      }
    });
  }),
);
