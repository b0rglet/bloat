import '../platform/logout_intent.dart';
import '../platform/session_vault.dart';
import 'account_lifecycle.dart';

/// Temporary native ownership used only to finish an interrupted sign-out.
abstract interface class LogoutRecoverySession {
  Future<void> logout();

  /// Seal token refresh while leaving the final session record readable.
  Future<void> shutdown();
  Future<StoredAccount> sessionRecord();
  void dispose();
}

class PendingLogoutRecovery {
  PendingLogoutRecovery({
    required this._account,
    required this.vault,
    required this.intent,
    required this.openSession,
  });

  StoredAccount _account;
  final SessionVault vault;
  final LogoutIntent intent;
  final Future<LogoutRecoverySession> Function(StoredAccount) openSession;
  LogoutRecoverySession? _session;
  Future<void>? _running;
  bool _stopped = false, _checkpointSaved = false, _revoked = false;
  bool _finished = false;

  Future<void> run() => _running ??= _run().whenComplete(() => _running = null);

  Future<void> _run() async {
    if (_finished) return;
    try {
      await intent.resume(
        revoke: _revoke,
        deleteCredentials: () async {
          // The archived key must exist before removing its last active copy.
          await vault.preserveStoreKey(_account);
          await vault.delete();
        },
      );
      _finished = true;
    } catch (_) {
      throw LogoutCleanupFailure(
        retryCleanup: run,
        prepareLocalRemoval: _prepareLocalRemoval,
      );
    }
  }

  Future<void> _prepareLocalRemoval() async {
    if (_session == null) return;
    if (_revoked) {
      await _stopSession();
      _releaseSession();
    } else {
      await _checkpointFailedSession();
    }
  }

  Future<void> _revoke() async {
    if (!_revoked) {
      // A failed secure save retains the previous native owner. Finish its
      // checkpoint before opening the same store again or retrying revocation.
      if (_session != null) await _checkpointFailedSession();
      final session = _session = await openSession(_account);
      try {
        await session.logout();
      } catch (_) {
        await _checkpointFailedSession();
        rethrow;
      }
      _revoked = true;
    }
    // Remember revocation even if native teardown or the durable marker fails.
    await _stopSession();
    _releaseSession();
  }

  Future<void> _checkpointFailedSession() async {
    if (!_checkpointSaved) {
      // Logout can refresh a token before its network retry fails. Seal further
      // rotation, then save the final SDK snapshot before releasing ownership.
      // Any failure retains this owner and its current credentials for retry.
      await _stopSession();
      _account = await _session!.sessionRecord();
      await vault.write(_account);
      _checkpointSaved = true;
    }
    _releaseSession();
  }

  Future<void> _stopSession() async {
    if (_session != null && !_stopped) {
      await _session!.shutdown();
      _stopped = true;
    }
  }

  void _releaseSession() {
    _session?.dispose();
    _session = null;
    _stopped = false;
    _checkpointSaved = false;
  }
}
