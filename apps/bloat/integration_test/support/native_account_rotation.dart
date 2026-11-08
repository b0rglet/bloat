import 'package:bloat/core/native_account_opening.dart';
import 'package:bloat/core/native_backend.dart';
import 'package:bloat/platform/session_vault.dart';

import 'native_account_acquisition.dart';

/// Real SDK ownership and OAuth refresh; only credential storage is in RAM.
/// The historical branch is an isolated negative control, never app behavior.
Future<Map<String, Object>> verifyNativeAccountRotation({
  required String encodedAccount,
  required String path,
  required bool historicalCleanup,
}) async {
  final initial = StoredAccount.decode(encodedAccount);
  final vault = MemorySessionVault()..account = initial;
  final opened = await NativeAccountOpening.restore(
    vault: vault,
    storageRoot: path,
  );
  if (opened == null) throw StateError('The fixture account was not opened.');
  try {
    // No NativeBackend/session-record watcher has adopted this owner. The
    // issuer expires its access token and the actual SDK must refresh here.
    await opened.session.accountDevices();
  } catch (_) {
    await opened.closeAfterFailedAdoption();
    rethrow;
  }
  if (historicalCleanup) {
    // Preserve the exact pre-fix failure semantics without swapping source
    // files underneath another agent or adding a production testing hook.
    await opened.session.shutdown();
    opened.session.dispose();
  } else {
    await opened.closeAfterFailedAdoption();
  }
  final saved = vault.account;
  if (saved == null) throw StateError('Failed adoption discarded credentials.');
  var reopenedSameDevice = false;
  NativeBackend? restored;
  try {
    restored = await NativeBackend.restore(vault: vault, storageRoot: path);
    if (restored == null) throw StateError('The fixture account was lost.');
    final devices = await restored.accountDevices();
    reopenedSameDevice =
        restored.userId == initial.userId &&
        restored.notificationAccountId == initial.storeId &&
        devices.any(
          (device) => device.current && device.id == initial.deviceId,
        );
  } catch (_) {
    if (!historicalCleanup) rethrow;
  } finally {
    await restored?.shutdown();
  }
  return {
    'historicalCleanup': historicalCleanup,
    'checkpointChanged': saved.sessionJson != initial.sessionJson,
    'sameDeviceReopened': reopenedSameDevice,
    // Private host pipe only. The driver validates this in RAM and excludes
    // it from persisted evidence and console output.
    'account': saved.encode(),
  };
}
