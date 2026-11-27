import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../platform/desktop_services.dart';
import '../platform/account_registry.dart';
import '../platform/logout_intent.dart';
import '../platform/session_vault.dart';
import '../platform/workspace_store.dart';
import 'account_lifecycle.dart';
import 'failed_account_opening.dart';
import 'models.dart';
import 'native_model_adapters.dart';
import 'pending_logout_recovery.dart';
import 'windows_failed_sign_in_cleanup.dart';
import 'workspace.dart';

/// Acquisition has finished; the caller now owns this session until adoption.
class OpenedNativeAccount {
  OpenedNativeAccount._(
    this.session,
    this.account,
    this.vault,
    this.workspaceStore,
    this.initialWorkspace,
  );

  final matrix.ChatSession session;
  final StoredAccount account;
  final SessionVault vault;
  final WorkspaceStore workspaceStore;
  final WorkspaceSnapshot initialWorkspace;

  late final _failedOpening = FailedAccountOpening(
    account: account,
    session: _NativeFailedOpeningSession(session, account),
    vault: vault,
  );

  Future<void> closeAfterFailedAdoption() async => _finishFailedOpening(
    await _openingKey(vault, workspaceStore.file.parent.path),
    _failedOpening,
  );
}

final _failedOpenings = FailedAccountOpenings();

// Production scoped vaults can be recreated for the same protected records.
// Explicit fixture subclasses instead retain their own injected storage owner.
Object _vaultScope(SessionVault vault) =>
    vault is AccountSessionVault || vault.runtimeType == SessionVault
    ? (vault.namespace, vault.storage)
    : vault;

Future<FailedOpeningKey> _openingKey(SessionVault vault, String path) async {
  final directory = Directory(path);
  String resolved;
  try {
    resolved = await directory.resolveSymbolicLinks();
  } catch (_) {
    resolved = directory.absolute.uri.normalizePath().toFilePath();
  }
  return (scope: _vaultScope(vault), path: resolved);
}

const _openingCleanupFailure = ChatFailure(
  'The latest session could not be saved after opening failed. Keep Bloat open, check secure storage and retry opening or signing in.',
  kind: ChatFailureKind.storage,
  retryable: true,
);

Future<void> _retryFailedOpenings(Object scope) async {
  try {
    await _failedOpenings.retryScope(scope);
  } catch (_) {
    throw _openingCleanupFailure;
  }
}

Future<bool> _retryFailedOpening(SessionVault vault, String path) async {
  if (!_failedOpenings.hasScope(_vaultScope(vault))) return false;
  try {
    return await _failedOpenings.retry(await _openingKey(vault, path));
  } catch (_) {
    throw _openingCleanupFailure;
  }
}

Future<StoredAccount?> _readOpeningAccount(
  SessionVault vault, {
  String? storageRoot,
}) async {
  var account = await vault.read();
  if (account != null || !_failedOpenings.hasScope(_vaultScope(vault))) {
    return account;
  }
  if (vault is AccountSessionVault) {
    await _retryFailedOpening(
      vault,
      await _dataPath(vault.storeId, storageRoot: storageRoot),
    );
  } else {
    await _retryFailedOpenings(_vaultScope(vault));
  }
  account = await vault.read();
  return account;
}

Future<void> _finishFailedOpening(
  FailedOpeningKey key,
  FailedAccountOpening owner,
) async {
  try {
    await _failedOpenings.retainAndFinish(key, owner);
  } catch (_) {
    throw _openingCleanupFailure;
  }
}

class NativeAccountOpening {
  static Future<void>? _initialization;

  static Future<void> initialize() async {
    try {
      await (_initialization ??= matrix.MatrixSdk.initialize());
    } catch (_) {
      _initialization = null;
      rethrow;
    }
  }

  static Future<OpenedNativeAccount?> restore({
    SessionVault? vault,
    AccountRegistry registry = const AccountRegistry(),
    String? storageRoot,
  }) async {
    if (vault == null) {
      final accounts = await registry.list();
      if (accounts.isEmpty) {
        await _retryFailedOpenings((registry.namespace, registry.storage));
        return null;
      }
      vault = registry.vaultForAccount(accounts.first.storeId);
    }
    final ownerVault = vault;
    var account = await _readOpeningAccount(
      ownerVault,
      storageRoot: storageRoot,
    );
    if (account == null) return null;
    final path = await _dataPath(account.storeId, storageRoot: storageRoot);
    if (await _retryFailedOpening(ownerVault, path)) {
      // Cleanup may have saved a rotated token. Never reuse the earlier read.
      account = await ownerVault.read();
      if (account == null) return null;
    }
    final savedAccount = account;
    if (await File('$path/remove-sign-in.intent.v1').exists()) {
      await _removeLocalSignIn(account, ownerVault, path);
      return null;
    }
    final intent = LogoutIntent(File('$path/logout.intent.v1'));
    if (await intent.exists) {
      await PendingLogoutRecovery(
        account: account,
        vault: ownerVault,
        intent: intent,
        openSession: (current) async {
          await initialize();
          return _NativeLogoutRecoverySession(
            await matrix.ChatSession.restore(
              homeserver: current.homeserver,
              sessionJson: current.sessionJson,
              dataPath: path,
              storeSecret: current.storeSecret,
            ),
            current,
          );
        },
      ).run();
      return null;
    }
    await initialize();
    return coreCall(() async {
      matrix.ChatSession? session;
      try {
        session = await matrix.ChatSession.restore(
          homeserver: savedAccount.homeserver,
          sessionJson: savedAccount.sessionJson,
          dataPath: path,
          storeSecret: savedAccount.storeSecret,
        );
        return await _openWorkspace(session, savedAccount, ownerVault, path);
      } catch (_) {
        if (session != null) {
          await _finishFailedOpening(
            await _openingKey(ownerVault, path),
            FailedAccountOpening(
              account: savedAccount,
              session: _NativeFailedOpeningSession(session, savedAccount),
              vault: ownerVault,
            ),
          );
        }
        rethrow;
      }
    });
  }

  /// Remove an inactive/failed account's local sign-in without claiming remote
  /// revocation. A live backend must use its normal logout ownership path.
  static Future<void> removeSavedSignIn({
    required SessionVault vault,
    String? storageRoot,
  }) async {
    StoredAccount? account;
    try {
      account = await _readOpeningAccount(vault, storageRoot: storageRoot);
    } on DamagedAccountRecord {
      // The explicit removal action can clear a broken catalogue entry.
      // An OS vault access error has a different type and still propagates.
      if (vault is! AccountSessionVault) rethrow;
      await vault.removeDamagedRecord();
      return;
    }
    if (account == null) return;
    final path = await _dataPath(account.storeId, storageRoot: storageRoot);
    final recovered = await _retryFailedOpening(vault, path);
    final current = recovered ? await vault.read() : account;
    if (current != null) await _removeLocalSignIn(current, vault, path);
  }

  static Future<OpenedNativeAccount> login({
    required String homeserver,
    required String username,
    required String password,
    SessionVault? vault,
    AccountRegistry registry = const AccountRegistry(),
    String? storageRoot,
  }) async {
    await _retryFailedOpenings(
      vault == null
          ? (registry.namespace, registry.storage)
          : _vaultScope(vault),
    );
    await (vault?.checkAvailable() ?? registry.checkAvailable());
    await initialize();
    final attempt = await _NewNativeAccount.create(
      vault,
      registry,
      storageRoot,
    );
    return coreCall(() async {
      try {
        return await attempt.complete(
          await matrix.ChatSession.login(
            homeserver: homeserver,
            username: username,
            password: password,
            dataPath: attempt.path,
            storeSecret: attempt.secret,
          ),
        );
      } catch (_) {
        await attempt.closeSessionAfterFailure();
        await attempt.discardUncommittedStore();
        rethrow;
      }
    });
  }
}

class _NativeLogoutRecoverySession implements LogoutRecoverySession {
  _NativeLogoutRecoverySession(this.session, this.account);
  final matrix.ChatSession session;
  final StoredAccount account;

  @override
  Future<void> logout() => session.logout();
  @override
  Future<void> shutdown() => session.shutdown();
  @override
  void dispose() => session.dispose();
  @override
  Future<StoredAccount> sessionRecord() async {
    final record = await session.sessionRecord();
    return StoredAccount(
      storeId: account.storeId,
      storeSecret: account.storeSecret,
      homeserver: record.homeserver,
      userId: record.userId,
      deviceId: record.deviceId,
      sessionJson: record.sessionJson,
    );
  }
}

class _NativeFailedOpeningSession extends _NativeLogoutRecoverySession
    implements FailedOpeningSession {
  _NativeFailedOpeningSession(super.session, super.account);

  @override
  Future<void> logout() => session.logout().timeout(const Duration(seconds: 2));
}

Future<void> _removeLocalSignIn(
  StoredAccount account,
  SessionVault vault,
  String path,
) async {
  try {
    final intent = LogoutIntent(File('$path/remove-sign-in.intent.v1'));
    // The dedicated local marker prevents restart from reopening chat and does
    // not send the cached token to an unavailable or expired server.
    if (!await intent.exists) await intent.begin();
    await vault.preserveStoreKey(account);
    await vault.delete();
    await intent.clear();
  } catch (_) {
    throw const ChatFailure(
      'The saved sign-in could not be removed. Check local disk access and unlock secure storage, then retry.',
      kind: ChatFailureKind.storage,
      retryable: true,
    );
  }
}

class NativeBrowserLoginAttempt {
  NativeBrowserLoginAttempt({
    this.desktop = const DesktopServices(),
    this.storageRoot,
    SessionVault? vault,
    this.registry = const AccountRegistry(),
  }) : vault = vault ?? const SessionVault(),
       _registerAccount = vault == null;

  final DesktopServices desktop;
  final String? storageRoot;
  final SessionVault vault;
  final AccountRegistry registry;
  final bool _registerAccount;
  matrix.BrowserSignIn? _auth;
  final _cancellation = SignInCancellation();
  ValueListenable<bool> get canCancel => _cancellation.canCancel;
  void dispose() => _cancellation.dispose();

  Future<void> cancel() async {
    if (!_cancellation.cancel()) return;
    try {
      try {
        await desktop.invoke<void>('cancelAuthentication');
      } finally {
        await _auth?.cancel();
      }
    } catch (_) {
      _cancellation.allowCancellationRetry();
      rethrow;
    }
  }

  Future<OpenedNativeAccount> start({
    required String homeserver,
    String? clientId,
    bool privateBrowser = false,
  }) async {
    _cancellation.check();
    await _retryFailedOpenings(
      _registerAccount
          ? (registry.namespace, registry.storage)
          : _vaultScope(vault),
    );
    _cancellation.check();
    await (_registerAccount
        ? registry.checkAvailable()
        : vault.checkAvailable());
    _cancellation.check();
    await NativeAccountOpening.initialize();
    final attempt = await _NewNativeAccount.create(
      _registerAccount ? null : vault,
      registry,
      storageRoot,
    );
    try {
      _cancellation.check();
      _auth = await matrix.BrowserSignIn.begin(
        homeserver: homeserver,
        dataPath: attempt.path,
        storeSecret: attempt.secret,
        clientId: clientId,
      );
      _cancellation.check();
      final url = await _auth!.authorizationUrl();
      _cancellation.check();
      final callback = await desktop.authenticate(
        url,
        privateBrowser: privateBrowser,
      );
      _cancellation.check();
      return await _cancellation.commit(() async {
        // Callback exchange can create a server device. Disable cancellation
        // before exchanging, rather than waiting for the secure write.
        return attempt.complete(await _auth!.finish(callbackUrl: callback));
      });
    } catch (error, stack) {
      await attempt.closeSessionAfterFailure();
      if (error is matrix.CoreError) {
        Error.throwWithStackTrace(chatFailure(error), stack);
      }
      if (error is PlatformException) {
        Error.throwWithStackTrace(
          ChatFailure(error.message ?? 'Browser sign-in failed.'),
          stack,
        );
      }
      rethrow;
    } finally {
      _cancellation.finish();
      final auth = _auth;
      _auth = null;
      try {
        await auth?.cancel();
      } catch (_) {
        // Account acquisition owns the result; auth cleanup cannot replace it.
      }
      try {
        auth?.dispose();
      } catch (_) {
        // Preserve the acquisition result even if releasing auth fails.
      }
      await attempt.discardUncommittedStore();
    }
  }
}

/// A fresh store stays disposable until a secure write may have persisted it.
class _NewNativeAccount {
  _NewNativeAccount(
    this.vault,
    this.registry,
    this.storeId,
    this.secret,
    this.path,
  );

  static Future<_NewNativeAccount> create(
    SessionVault? vault,
    AccountRegistry registry,
    String? storageRoot,
  ) async {
    final storeId = secureRandomHex(16), secret = secureRandomHex(32);
    return _NewNativeAccount(
      vault,
      registry,
      storeId,
      secret,
      await _dataPath(storeId, storageRoot: storageRoot),
    );
  }

  final SessionVault? vault;
  final AccountRegistry registry;
  final String storeId, secret, path;
  matrix.ChatSession? _session;
  StoredAccount? _account;
  FailedAccountOpening? _failedOpening;
  bool _persistingAccount = false;

  Future<OpenedNativeAccount> complete(matrix.ChatSession session) async {
    _session = session;
    final record = await session.sessionRecord();
    final account = _account = StoredAccount(
      storeId: storeId,
      storeSecret: secret,
      homeserver: record.homeserver,
      userId: record.userId,
      deviceId: record.deviceId,
      sessionJson: record.sessionJson,
    );
    // A failing write can already have saved these credentials. Retain their
    // store even when the write or the subsequent workspace read reports failure.
    final SessionVault ownerVault;
    if (vault case final explicitVault?) {
      _persistingAccount = true;
      await explicitVault.write(account);
      ownerVault = explicitVault;
    } else {
      ownerVault = await registry.register(
        account,
        onPersisting: () => _persistingAccount = true,
      );
    }
    return _openWorkspace(session, account, ownerVault, path);
  }

  Future<void> closeSessionAfterFailure() async {
    final session = _session;
    if (_persistingAccount && session != null) {
      final ownerVault = vault ?? registry.vaultForAccount(storeId);
      await _finishFailedOpening(
        await _openingKey(ownerVault, path),
        _failedOpening ??= FailedAccountOpening(
          account: _account!,
          session: _NativeFailedOpeningSession(session, _account!),
          vault: ownerVault,
        ),
      );
      _session = null;
      return;
    }
    if (!_persistingAccount) {
      // Authentication can create a device before registry reads or validation
      // fail. Revoke that disposable session before discarding its store, while
      // preserving the acquisition error if the server is unavailable.
      try {
        await _session?.logout().timeout(const Duration(seconds: 2));
      } catch (_) {}
    }
    await _closeFailedSession(_session);
    _session = null;
  }

  Future<void> discardUncommittedStore() async {
    if (_persistingAccount) return;
    if (Platform.isWindows) {
      await discardWindowsSignInStore(Directory(path));
      return;
    }
    try {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      }
    } on FileSystemException {
      // Preserve the sign-in error if the store cannot be removed.
    }
  }
}

Future<String> _dataPath(String storeId, {String? storageRoot}) async {
  if (storageRoot == null && Platform.isWindows) {
    return (await const MethodChannel('dev.slopbot.bloat/desktop')
        .invokeMethod<String>('dataPath', {'storeId': storeId}))!;
  }
  final root = storageRoot ?? (await getApplicationSupportDirectory()).path;
  return '$root${Platform.pathSeparator}accounts${Platform.pathSeparator}$storeId';
}

Future<OpenedNativeAccount> _openWorkspace(
  matrix.ChatSession session,
  StoredAccount account,
  SessionVault vault,
  String path,
) async {
  final store = WorkspaceStore(
    file: File('$path/workspace.v1.enc'),
    accountId: account.storeId,
    storeSecret: account.storeSecret,
  );
  return OpenedNativeAccount._(
    session,
    account,
    vault,
    store,
    await store.read(),
  );
}

Future<void> _closeFailedSession(matrix.ChatSession? session) async {
  try {
    await session?.shutdown();
  } catch (_) {
    // Cleanup must preserve the original authentication/storage failure.
  }
  try {
    session?.dispose();
  } catch (_) {
    // Always attempt both cleanup steps without replacing that failure.
  }
}
