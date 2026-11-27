import 'fixture_credentials.dart';

// Isolated fresh-process startup measurement. Never reads the production vault.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app/native_widgets.dart';

import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../core/chat_controller.dart';
import '../core/native_backend.dart';
import '../platform/session_vault.dart';
import '../platform/desktop_services.dart';

Future<void> main() async {
  final watch = Stopwatch()..start();
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final config = await fixtureEnvironment(profileFixture: true);
  final server = config['BLOAT_TEST_SERVER'] ?? '';
  if (config['BLOAT_STARTUP_PROBE'] != '1' || !validFixtureServer(server)) {
    throw StateError('Use the isolated startup profiler.');
  }
  final run = config['BLOAT_TEST_RUN']!;
  final root =
      '${(await getApplicationSupportDirectory()).path}/startup-probe/$run';
  final vault = SessionVault(namespace: 'bloat.startup.$run');
  final mode = config['BLOAT_STARTUP_MODE']!;
  NativeBackend? backend;
  ChatController? controller;
  var failed = false;
  Future<void> until(bool Function() predicate) async {
    final end = DateTime.now().add(const Duration(seconds: 120));
    while (!predicate()) {
      if (DateTime.now().isAfter(end)) {
        throw StateError('Startup fixture timed out.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  void visit(Element element) {
    if (element.widget case final DesktopShell shell) {
      controller = shell.controller;
    }
    element.visitChildElements(visit);
  }

  try {
    if (mode == 'cleanup') {
      backend = await NativeBackend.restore(vault: vault, storageRoot: root);
      if (backend != null) {
        final id = backend.notificationAccountId;
        await backend.logout();
        await vault.deleteArchivedStoreKey(id);
      }
      await vault.delete();
      if (await Directory(root).exists()) {
        await Directory(root).delete(recursive: true);
      }
      debugPrint('BLOAT_STARTUP_CLEANED');
      exit(0);
    }
    await const DesktopServices().invoke<void>('showWindow');
    if (mode == 'prepare') {
      backend = await NativeBackend.login(
        homeserver: server,
        username: 'alice',
        password: config['BLOAT_TEST_PASSWORD']!,
        vault: vault,
        storageRoot: root,
      );
      runApp(BloatApp(initialBackend: backend));
    } else if (mode == 'restore') {
      runApp(
        BloatApp(
          restoreSession: () async => backend = await NativeBackend.restore(
            vault: vault,
            storageRoot: root,
          ),
        ),
      );
    } else {
      throw StateError('Unknown startup fixture mode.');
    }
    final expected = int.parse(config['BLOAT_STARTUP_ROOM_COUNT']!);
    await until(() {
      final element = binding.rootElement;
      if (element != null) visit(element);
      return controller != null && controller!.rooms.value.length >= expected;
    });
    await binding.endOfFrame;
    if (mode == 'prepare') {
      await backend!.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
      final room = controller!.rooms.value.firstWhere(
        (r) => r.id == config['BLOAT_TEST_ROOM'],
      );
      await controller!.selectRoom(room);
      await until(
        () => controller!.timeline.value.messages.any(
          (m) => m.body.startsWith('Local encrypted'),
        ),
      );
      await controller!.flushLocalState();
    }
    final nativeFocused = (await const DesktopServices().status()).focused;
    debugPrint(
      'BLOAT_STARTUP_READY ${jsonEncode({'pid': pid, 'mode': mode, 'rooms': controller!.rooms.value.length, 'main_to_room_list_micros': watch.elapsedMicroseconds, 'native_focused': nativeFocused})}',
    );
  } catch (_) {
    failed = true;
    debugPrint('BLOAT_STARTUP_FAILED');
  } finally {
    runApp(const SizedBox.shrink());
    await controller?.dispose();
    await backend?.shutdown();
  }
  exit(failed ? 1 : 0);
}
