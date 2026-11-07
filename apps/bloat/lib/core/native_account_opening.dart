import 'dart:io';

import 'package:bloat_matrix/bloat_matrix.dart' as matrix;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../platform/desktop_services.dart';
import '../platform/logout_intent.dart';
import '../platform/session_vault.dart';
import '../platform/workspace_store.dart';
import 'account_lifecycle.dart';
import 'models.dart';
import 'native_model_adapters.dart';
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

  Future<void> closeAfterFailedAdoption() => _closeFailedSession(session);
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
    SessionVault vault = const SessionVault(),
    String? storageRoot,
  }) async {
    final account = await vault.read();
    if (account == null) return null;
    final path = await _dataPath(account.storeId, storageRoot: storageRoot);
    final intent = LogoutIntent(File('$path/logout.intent.v1'));
    if (await intent.exists) {
      Future<void> finishLogout() async {
        await intent.resume(
          revoke: () async {
            await initialize();
            final session = await matrix.ChatSession.restore(
              homeserver: account.homeserver,
              sessionJson: account.sessionJson,
              dataPath: path,
              storeSecret: account.storeSecret,
            );
            try {
              await session.logout();
            } finally {
              try {
                await session.shutdown();
              } finally {
                session.dispose();
              }
            }
          },
          deleteCredentials: () async {
            // An interrupted sign-out must archive the store key before
            // removing its last active copy. Failure leaves cleanup retryable.
            await vault.preserveStoreKey(account);
            await vault.delete();
          },
        );
      }

      try {
        await finishLogout();
      } catch (_) {
        throw LogoutCleanupFailure(retryCleanup: finishLogout);
      }
      return null;
    }
    await initialize();
    return coreCall(() async {
      matrix.ChatSession? session;
      try {
        session = await matrix.ChatSession.restore(
          homeserver: account.homeserver,
          sessionJson: account.sessionJson,
          dataPath: path,
          storeSecret: account.storeSecret,
        );
        return await _openWorkspace(session, account, vault, path);
      } catch (_) {
        await _closeFailedSession(session);
        rethrow;
      }
    });
  }

  static Future<OpenedNativeAccount> login({
    required String homeserver,
    required String username,
    required String password,
    SessionVault vault = const SessionVault(),
    String? storageRoot,
  }) async {
    await vault.checkAvailable();
    await initialize();
    final attempt = await _NewNativeAccount.create(vault, storageRoot);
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

class NativeBrowserLoginAttempt {
  NativeBrowserLoginAttempt({
    this.desktop = const DesktopServices(),
    this.storageRoot,
    this.vault = const SessionVault(),
  });

  final DesktopServices desktop;
  final String? storageRoot;
  final SessionVault vault;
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
  }) async {
    _cancellation.check();
    await vault.checkAvailable();
    _cancellation.check();
    await NativeAccountOpening.initialize();
    final attempt = await _NewNativeAccount.create(vault, storageRoot);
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
      final callback = await desktop.authenticate(url);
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
  _NewNativeAccount(this.vault, this.storeId, this.secret, this.path);

  static Future<_NewNativeAccount> create(
    SessionVault vault,
    String? storageRoot,
  ) async {
    final storeId = secureRandomHex(16), secret = secureRandomHex(32);
    return _NewNativeAccount(
      vault,
      storeId,
      secret,
      await _dataPath(storeId, storageRoot: storageRoot),
    );
  }

  final SessionVault vault;
  final String storeId, secret, path;
  matrix.ChatSession? _session;
  bool _persistingAccount = false;

  Future<OpenedNativeAccount> complete(matrix.ChatSession session) async {
    _session = session;
    final record = await session.sessionRecord();
    final account = StoredAccount(
      storeId: storeId,
      storeSecret: secret,
      homeserver: record.homeserver,
      userId: record.userId,
      deviceId: record.deviceId,
      sessionJson: record.sessionJson,
    );
    // A failing write can already have saved these credentials. Retain their
    // store even when the write or the subsequent workspace read reports failure.
    _persistingAccount = true;
    await vault.write(account);
    return _openWorkspace(session, account, vault, path);
  }

  Future<void> closeSessionAfterFailure() async {
    await _closeFailedSession(_session);
    _session = null;
  }

  Future<void> discardUncommittedStore() async {
    if (_persistingAccount) return;
    try {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      }
    } catch (_) {
      // Preserve the sign-in failure; an undeletable store stays protected.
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
