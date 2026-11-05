import 'fixture_credentials.dart';

// Private real-OS fixture. Built explicitly by tool/test_notification_lifecycle.sh.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app/native_widgets.dart';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../core/chat_controller.dart';
import '../core/native_backend.dart';
import '../core/models.dart';
import '../platform/desktop_services.dart';
import '../platform/session_vault.dart';

const _configKey = 'bloat.notification-lifecycle.active.v1';
const _storage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  const desktop = DesktopServices();
  final env = await fixtureEnvironment();
  Map<String, dynamic>? config;
  NativeBackend? backend;
  ChatController? controller;
  DesktopShell? shell;
  SessionVault? vault;
  String? root;
  Future<void> until(bool Function() check) async {
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!check()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Notification lifecycle stage timed out.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<Map> control(Map<String, Object> value) async {
    final client = HttpClient();
    try {
      final request = await client.postUrl(
        Uri.parse('${config!['server']}/__bloat_test__/room'),
      );
      request.headers.set('X-Bloat-Test-Control', config!['control']);
      request.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode(value));
      request.contentLength = bytes.length;
      request.add(bytes);
      final response = await request.close();
      if (response.statusCode != 200) {
        throw StateError('Fixture control failed.');
      }
      return jsonDecode(await utf8.decoder.bind(response).join()) as Map;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> clean() async {
    await desktop.invoke<void>('clearAll');
    await desktop.invoke<void>('account', {'id': null});
    if (config?['preferences'] case final Map preferences) {
      await desktop.savePreferences(
        NotificationPreferences.fromMap(preferences),
      );
    }
    final account = await vault?.read();
    if (backend != null) await backend.logout();
    if (account != null) await vault!.deleteArchivedStoreKey(account.storeId);
    await vault?.delete();
    if (root != null && await Directory(root).exists()) {
      await Directory(root!).delete(recursive: true);
    }
    await _storage.delete(key: _configKey);
  }

  try {
    final saved = await _storage.read(key: _configKey);
    final initial = env['BLOAT_NOTIFICATION_LIFECYCLE'] == '1';
    if (initial) {
      if (saved != null) {
        throw StateError('A prior lifecycle fixture needs cleanup.');
      }
      config = {
        'run': env['BLOAT_TEST_RUN']!,
        'server': env['BLOAT_TEST_SERVER']!,
        'control': env['BLOAT_TEST_CONTROL']!,
        'firstRoom': env['BLOAT_TEST_ROOM']!,
        'targetRoom': env['BLOAT_TEST_OTHER_ROOM']!,
        'preferences': (await desktop.status()).preferences.toMap(),
      };
    } else {
      if (saved == null) exit(2);
      config = jsonDecode(saved) as Map<String, dynamic>;
    }
    if (!RegExp(r'^[a-f0-9]{16}$').hasMatch(config['run'] as String) ||
        !(config['server'] as String).startsWith('http://127.0.0.1:')) {
      throw StateError(
        'This entry point only accepts an isolated local fixture.',
      );
    }
    vault = SessionVault(
      namespace: 'bloat.notification-lifecycle.${config['run']}',
    );
    root =
        '${(await getApplicationSupportDirectory()).path}/notification-lifecycle/${config['run']}';
    if (env['BLOAT_NOTIFICATION_CLEANUP'] == '1') {
      await clean();
      exit(0);
    }
    await _storage.write(key: _configKey, value: jsonEncode(config));
    if (initial) {
      backend = await NativeBackend.login(
        homeserver: config['server'] as String,
        username: 'alice',
        password: env['BLOAT_TEST_PASSWORD']!,
        vault: vault,
        storageRoot: root,
      );
      await backend.recoverKeys(env['BLOAT_TEST_ALICE_RECOVERY']!);
      config['stage'] = 'prepared';
      await _storage.write(key: _configKey, value: jsonEncode(config));
      await backend.shutdown();
      exit(0);
    } else {
      // Exactly the normal account-restore path; this branch never selects a room.
      runApp(
        BloatApp(
          restoreSession: () =>
              NativeBackend.restore(vault: vault!, storageRoot: root),
        ),
      );
    }
    void visit(Element element) {
      if (element.widget case final DesktopShell found) {
        shell = found;
        controller = found.controller;
      }
      element.visitChildElements(visit);
    }

    await until(() {
      if (binding.rootElement case final Element element) visit(element);
      return controller != null && controller!.rooms.value.length >= 2;
    });
    backend = controller!.backend as NativeBackend;
    if (config['stage'] == 'prepared') {
      await controller!.selectRoom(
        controller!.rooms.value.firstWhere((r) => r.id == config!['firstRoom']),
      );
      await controller!.flushLocalState();
      final notices = <String>[];
      final incoming = backend.watchNotifications().listen((n) {
        if (n.roomId == config!['targetRoom']) notices.add(n.eventId);
      });
      if (!(await desktop.status()).authorized) {
        await control({'kind': 'authorize'});
        if (!(await desktop.status()).authorized) {
          throw StateError('Fixture notification permission was denied.');
        }
      }
      await shell!.notifications!.preferences(
        const NotificationPreferences(enabled: true, badge: false),
      );
      await control({'kind': 'focus', 'helper': true, 'pid': pid});
      await control({'kind': 'send'});
      await until(() => notices.isNotEmpty);
      final event = notices.last;
      final deadline = DateTime.now().add(const Duration(seconds: 30));
      var delivered = false;
      while (!delivered && DateTime.now().isBefore(deadline)) {
        final snapshot = await desktop.invoke<Map>('notificationTestState', {
          'account': backend.notificationAccountId,
        });
        final matches = (snapshot!['delivered'] as List)
            .cast<Map>()
            .where((n) => n['event'] == event)
            .toList();
        delivered = matches.isNotEmpty;
        if (delivered &&
            (matches.length != 1 ||
                matches.single['title'] != 'Bloat' ||
                matches.single['body'] != 'New message')) {
          throw StateError(
            'Private notification content or deduplication failed.',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      if (!delivered) {
        throw StateError('The OS did not retain the fixture notification.');
      }
      config.addAll({
        'event': event,
        'account': backend.notificationAccountId,
        'firstPid': pid,
        'stage': 'waiting',
      });
      await _storage.write(key: _configKey, value: jsonEncode(config));
      await incoming.cancel();
      await control({
        'kind': 'ready',
        'pid': pid,
        'private_single_notification': true,
      });
      // The host asks macOS to quit us. AppLifecycleListener flushes/shuts down.
      await Completer<void>().future;
    } else {
      await until(
        () =>
            controller!.selection.value?.id == config!['targetRoom'] &&
            controller!.notificationEvent.value == config['event'] &&
            controller!.timeline.value.focusEventId == config['event'] &&
            controller!.timeline.value.messages.any(
              (m) =>
                  m.eventId == config!['event'] && m.kind == MessageKind.text,
            ) &&
            controller!.visibility.value.messages.any(
              (m) => m.eventId == config!['event'],
            ),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      if (pid == config['firstPid'] ||
          backend.notificationAccountId != config['account'] ||
          controller!.selection.value?.id != config['targetRoom']) {
        throw StateError(
          'Cold notification restore did not preserve account and target.',
        );
      }
      runApp(const SizedBox.shrink());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await clean();
      await control({'kind': 'done', 'pid': pid, 'passed': true});
      exit(0);
    }
  } catch (error) {
    debugPrint('Notification lifecycle probe failed: ${error.runtimeType}');
    if (config != null) {
      try {
        await control({
          'kind': 'done',
          'pid': pid,
          'passed': false,
          'error': error.runtimeType.toString(),
        });
      } catch (_) {}
    }
    try {
      await clean();
    } catch (_) {}
    exit(1);
  }
}
