import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'matrix_oauth_fixture.dart';
import 'matrix_process_tests.dart';
import 'native_desktop_fixture.dart';
import 'lib/desktop_acceptance.dart';
import 'lib/native_browser_policy.dart';
import 'lib/tool_runtime.dart';

Future<void> main() => cli(
  () => withDesktopBuildLock(() async {
    final build = await buildHost(), executable = await buildWorker();
    await withTemporaryDirectory('bloat-native-oauth-', (directory) async {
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
        final host = await NativeHost.start(
          build,
          'Bloat Native Acceptance',
          'dev.slopbot.bloat.native-browser',
        );
        final worker = await Worker.start(executable);
        try {
          final url = await worker.call(
            'browser_begin',
            args: {
              'server': provider.server.url,
              'path': '$directory/store',
              'secret': randomHex(32),
              'client_id': provider.clientId,
            },
          );
          final pending = host.begin(
            'authentication.start',
            arguments: {
              'url': url,
              'callback': 'dev.slopbot.bloat:/auth/callback',
            },
          );
          final watch = Stopwatch()..start();
          final stages = <Object?>[];
          Map<String, dynamic> action = {};
          while (!pending.completed &&
              watch.elapsed < const Duration(seconds: 90)) {
            action = await host.ui(
              arguments: {'origins': origins, 'password': provider.password},
            );
            if (action['acted'] == true) {
              stages.add(action['stage']);
              stdout.writeln('Native browser action: ${action['stage']}');
            }
            await Future<void>.delayed(const Duration(milliseconds: 300));
          }
          requireTool(pending.completed, 'Native browser exceeded 90 seconds.');
          final callback = await pending.future;
          requireTool(
            !callback.containsKey('error'),
            'Native browser: ${callback['error']}',
          );
          await worker.call(
            'browser_finish',
            args: {'callback': callback['value']},
          );
          requireTool(
            object(await worker.call('whoami'))['user'] == '@alice:bloat.oauth',
            'Native browser restored the wrong account.',
          );
          final cancel = host.begin(
            'authentication.start',
            arguments: {
              'url': url,
              'callback': 'dev.slopbot.bloat:/auth/callback',
            },
          );
          await Future<void>.delayed(const Duration(milliseconds: 500));
          await host.call('authentication.cancel');
          requireTool(
            (await cancel.future.timeout(
                  const Duration(seconds: 10),
                ))['error'] ==
                'cancelled',
            'Native browser cancellation did not resolve.',
          );
          stdout.writeln(
            jsonEncode({
              'passed': true,
              'real_mas': true,
              'native_browser': true,
              'sdk_account_verified': true,
              'native_cancel': true,
              'ui_stages': stages,
            }),
          );
        } finally {
          await worker.close();
          await host.close();
        }
      } finally {
        await provider.close();
      }
    });
  }),
);
