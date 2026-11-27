import 'fixture_credentials.dart';
import 'fixture_store.dart';

// Local performance entry point: normal Flutter binding, real encrypted SDK.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show FrameTiming;

import '../app/native_widgets.dart';

import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../core/chat_controller.dart';
import '../core/native_backend.dart';
import '../platform/desktop_services.dart';
import '../platform/session_vault.dart';

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final config = await fixtureEnvironment(profileFixture: true);
  final server = config['BLOAT_TEST_SERVER'] ?? '';
  if (config['BLOAT_IDLE_PROBE'] != '1' || !validFixtureServer(server)) {
    throw StateError(
      'Run tool/profile_matrix_idle.sh with isolated local accounts.',
    );
  }
  final run = config['BLOAT_TEST_RUN']!;
  final root = await FixtureStore.idle.prepare(
    await getApplicationSupportDirectory(),
    run,
    launchScope: config['BLOAT_TEST_LAUNCH_SCOPE'],
  );
  final vault = SessionVault(namespace: 'bloat.idle.$run');
  NativeBackend? backend;
  ChatController? controller;
  var failed = false;
  var frames = 0;
  var maxBuildMicros = 0;
  void timing(List<FrameTiming> values) {
    frames += values.length;
    for (final value in values) {
      if (value.buildDuration.inMicroseconds > maxBuildMicros) {
        maxBuildMicros = value.buildDuration.inMicroseconds;
      }
    }
  }

  Future<void> until(bool Function() predicate) async {
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (!predicate()) {
      if (DateTime.now().isAfter(end)) {
        throw StateError('Idle probe did not reach encrypted chat.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  try {
    backend = await NativeBackend.login(
      homeserver: server,
      username: 'alice',
      password: config['BLOAT_TEST_PASSWORD']!,
      vault: vault,
      storageRoot: root,
    );
    runApp(BloatApp(initialBackend: backend));
    void visit(Element element) {
      if (element.widget case final DesktopShell shell) {
        controller = shell.controller;
      }
      element.visitChildElements(visit);
    }

    await until(() {
      final rootElement = binding.rootElement;
      if (rootElement != null) visit(rootElement);
      return controller != null && controller!.rooms.value.isNotEmpty;
    });
    await backend.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
    await controller!.selectRoom(
      controller!.rooms.value.firstWhere(
        (r) => r.id == config['BLOAT_TEST_ROOM'],
      ),
    );
    await until(
      () => controller!.timeline.value.messages.any(
        (m) =>
            m.body.startsWith('Local encrypted') ||
            m.body.startsWith('Idle fixture'),
      ),
    );
    debugPrint('BLOAT_IDLE_PREPARED ${jsonEncode({'pid': pid})}');
    await const DesktopServices().invoke<void>('showWindow');
    FocusManager.instance.primaryFocus?.unfocus();
    await Future<void>.delayed(const Duration(seconds: 30));
    final native = await const DesktopServices().status();
    if (!native.focused) {
      throw StateError(
        'Idle probe requires the measured window in the foreground.',
      );
    }
    binding.addTimingsCallback(timing);
    final start = DateTime.now().toUtc();
    debugPrint(
      'BLOAT_IDLE_START ${jsonEncode({'pid': pid, 'start': start.toIso8601String(), 'binding': 'WidgetsFlutterBinding', 'rooms': controller!.rooms.value.length, 'native_focused': native.focused})}',
    );
    final seconds = int.tryParse(config['BLOAT_IDLE_SECONDS'] ?? '') ?? 300;
    await Future<void>.delayed(Duration(seconds: seconds));
    binding.removeTimingsCallback(timing);
    debugPrint(
      'BLOAT_IDLE_END ${jsonEncode({'pid': pid, 'end': DateTime.now().toUtc().toIso8601String(), 'seconds': seconds, 'frames': frames, 'max_build_micros': maxBuildMicros})}',
    );
  } catch (error) {
    failed = true;
    debugPrint('Idle probe failed: $error');
  } finally {
    binding.removeTimingsCallback(timing);
    runApp(const SizedBox.shrink());
    await controller?.dispose();
    await backend?.logout();
    if (backend != null) {
      await vault.deleteArchivedStoreKey(backend.notificationAccountId);
    }
    await vault.delete();
    if (await Directory(root).exists()) {
      await Directory(root).delete(recursive: true);
    }
  }
  exit(failed ? 1 : 0);
}
