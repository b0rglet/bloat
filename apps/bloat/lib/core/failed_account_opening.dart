import '../platform/session_vault.dart';

/// A native account that was acquired but could not be handed to chat.
abstract interface class FailedOpeningSession {
  Future<void> shutdown();
  Future<StoredAccount> sessionRecord();
  Future<void> logout();
  void dispose();
}

bool _sameIdentity(StoredAccount first, StoredAccount second) =>
    first.storeId == second.storeId &&
    first.storeSecret == second.storeSecret &&
    first.userId == second.userId &&
    first.deviceId == second.deviceId &&
    first.homeserver == second.homeserver;

/// Failure cleanup is orderly: seal SDK refresh and save its final credentials
/// before releasing ownership. A failed step keeps this owner available for
/// retry, separately from either sign-out recovery or the process-quit policy.
class FailedAccountOpening {
  FailedAccountOpening({
    required this.account,
    required this.session,
    required this.vault,
  });

  final StoredAccount account;
  final FailedOpeningSession session;
  final SessionVault vault;
  Future<void>? _running;
  StoredAccount? _finalAccount;
  bool _stopped = false, _saved = false, _finished = false;

  Future<void> run() => _running ??= _run().whenComplete(() => _running = null);

  Future<void> _run() async {
    if (_finished) return;
    if (!_saved) {
      // A registry read first recovers an ambiguous registration journal. An
      // absent record must never be recreated: the add may not have committed,
      // or the user may already have deliberately removed the saved sign-in.
      final saved = await vault.read();
      if (saved == null) {
        // An ambiguous add cannot be distinguished from a deliberate removal
        // that retained local history. Keep the encrypted store and only its
        // archival key, without recreating credentials or catalog membership.
        await vault.preserveStoreKey(account);
        if (!_stopped) {
          // This session has no durable owner. Revocation is best effort, as
          // with an ordinary rejected new login; it must not create a record.
          try {
            await session.logout();
          } catch (_) {}
          await session.shutdown();
          _stopped = true;
        }
      } else {
        if (!_sameIdentity(saved, account)) {
          throw const FormatException('Account credential identity changed');
        }
        if (!_stopped) {
          await session.shutdown();
          _stopped = true;
        }
        final current = _finalAccount ??= await session.sessionRecord();
        if (!_sameIdentity(current, account)) {
          throw const FormatException('Native account identity changed');
        }
        if (current.sessionJson != saved.sessionJson) {
          await vault.write(current);
        }
      }
      _saved = true;
    }
    session.dispose();
    _finished = true;
  }
}

typedef FailedOpeningKey = ({Object scope, String path});

/// The original vault and native owner survive a failed checkpoint. A retry
/// must finish that owner before reading credentials or reopening its store.
class FailedAccountOpenings {
  final _owners = <FailedOpeningKey, FailedAccountOpening>{};

  bool hasScope(Object scope) => _owners.keys.any((key) => key.scope == scope);

  Future<void> retainAndFinish(
    FailedOpeningKey key,
    FailedAccountOpening owner,
  ) async {
    final previous = _owners.putIfAbsent(key, () => owner);
    if (!identical(previous, owner)) {
      throw StateError('An account opening already owns this store');
    }
    await retry(key);
  }

  Future<bool> retry(FailedOpeningKey key) async {
    final owner = _owners[key];
    if (owner == null) return false;
    await owner.run();
    if (identical(_owners[key], owner)) _owners.remove(key);
    return true;
  }

  Future<void> retryScope(Object scope) async {
    for (final key
        in _owners.keys.where((key) => key.scope == scope).toList()) {
      await retry(key);
    }
  }
}
