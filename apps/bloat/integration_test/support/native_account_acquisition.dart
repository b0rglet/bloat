import 'dart:io';

import 'package:bloat/core/models.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/session_vault.dart';

/// This headless fixture must never reach the OS credential store.
class MemorySessionVault extends SessionVault {
  StoredAccount? account;
  @override
  Future<void> checkAvailable() async {}
  @override
  Future<StoredAccount?> read() async => account;
  @override
  Future<void> write(StoredAccount value) async => account = value;
  @override
  Future<void> preserveStoreKey(StoredAccount value) async {}
  @override
  Future<void> deleteArchivedStoreKey(String storeId) async {}
  @override
  Future<void> delete() async => account = null;
}

const _malformedWorkspace = 'Synthetic malformed encrypted workspace.\n';
const _workspaceFailure =
    'Your saved drafts and layout could not be decrypted. Your local data has been preserved.';

class _FailingVault extends MemorySessionVault {
  _FailingVault(this.path, this.scenario);
  final String path, scenario;
  final failure = StateError('Synthetic vault write completion failure.');
  final failureStack = StackTrace.fromString('synthetic-vault-write-stack');
  bool _armed = true;

  File get workspace =>
      File('$path/accounts/${account!.storeId}/workspace.v1.enc');

  @override
  Future<void> write(StoredAccount value) async {
    await super.write(value);
    if (!_armed) return;
    _armed = false;
    if (scenario == 'vault-write') {
      Error.throwWithStackTrace(failure, failureStack);
    }
    await workspace.writeAsString(_malformedWorkspace, flush: true);
  }
}

Future<Map<String, Object>> verifyNativeAccountAcquisition({
  required String scenario,
  required String server,
  required String password,
  required String path,
}) async {
  if (!{'vault-write', 'workspace-read'}.contains(scenario)) {
    throw StateError('Unknown acquisition failure scenario.');
  }
  final vault = _FailingVault(path, scenario);
  Object? failure;
  StackTrace? failureStack;
  NativeBackend? unexpected;
  try {
    unexpected = await NativeBackend.login(
      homeserver: server,
      username: 'alice',
      password: password,
      vault: vault,
      storageRoot: path,
    );
  } catch (error, stack) {
    failure = error;
    failureStack = stack;
  } finally {
    await unexpected?.shutdown();
  }
  if (unexpected != null || failure == null) {
    throw StateError('Acquisition did not report the injected failure.');
  }
  if (scenario == 'vault-write') {
    if (!identical(failure, vault.failure) ||
        !identical(failureStack, vault.failureStack)) {
      throw StateError('Acquisition cleanup replaced the vault failure.');
    }
  } else if (failure is! ChatFailure || failure.message != _workspaceFailure) {
    throw StateError('Acquisition did not preserve the workspace failure.');
  }
  final saved = vault.account;
  if (saved == null ||
      !await Directory('$path/accounts/${saved.storeId}').exists()) {
    throw StateError('Acquisition discarded a possibly persisted account.');
  }
  if (scenario == 'workspace-read') {
    if (await vault.workspace.readAsString() != _malformedWorkspace) {
      throw StateError('Acquisition changed the unreadable workspace.');
    }
    // A failed restore must also release its native owner and preserve bytes.
    NativeBackend? reopened;
    var restoreFailed = false;
    try {
      reopened = await NativeBackend.restore(vault: vault, storageRoot: path);
    } on ChatFailure catch (error) {
      if (error.message != _workspaceFailure) rethrow;
      restoreFailed = true;
    } finally {
      await reopened?.shutdown();
    }
    if (!restoreFailed ||
        reopened != null ||
        vault.account?.encode() != saved.encode() ||
        await vault.workspace.readAsString() != _malformedWorkspace) {
      throw StateError('Failed restore did not preserve the saved account.');
    }
    // Only this disposable fixture's intentionally malformed file is removed.
    await vault.workspace.delete();
  }
  final restored = await NativeBackend.restore(vault: vault, storageRoot: path);
  if (restored == null) throw StateError('Saved fixture account was lost.');
  try {
    final devices = await restored.accountDevices();
    if (restored.userId != saved.userId ||
        restored.notificationAccountId != saved.storeId ||
        !devices.any(
          (device) => device.current && device.id == saved.deviceId,
        )) {
      throw StateError(
        'Saved account did not restore its authenticated device.',
      );
    }
  } finally {
    await restored.shutdown();
  }
  return {
    'scenario': scenario,
    'failurePreserved': true,
    'credentialsRetained': true,
    'storeRetained': true,
    'restored': true,
    if (scenario == 'workspace-read') 'workspacePreserved': true,
  };
}
