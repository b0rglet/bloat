// Explicit disposable macOS acceptance; never a normal application entrypoint.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../app/bloat_app.dart';
import '../app/desktop_shell.dart';
import '../app/native_widgets.dart';
import '../core/chat_controller.dart';
import '../core/native_backend.dart';
import '../features/auth/login_screen.dart';
import '../platform/session_vault.dart';
import '../platform/quit_presentation.dart';
import 'fixture_credentials.dart';

const _configKey = 'bloat.macos-quit.fixture.v1';
const _storage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);

class _Presentation extends QuitPresentation {
  _Presentation(this.observe);
  final Future<void> Function(bool) observe;
  @override
  Future<bool> isUserInitiated() async {
    final result = await super.isUserInitiated();
    await observe(result);
    return result;
  }
}

class _Vault extends SessionVault {
  _Vault({required super.namespace});
  Future<void> Function()? holdNextSave;
  bool holdArchive = false, archiveHeld = false;

  @override
  Future<void> preserveStoreKey(StoredAccount account) async {
    if (holdArchive) {
      archiveHeld = true;
      await Completer<void>().future;
    }
    await super.preserveStoreKey(account);
  }

  @override
  Future<void> write(StoredAccount account) async {
    await super.write(account);
    final hold = holdNextSave;
    holdNextSave = null;
    await hold?.call();
  }
}

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  final env = await fixtureEnvironment();
  final http = HttpClient();
  _Vault? vault;
  String? root;
  String? storeId;
  NativeBackend? backend;
  ChatController? controller;
  var stage = 'configuration';

  T? widget<T extends Widget>() {
    T? result;
    void visit(Element element) {
      if (element.widget is T) result = element.widget as T;
      element.visitChildElements(visit);
    }

    binding.rootElement?.visitChildElements(visit);
    return result;
  }

  Future<void> until(bool Function() ready) async {
    final clock = Stopwatch()..start();
    while (!ready()) {
      if (clock.elapsed > const Duration(seconds: 90)) {
        throw StateError('Acceptance stage timed out.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<void> clean() async {
    final account = await vault?.read();
    runApp(const SizedBox.shrink());
    await controller?.dispose();
    await backend?.shutdown();
    final archived = account?.storeId ?? storeId;
    if (archived != null) await vault?.deleteArchivedStoreKey(archived);
    await vault?.delete();
    if (root case final path?) {
      final directory = Directory(path);
      if (await directory.exists()) await directory.delete(recursive: true);
    }
    await _storage.delete(key: _configKey);
  }

  try {
    final initial = env['BLOAT_MACOS_QUIT_INITIAL'] == '1';
    final saved = await _storage.read(key: _configKey);
    if (initial && saved != null) throw StateError('Fixture needs cleanup.');
    if (!initial && saved == null) exit(2);
    final config = initial
        ? <String, dynamic>{
            'run': env['BLOAT_TEST_RUN'],
            'server': env['BLOAT_TEST_SERVER'],
            'control': env['BLOAT_TEST_CONTROL'],
            'room': env['BLOAT_TEST_ROOM'],
          }
        : jsonDecode(saved!) as Map<String, dynamic>;
    final server = Uri.parse(config['server'] as String);
    if (!RegExp(r'^[a-f0-9]{16}$').hasMatch(config['run'] as String) ||
        server.scheme != 'http' ||
        server.host != '127.0.0.1') {
      throw StateError('Only disposable loopback fixtures are permitted.');
    }
    vault = _Vault(namespace: 'bloat.macos-quit.${config['run']}');
    storeId = config['account'] as String?;
    root =
        '${(await getApplicationSupportDirectory()).path}/macos-quit/${config['run']}';
    if (env['BLOAT_MACOS_QUIT_CLEANUP'] == '1') {
      await clean();
      exit(0);
    }
    Future<Map<String, dynamic>> control(Map<String, Object> value) async {
      final request = await http.postUrl(
        server.resolve('/__bloat_test__/room'),
      );
      request.headers.set('X-Bloat-Test-Control', config['control']);
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(value));
      final response = await request.close().timeout(
        const Duration(minutes: 3),
      );
      if (response.statusCode != 200) {
        throw StateError('Fixture control failed.');
      }
      return jsonDecode(await utf8.decoder.bind(response).join())
          as Map<String, dynamic>;
    }

    final settings = await control({'kind': 'configuration', 'pid': pid});
    final phase = settings['phase'] as String;
    final generation = settings['generation'] as int;
    final presentation = _Presentation((value) async {
      await control({'kind': 'quit_intent', 'user_initiated': value});
    });
    await _storage.write(key: _configKey, value: jsonEncode(config));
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
      config['account'] = backend.notificationAccountId;
      storeId = backend.notificationAccountId;
      config['device'] = (await backend.securityStatus()).deviceId;
      await _storage.write(key: _configKey, value: jsonEncode(config));
      runApp(BloatApp(initialBackend: backend, quitPresentation: presentation));
    } else {
      runApp(
        BloatApp(
          quitPresentation: presentation,
          restoreSession: () async {
            backend = await NativeBackend.restore(
              vault: vault!,
              storageRoot: root,
            );
            return backend;
          },
        ),
      );
    }
    if (phase == 'signed_out') {
      await until(() => widget<LoginScreen>() != null);
      if (backend != null || await vault.read() != null) {
        throw StateError('Manual sign-out restored an account.');
      }
      if (await _storage.read(
            key: '${vault.namespace}.archived-store.$storeId',
          ) ==
          null) {
        throw StateError('Interrupted sign-out lost the local store key.');
      }
      await control({'kind': 'ready', 'pid': pid, 'signed_out': true});
      await Completer<void>().future;
    }
    await until(
      () => widget<DesktopShell>()?.controller.rooms.value.isNotEmpty == true,
    );
    final shell = widget<DesktopShell>()!;
    controller = shell.controller;
    final chat = controller;
    final room = config['room'] as String;
    await until(() => chat.rooms.value.any((value) => value.id == room));
    if (initial) {
      await chat.selectRoom(
        chat.rooms.value.firstWhere((value) => value.id == room),
      );
    }
    await until(
      () => chat.selection.value?.id == room && !chat.timeline.value.loading,
    );
    if (!initial &&
        (chat.draftFor(room) != 'macOS quit draft ${generation - 1}' ||
            backend!.notificationAccountId != config['account'] ||
            (await backend!.securityStatus()).deviceId != config['device'])) {
      throw StateError('Quit changed saved draft or account identity.');
    }
    if (phase == 'signout') {
      stage = 'manual_signout';
      vault.holdArchive = true;
      await control({'kind': 'network', 'online': false});
      // Exercise the same callback as the real account UI. Its native logout
      // may still be pending when the user quits, but the local intent must exist.
      unawaited(shell.onLogout().catchError((Object _) {}));
      final intent = File(
        '$root/accounts/${backend!.notificationAccountId}/logout.intent.v1',
      );
      await until(intent.existsSync);
      await until(() => vault!.archiveHeld);
      await control({
        'kind': 'ready',
        'pid': pid,
        'manual_signout_intent': true,
      });
      await Completer<void>().future;
    }
    chat.saveDraft(room, 'macOS quit draft $generation');
    if (phase == 'hold') {
      vault.holdNextSave = () async {
        await control({'kind': 'save_held'});
      };
      // Unchanged session snapshots are correctly deduplicated. Admit an
      // explicit real secure write so this test actually has work to hold.
      final account = (await vault.read())!;
      unawaited(chat.finishBeforeShutdown(() => vault!.write(account)));
    }
    stage = 'ready';
    await control({
      'kind': 'ready',
      'pid': pid,
      'keychain_account_present': await vault.read() != null,
      'restored': !initial,
      'cached_history': chat.timeline.value.messages.isNotEmpty,
    });
    if (phase == 'hold') {
      await control({'kind': 'wait_reopened'});
      await until(() {
        final home = widget<BloatApplication>()?.home;
        return home is ExcludeFocus && !home.excluding;
      });
      if (widget<DesktopShell>()?.controller != chat ||
          await vault.read() == null) {
        throw StateError(
          'Reopen replaced the live owner or lost its credential.',
        );
      }
      await control({'kind': 'reopened', 'same_owner': true});
    }
    await Completer<void>().future;
  } catch (error) {
    debugPrint(
      'BLOAT_MACOS_QUIT_FAILED ${jsonEncode({'stage': stage, 'category': error.runtimeType.toString()})}',
    );
    try {
      await clean();
    } catch (_) {
      /* Host cleanup retries scoped items. */
    }
    exit(1);
  }
}
