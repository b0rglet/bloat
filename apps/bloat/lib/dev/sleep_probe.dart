import 'fixture_credentials.dart';
import 'fixture_store.dart';

// Explicit local fixture. Normal Flutter binding and the production app/backend.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../app/native_widgets.dart';

import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../core/chat_controller.dart';
import '../core/models.dart';
import '../core/native_backend.dart';
import '../platform/desktop_services.dart';
import '../platform/session_vault.dart';

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final config = await fixtureEnvironment(profileFixture: true);
  final server = Uri.parse(config['BLOAT_TEST_SERVER'] ?? '');
  if (config['BLOAT_SLEEP_PROBE'] != '1' ||
      server.scheme != 'http' ||
      server.host != '127.0.0.1') {
    throw StateError('Run the disposable local sleep fixture.');
  }
  final run = config['BLOAT_TEST_RUN']!;
  if (!RegExp(r'^[a-f0-9]{16}$').hasMatch(run)) {
    throw StateError('Invalid fixture namespace.');
  }
  final vault = SessionVault(namespace: 'bloat.sleep.$run');
  final root = await FixtureStore.sleep.prepare(
    await getApplicationSupportDirectory(),
    run,
    launchScope: config['BLOAT_TEST_LAUNCH_SCOPE'],
  );
  NativeBackend? backend;
  ChatController? controller;
  bool passed = false;
  var stage = 'login';
  final http = HttpClient();
  Future<Map<String, dynamic>> control(
    String path,
    Map<String, dynamic> value,
  ) async {
    final request = await http.postUrl(server.resolve('/__bloat_test__/$path'));
    request.headers.set('X-Bloat-Test-Control', config['BLOAT_TEST_CONTROL']!);
    request.headers.contentType = ContentType.json;
    final bytes = utf8.encode(jsonEncode(value));
    request.contentLength = bytes.length;
    request.add(bytes);
    final response = await request.close();
    if (response.statusCode != 200) throw StateError('Fixture control failed.');
    return jsonDecode(await response.transform(utf8.decoder).join())
        as Map<String, dynamic>;
  }

  Future<void> until(FutureOr<bool> Function() predicate) async {
    final deadline = DateTime.now().add(const Duration(minutes: 15));
    while (!await predicate()) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Sleep/wake fixture timed out.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
  }

  try {
    backend = await NativeBackend.login(
      homeserver: server.toString(),
      username: 'alice',
      password: config['BLOAT_TEST_PASSWORD']!,
      vault: vault,
      storageRoot: root,
    );
    stage = 'attach_ui';
    runApp(BloatApp(initialBackend: backend));
    void visit(Element e) {
      if (e.widget case final DesktopShell shell) {
        controller = shell.controller;
      }
      e.visitChildElements(visit);
    }

    await until(() {
      final e = binding.rootElement;
      if (e != null) visit(e);
      return controller?.rooms.value.isNotEmpty == true;
    });
    final account = backend;
    final chat = controller!;
    final room = config['BLOAT_TEST_ROOM']!;
    stage = 'recover_keys';
    await account.recoverKeys(config['BLOAT_TEST_ALICE_RECOVERY']!);
    await chat.selectRoom(chat.rooms.value.firstWhere((r) => r.id == room));
    await until(
      () => chat.timeline.value.messages.any(
        (m) => m.body.startsWith('Local encrypted'),
      ),
    );
    final device = (await account.securityStatus()).deviceId;
    chat.saveDraft(room, 'Draft retained across physical sleep');
    await chat.flushLocalState();
    await const DesktopServices().invoke<void>('showWindow');
    stage = 'queue_offline';
    await control('network', {'online': false});
    await until(() => chat.connection.value == ConnectionStatus.reconnecting);
    await chat.sendText(room, 'Queued across physical sleep');
    await account.sendAttachment(
      room,
      'Sleep queued file.bin',
      'application/octet-stream',
      Uint8List.fromList(List.generate(262144, (i) => i % 251)),
    );
    await until(
      () => chat.timeline.value.messages.any(
        (m) =>
            m.body == 'Queued across physical sleep' &&
            m.status != SendStatus.sent,
      ),
    );
    debugPrint(
      'BLOAT_SLEEP_READY ${jsonEncode({'pid': pid, 'queued_text': true, 'queued_media': true})}',
    );
    stage = 'wait_physical_wake';
    await until(() async {
      final state = await control('room', {'kind': 'state'});
      if (state['aborted'] == true) {
        throw StateError('Sleep fixture cancelled.');
      }
      return state['woke'] == true;
    });
    await until(
      () =>
          chat.connection.value == ConnectionStatus.online &&
          chat.timeline.value.messages.any(
            (m) => m.body == 'Received after physical wake',
          ) &&
          chat.timeline.value.messages.any(
            (m) =>
                m.body == 'Queued across physical sleep' &&
                m.status == SendStatus.sent,
          ) &&
          chat.timeline.value.messages.any(
            (m) =>
                m.body == 'Sleep queued file.bin' &&
                m.status == SendStatus.sent,
          ),
    );
    await until(() async => (await const DesktopServices().status()).focused);
    if (chat.draftFor(room) != 'Draft retained across physical sleep' ||
        (await account.securityStatus()).deviceId != device) {
      throw StateError('Draft or device changed across sleep.');
    }
    await until(
      () => chat.rooms.value.firstWhere((r) => r.id == room).unreadCount == 0,
    );
    passed = true;
    debugPrint(
      'BLOAT_SLEEP_PASSED ${jsonEncode({'draft_retained': true, 'device_retained': true, 'sync_online': true, 'read_indicator_cleared': true, 'text_and_media_sent': true, 'native_focused': true})}',
    );
  } catch (error) {
    debugPrint(
      'BLOAT_SLEEP_FAILED ${jsonEncode({'category': error.runtimeType.toString(), 'stage': stage})}',
    );
  } finally {
    try {
      await control('network', {'online': true});
    } catch (_) {
      /* Host also restores the proxy. */
    }
    if (backend != null) {
      await backend.logout();
      await vault.deleteArchivedStoreKey(backend.notificationAccountId);
    }
    await controller?.dispose();
    runApp(const SizedBox.shrink());
    await vault.delete();
    if (await Directory(root).exists()) {
      await Directory(root).delete(recursive: true);
    }
    http.close(force: true);
  }
  exit(passed ? 0 : 1);
}
