// Headless Release process acceptance. No OS vault, windows or notifications.
import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:bloat/app/quit_coordinator.dart';
import 'package:bloat/core/chat_controller.dart';
import 'package:bloat/core/chat_backend.dart';
import 'package:bloat/core/account_backend.dart';
import 'package:bloat/core/models.dart';
import 'package:bloat/core/workspace.dart';
import 'package:bloat/core/maintenance_backend.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/desktop_services.dart';
import 'package:bloat/platform/session_vault.dart';
import 'package:bloat/platform/quit_presentation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'support/native_account_acquisition.dart';
import 'support/native_account_rotation.dart';

const _relay = MethodChannel('dev.slopbot.bloat/quit_probe');
AppLifecycleListener? _lifecycle;

class _Desktop extends DesktopServices {
  @override
  Future<T?> invoke<T>(String method, [Map<String, dynamic>? args]) async =>
      null;
}

// Hold only SDK intake; the controller, encrypted workspace and exit path are
// production code. Native sends already acknowledged by the SDK are not held.
class _DelayedSend
    implements ChatBackend, WorkspaceBackend, ProcessExitBackend {
  _DelayedSend(this.native);
  final NativeBackend native;
  final gate = Completer<void>();
  bool acknowledged = false;
  @override
  String get userId => native.userId;
  @override
  bool get isPreview => false;
  @override
  WorkspaceSnapshot get initialWorkspace => native.initialWorkspace;
  @override
  Future<void> saveWorkspace(WorkspaceSnapshot value) =>
      native.saveWorkspace(value);
  @override
  Stream<RoomListUpdate> watchRooms() => native.watchRooms();
  @override
  Stream<TimelineBatch> watchTimeline(String room, int id) =>
      native.watchTimeline(room, id);
  @override
  Future<void> closeTimeline(int id) => native.closeTimeline(id);
  @override
  Future<void> sendText(String room, String body) async {
    await gate.future;
    await native.sendText(room, body);
    acknowledged = true;
  }

  @override
  Future<void> retryMessage(String room, String id) =>
      native.retryMessage(room, id);
  @override
  Future<bool> loadEarlier(int id) => native.loadEarlier(id);
  @override
  Future<void> logout() => native.logout();
  @override
  Future<void> shutdown() => native.shutdown();
  @override
  Future<void> prepareProcessExit() => native.prepareProcessExit();
  @override
  void commitProcessExit() => native.commitProcessExit();
  @override
  Future<void> cancelProcessExit() => native.cancelProcessExit();
}

Future<void> _until(bool Function() condition) async {
  final deadline = Stopwatch()..start();
  while (!condition()) {
    if (deadline.elapsed > const Duration(seconds: 30)) {
      throw StateError('Fixture readiness timed out.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    final config = Map<String, dynamic>.from(
      (await _relay.invokeMethod<Map>('config'))!,
    );
    if (config['acquisitionRotation'] case final bool historicalCleanup) {
      final result = await verifyNativeAccountRotation(
        encodedAccount: config['account'] as String,
        path: config['path'] as String,
        historicalCleanup: historicalCleanup,
      );
      await _relay.invokeMethod<void>('finished', result);
      return;
    }
    if (config['acquisitionFailure'] case final String scenario) {
      final result = await verifyNativeAccountAcquisition(
        scenario: scenario,
        server: config['server'] as String,
        password: config['password'] as String,
        path: config['path'] as String,
      );
      await _relay.invokeMethod<void>('finished', result);
      return;
    }
    final vault = MemorySessionVault();
    final previous = config['account'] as String?;
    if (previous != null) vault.account = StoredAccount.decode(previous);
    await _relay.invokeMethod<void>(
      'stage',
      previous == null ? 'login' : 'restore',
    );
    final backend = previous == null
        ? await NativeBackend.login(
            homeserver: config['server'] as String,
            username: 'alice',
            password: config['password'] as String,
            storageRoot: config['path'] as String,
            vault: vault,
          )
        : (await NativeBackend.restore(
            storageRoot: config['path'] as String,
            vault: vault,
          ))!;
    final room = config['room'] as String;
    if (previous != null) {
      final expected = config.containsKey('expectedRestoredDraft')
          ? config['expectedRestoredDraft']
          : config['expectedDraft'];
      if (backend.initialWorkspace.drafts[room] != expected) {
        throw StateError('Quit failed to preserve the final draft.');
      }
      if (config['mode'] == 'large' &&
          backend.initialWorkspace.drafts.length < 201) {
        throw StateError('Quit lost unrelated saved drafts.');
      }
    }
    if (previous == null && config['recovery'] is String) {
      await backend.recoverKeys(config['recovery'] as String);
    }
    final delayedSend = config['holdSend'] == true
        ? _DelayedSend(backend)
        : null;
    final controller = ChatController(delayedSend ?? backend)..start();
    await _relay.invokeMethod<void>('stage', 'rooms');
    await _until(() => controller.rooms.value.any((r) => r.id == room));
    await _relay.invokeMethod<void>('stage', 'timeline');
    await controller.selectRoom(
      controller.rooms.value.firstWhere((r) => r.id == room),
    );
    await _until(() => !controller.timeline.value.loading);
    await _relay.invokeMethod<void>('stage', 'workspace');
    if (previous == null && config['mode'] == 'large') {
      for (var i = 0; i < 200; i++) {
        if (!controller.saveDraft('fixture-room-$i', 'x' * 9000)) {
          throw StateError('Fixture exceeded workspace admission.');
        }
      }
    }
    await controller.flushLocalStateChecked();
    Completer<void>? held;
    final presentation = config['presentation'] == true;
    QuitCoordinator quit({required bool userInitiated}) => QuitCoordinator(
      waitForSends: !userInitiated,
      controller: controller,
      desktop: _Desktop(),
      onPreparing: presentation ? const QuitPresentation().begin : null,
      onSaveFailure: (_) async {
        await _relay.invokeMethod<void>('failure', {'stage': 'quit-save'});
        return QuitDecision.keepOpen;
      },
    );
    _lifecycle = AppLifecycleListener(
      onExitRequested: () async {
        final userInitiated = await const QuitPresentation().isUserInitiated();
        final result = await quit(userInitiated: userInitiated).run();
        await _relay.invokeMethod<void>('checkpoint', {
          'saved': result,
          'account': vault.account?.encode(),
          'userInitiated': userInitiated,
          if (delayedSend != null) 'sendAcknowledged': delayedSend.acknowledged,
        });
        return result ? AppExitResponse.exit : AppExitResponse.cancel;
      },
    );
    _relay.setMethodCallHandler((call) async {
      if (call.method == 'control') {
        switch ((call.arguments as Map)['action']) {
          case 'refresh':
            unawaited(
              backend.accountDevices().catchError(
                (Object _) => <AccountDeviceInfo>[],
              ),
            );
            return {'requested': true};
          case 'authenticate':
            await backend.accountDevices();
            await backend.flushSessionChecked();
            return {'account': vault.account!.encode()};
          case 'release':
            // Let the control reply reach the parent before exit is allowed.
            Timer(
              const Duration(milliseconds: 20),
              () => (held ?? delayedSend!.gate).complete(),
            );
            return {'released': true};
          default:
            throw StateError('Unknown control');
        }
      }
      if (call.method != 'prepareQuit') throw MissingPluginException();
      if (presentation) {
        held = Completer<void>();
        unawaited(controller.finishBeforeShutdown(() => held!.future));
      }
      if ((previous == null || config['writeDraft'] == true) &&
          config['mode'] != 'idle') {
        if (!controller.saveDraft(room, config['expectedDraft'] as String)) {
          throw StateError('Final draft was not admitted.');
        }
      }
      if (config['send'] == true) {
        final sending = controller.sendText(
          room,
          config['expectedDraft'] as String,
        );
        if (delayedSend == null) {
          await sending;
        } else {
          unawaited(sending.catchError((Object _) {}));
        }
      }
      switch (config['closeBeforeQuit']) {
        case 'logout':
          await backend.logout();
        case 'shutdown':
          await backend.shutdown();
      }
      return true;
    });
    // This record travels only through the parent's private pipe. The driver
    // retains it in RAM for cold restore and never logs its credential fields.
    await _relay.invokeMethod<void>('ready', {
      'account': vault.account!.encode(),
      'restored': previous != null,
      'listener': _lifecycle != null,
    });
  } catch (_) {
    await _relay.invokeMethod<void>('failure', {'stage': 'setup-or-restore'});
  }
}
