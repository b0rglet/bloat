// Runs one of Bloat's Android integration tests with the notification
// permission granted.
//
// Bloat asks for Android 13's notification permission when an account with
// notifications on resumes (MobilePush.kt). The system prompt then covers the
// app, so a test that checks read focus, such as android_chat_test.dart, never
// sees its read receipt. POST_NOTIFICATIONS is a runtime permission: declaring
// it in the manifest, as Bloat does, only lets the app ask for it, and
// `flutter test` installs the app afresh for each run with `adb install -t -r`,
// which grants nothing. This runner starts `flutter test` and grants the
// permission with `adb shell pm grant` as soon as the app is installed, before
// the test signs in.
//
//   dart tool/android_integration_test.dart ADB DEVICE TEST [OPTION...]
//
// runs `flutter test TEST -d DEVICE OPTION...` in apps/bloat with the Flutter
// SDK that runs this tool and exits with its status. For example:
//
//   dart tool/android_integration_test.dart \
//     "$ANDROID_HOME/platform-tools/adb" emulator-5554 \
//     integration_test/android_chat_test.dart --flavor unifiedpush \
//     --dart-define=BLOAT_ANDROID_FIXTURE_PORT=8448
import 'dart:async';
import 'dart:io';

import 'lib/tool_runtime.dart' as runtime;

const applicationId = 'dev.slopbot.bloat';
const notificationPermission = 'android.permission.POST_NOTIFICATIONS';

/// Android 13 (API 33) made notifications a runtime permission.
const notificationPermissionApi = 33;

/// Calls [grant] every [interval] until it reports success or [done]
/// completes, and returns whether it succeeded.
Future<bool> grantOnceInstalled(
  Future<bool> Function() grant,
  Future<void> done, {
  Duration interval = const Duration(milliseconds: 250),
}) async {
  final settled = done.then<void>((_) {}, onError: (Object _) {});
  var finished = false;
  unawaited(settled.whenComplete(() => finished = true));
  while (!finished) {
    if (await grant()) return true;
    await Future.any([settled, Future<void>.delayed(interval)]);
  }
  return false;
}

Future<void> main(List<String> arguments) => runtime.toolMain(() async {
  if (arguments.length < 3) {
    throw const runtime.ToolFailure(
      'Usage: dart tool/android_integration_test.dart ADB DEVICE TEST '
      '[OPTION...]',
      exitCode: 2,
    );
  }
  final [adb, device, test, ...options] = arguments;
  // <Flutter SDK>/bin/cache/dart-sdk/bin/dart
  final sdk = File(Platform.resolvedExecutable)
      .parent
      .parent
      .parent
      .parent
      .parent;
  final flutter = File(
    '${sdk.path}/bin/${Platform.isWindows ? 'flutter.bat' : 'flutter'}',
  );
  if (!flutter.existsSync()) {
    throw const runtime.ToolFailure(
      'Run this tool with the Dart SDK bundled with Flutter.',
    );
  }
  final api = await Process.run(adb, [
    '-s',
    device,
    'shell',
    'getprop',
    'ro.build.version.sdk',
  ]);
  if (api.exitCode != 0) {
    throw runtime.ToolFailure('adb could not reach $device.');
  }
  final level = int.tryParse((api.stdout as String).trim()) ?? 0;

  final tested = runtime.runChecked([
    flutter.path,
    '--suppress-analytics',
    'test',
    test,
    '-d',
    device,
    ...options,
  ], cwd: Directory('${runtime.repoRoot.path}/apps/bloat'));
  if (level >= notificationPermissionApi) {
    unawaited(
      grantOnceInstalled(() async {
        final result = await Process.run(adb, [
          '-s',
          device,
          'shell',
          'pm',
          'grant',
          applicationId,
          notificationPermission,
        ]);
        return result.exitCode == 0;
      }, tested).then((granted) {
        if (granted) {
          stdout.writeln('Granted $notificationPermission to $applicationId.');
        }
      }),
    );
  }
  await tested;
});
