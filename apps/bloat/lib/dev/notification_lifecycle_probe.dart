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
  var stage = 'read_config';
  String? permission;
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

  Future<void> progress(String next) async {
    stage = next;
    await control({
      'kind': 'stage',
      'pid': pid,
      'stage': stage,
      'permission': ?permission,
    });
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
        'minimized': env['BLOAT_NOTIFICATION_MINIMIZED'] == '1',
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
      stage = 'cleanup';
      await clean();
      exit(0);
    }
    await _storage.write(key: _configKey, value: jsonEncode(config));
    if (initial) {
      await progress('login');
      backend = await NativeBackend.login(
        homeserver: config['server'] as String,
        username: 'alice',
        password: env['BLOAT_TEST_PASSWORD']!,
        vault: vault,
        storageRoot: root,
      );
      await progress('recover_keys');
      await backend.recoverKeys(env['BLOAT_TEST_ALICE_RECOVERY']!);
      await progress('save_prepared');
      config['stage'] = 'prepared';
      await _storage.write(key: _configKey, value: jsonEncode(config));
      await backend.shutdown();
      exit(0);
    } else {
      // Exactly the normal account-restore path; this branch never selects a room.
      await progress('restore_ui');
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
    final minimized = config['minimized'] == true;
    Map<String, Object>? nativeBeforeClick;
    Future<Map<String, Object>> windowSnapshot() async {
      final state = await desktop.invoke<Map>('notificationTestState', {
        'account': backend!.notificationAccountId,
      });
      return {
        'visible': state!['visible'] as bool,
        'focused': state['focused'] as bool,
        'miniaturized': state['miniaturized'] as bool,
        'responseCount': state['responseCount'] as int,
      };
    }

    if (config['stage'] == 'prepared') {
      await progress('select_room');
      await controller!.selectRoom(
        controller!.rooms.value.firstWhere((r) => r.id == config!['firstRoom']),
      );
      await controller!.flushLocalState();
      final notices = <String>[];
      final incoming = backend.watchNotifications().listen((n) {
        if (n.roomId == config!['targetRoom']) notices.add(n.eventId);
      });
      await progress('check_authorization');
      var status = await desktop.status();
      permission = status.permission;
      await progress('check_authorization');
      if (!status.canAttemptDelivery) {
        if (minimized) {
          throw StateError(
            'Minimized notification testing requires existing authorization.',
          );
        }
        await control({'kind': 'authorize'});
        status = await desktop.status();
        permission = status.permission;
        await progress('check_authorization');
        if (!status.canAttemptDelivery) {
          throw StateError('Fixture notification permission was denied.');
        }
      }
      await progress('configure_notifications');
      await shell!.notifications!.preferences(
        NotificationPreferences(enabled: true, badge: false, sound: !minimized),
      );
      if (minimized) {
        await progress('minimize');
        await control({'kind': 'minimize', 'pid': pid});
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (true) {
          final state = await windowSnapshot();
          if (state['miniaturized'] == true &&
              state['visible'] == false &&
              state['focused'] == false) {
            break;
          }
          if (DateTime.now().isAfter(deadline)) {
            throw StateError('The fixture window did not become minimized.');
          }
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
      } else {
        await progress('focus');
        await control({'kind': 'focus', 'helper': true, 'pid': pid});
      }
      await progress('send');
      await control({'kind': 'send'});
      await progress('await_delivery');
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
      if (minimized) {
        nativeBeforeClick = await windowSnapshot();
        if (nativeBeforeClick['miniaturized'] != true ||
            nativeBeforeClick['visible'] != false ||
            nativeBeforeClick['focused'] != false) {
          throw StateError('The fixture window did not remain minimized.');
        }
      }
      await progress('await_click');
      await control({
        'kind': 'ready',
        'pid': pid,
        'private_single_notification': true,
        'native_before': ?nativeBeforeClick,
      });
      if (!minimized) {
        // The host asks macOS to quit us. AppLifecycleListener flushes/shuts down.
        await Completer<void>().future;
      }
    } else {
      await progress('await_click');
    }
    await until(
      () =>
          controller!.selection.value?.id == config!['targetRoom'] &&
          controller!.notificationEvent.value == config['event'] &&
          controller!.timeline.value.focusEventId == config['event'] &&
          controller!.timeline.value.messages.any(
            (m) => m.eventId == config!['event'] && m.kind == MessageKind.text,
          ) &&
          controller!.visibility.value.messages.any(
            (m) => m.eventId == config!['event'],
          ),
    );
    await Future<void>.delayed(const Duration(seconds: 1));
    await progress('check_restored');
    if ((minimized ? pid != config['firstPid'] : pid == config['firstPid']) ||
        backend.notificationAccountId != config['account'] ||
        controller!.selection.value?.id != config['targetRoom']) {
      throw StateError(
        'Notification activation did not preserve the expected process, account and target.',
      );
    }
    if (minimized) {
      final nativeAfterClick = await windowSnapshot();
      if (nativeBeforeClick == null ||
          nativeAfterClick['miniaturized'] != false ||
          nativeAfterClick['visible'] != true ||
          nativeAfterClick['focused'] != true ||
          (nativeAfterClick['responseCount'] as int) <=
              (nativeBeforeClick['responseCount'] as int)) {
        throw StateError(
          'The real notification action did not restore the minimized window.',
        );
      }
      await control({
        'kind': 'restored',
        'pid': pid,
        'native_before': nativeBeforeClick,
        'native_after': nativeAfterClick,
      });
    }
    await progress('cleanup');
    runApp(const SizedBox.shrink());
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await clean();
    await control({'kind': 'done', 'pid': pid, 'passed': true});
    exit(0);
  } catch (error) {
    debugPrint('Notification lifecycle probe failed: ${error.runtimeType}');
    if (config != null) {
      try {
        await control({
          'kind': 'done',
          'pid': pid,
          'passed': false,
          'error': error.runtimeType.toString(),
          'stage': stage,
          'permission': ?permission,
        });
      } catch (_) {}
    }
    try {
      await clean();
    } catch (_) {}
    exit(1);
  }
}
