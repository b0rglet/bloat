import 'fixture_credentials.dart';

// Disposable local crash/replacement acceptance. Never a normal startup path.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../app/native_widgets.dart';
import '../core/chat_controller.dart';
import '../core/models.dart';
import '../core/native_backend.dart';
import '../platform/session_vault.dart';
import '../platform/desktop_services.dart';

const _key = 'bloat.alpha-upgrade.fixture.v1';
const _storage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final env = await fixtureEnvironment();
  Map<String, dynamic>? config;
  SessionVault? vault;
  String? root;
  NativeBackend? backend;
  ChatController? controller;
  final http = HttpClient();
  var stage = 'configuration', passed = false;

  Future<void> until(bool Function() ready) async {
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!ready()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Alpha replacement fixture timed out.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<Map> control(Map<String, Object> value) async {
    final request = await http.postUrl(
      Uri.parse('${config!['server']}/__bloat_test__/room'),
    );
    request.headers.set('X-Bloat-Test-Control', config!['control']);
    request.headers.contentType = ContentType.json;
    final bytes = utf8.encode(jsonEncode(value));
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close().timeout(
      const Duration(seconds: 120),
    );
    if (response.statusCode != 200) throw StateError('Fixture control failed.');
    return jsonDecode(await response.transform(utf8.decoder).join()) as Map;
  }

  Future<void> clean() async {
    final account = await vault?.read();
    runApp(const SizedBox.shrink());
    await controller?.dispose();
    if (backend != null) await backend.logout();
    if (account != null) await vault!.deleteArchivedStoreKey(account.storeId);
    await vault?.delete();
    if (root != null && await Directory(root).exists()) {
      await Directory(root!).delete(recursive: true);
    }
    await _storage.delete(key: _key);
  }

  try {
    final saved = await _storage.read(key: _key);
    final initial = env['BLOAT_ALPHA_UPGRADE_INITIAL'] == '1';
    if (initial) {
      if (saved != null) throw StateError('A prior fixture needs cleanup.');
      config = {
        'run': env['BLOAT_TEST_RUN']!,
        'server': env['BLOAT_TEST_SERVER']!,
        'control': env['BLOAT_TEST_CONTROL']!,
        'room': env['BLOAT_TEST_ROOM']!,
      };
    } else {
      if (saved == null) exit(2);
      config = jsonDecode(saved) as Map<String, dynamic>;
    }
    final server = Uri.parse(config['server'] as String);
    if (!RegExp(r'^[a-f0-9]{16}$').hasMatch(config['run'] as String) ||
        server.scheme != 'http' ||
        server.host != '127.0.0.1') {
      throw StateError('Only an isolated loopback fixture is permitted.');
    }
    vault = SessionVault(namespace: 'bloat.alpha-upgrade.${config['run']}');
    root =
        '${(await getApplicationSupportDirectory()).path}/alpha-upgrade/${config['run']}';
    if (env['BLOAT_ALPHA_UPGRADE_CLEANUP'] == '1') {
      await clean();
      exit(0);
    }
    await _storage.write(key: _key, value: jsonEncode(config));
    stage = initial ? 'login' : 'restore';
    if (initial) {
      backend = await NativeBackend.login(
        homeserver: server.toString(),
        username: 'alice',
        password: env['BLOAT_TEST_PASSWORD']!,
        vault: vault,
        storageRoot: root,
      );
      await backend.recoverKeys(env['BLOAT_TEST_ALICE_RECOVERY']!);
      runApp(BloatApp(initialBackend: backend));
    } else {
      runApp(
        BloatApp(
          restoreSession: () =>
              NativeBackend.restore(vault: vault!, storageRoot: root),
        ),
      );
    }
    void visit(Element element) {
      if (element.widget case final DesktopShell shell) {
        controller = shell.controller;
      }
      element.visitChildElements(visit);
    }

    final room = config['room'] as String;
    await until(() {
      if (binding.rootElement case final Element element) visit(element);
      return controller?.rooms.value.any((r) => r.id == room) == true;
    });
    final chat = controller!;
    backend = chat.backend as NativeBackend;
    if (initial) {
      stage = 'select_room';
      await chat.selectRoom(chat.rooms.value.firstWhere((r) => r.id == room));
      await until(
        () =>
            !chat.timeline.value.loading &&
            chat.timeline.value.messages.isNotEmpty,
      );
      stage = 'record_visible_read';
      await const DesktopServices().invoke<void>('showWindow');
      await until(() => chat.workspace.readProgress[room]?.seen != null);
      config['device'] = (await backend.securityStatus()).deviceId;
      config['account'] = backend.notificationAccountId;
      stage = 'disconnect';
      await control({'kind': 'network', 'online': false});
      stage = 'wait_reconnecting';
      await until(() => chat.connection.value == ConnectionStatus.reconnecting);
      stage = 'queue_text';
      await chat.sendText(room, 'Alpha crash queued text');
      stage = 'queue_file';
      await backend.sendAttachment(
        room,
        'Alpha crash queued file.bin',
        'application/octet-stream',
        Uint8List.fromList(List.generate(262144, (i) => i % 251)),
      );
      stage = 'persist_workspace';
      chat.saveDraft(room, 'Alpha unsent draft — retained after replacement');
      chat.saveLayout(usernameWidth: 168, sidebarWidth: 312);
      await chat.flushLocalState();
      config['reads'] = chat.workspace.toJson()['reads'];
      await _storage.write(key: _key, value: jsonEncode(config));
      stage = 'wait_pending_queue';
      await until(
        () =>
            chat.timeline.value.messages
                .where(
                  (m) =>
                      m.status != SendStatus.sent &&
                      m.body.startsWith('Alpha crash queued '),
                )
                .length ==
            2,
      );
      debugPrint('BLOAT_ALPHA_UPGRADE_READY');
      await control({
        'kind': 'ready',
        'pid': pid,
        'read_progress_nonempty':
            chat.workspace.readProgress[room]?.seen != null,
      });
      await Completer<void>()
          .future; // Host SIGKILL deliberately bypasses cleanup.
    } else {
      stage = 'verify_restored_workspace';
      await until(
        () => chat.selection.value?.id == room && !chat.timeline.value.loading,
      );
      final checks = {
        'draft':
            chat.draftFor(room) ==
            'Alpha unsent draft — retained after replacement',
        'layout':
            chat.workspace.usernameWidth == 168 &&
            chat.workspace.sidebarWidth == 312,
        'account': backend.notificationAccountId == config['account'],
        'device': (await backend.securityStatus()).deviceId == config['device'],
        'reads':
            jsonEncode(backend.initialWorkspace.toJson()['reads']) ==
            jsonEncode(config['reads']),
      };
      if (checks.values.any((value) => !value)) {
        debugPrint('BLOAT_ALPHA_UPGRADE_WORKSPACE ${jsonEncode(checks)}');
        throw StateError('Replacement changed the saved account or workspace.');
      }
      stage = 'verify_restored_queue';
      await until(
        () =>
            chat.timeline.value.messages
                .where(
                  (m) =>
                      m.status != SendStatus.sent &&
                      m.body.startsWith('Alpha crash queued '),
                )
                .length ==
            2,
      );
      await control({'kind': 'network', 'online': true});
      const barrier = 'Alpha recovered queue audit barrier';
      await chat.sendText(room, barrier);
      await until(
        () => chat.timeline.value.messages.any(
          (m) =>
              m.isOwn &&
              m.body == barrier &&
              m.eventId != null &&
              m.status == SendStatus.sent,
        ),
      );
      final audit = await control({'kind': 'audit'});
      if (audit['exactly_once'] != true ||
          audit['encrypted_bytes_equal'] != true) {
        throw StateError('Replacement did not recover the durable queue.');
      }
      await until(() => chat.connection.value == ConnectionStatus.online);
      passed = true;
      debugPrint('BLOAT_ALPHA_UPGRADE_PASSED');
    }
  } catch (error) {
    debugPrint(
      'BLOAT_ALPHA_UPGRADE_FAILED ${jsonEncode({'stage': stage, 'category': error.runtimeType.toString()})}',
    );
  } finally {
    try {
      await control({'kind': 'network', 'online': true});
    } catch (_) {}
    try {
      await clean();
    } finally {
      http.close(force: true);
    }
  }
  exit(passed ? 0 : 1);
}
