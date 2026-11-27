import 'dart:io';

/// A nonsecret sign-out intent prevents a cached revoked account from reopening
/// after a crash or failed Keychain deletion. Credentials stay in the vault.
class LogoutIntent {
  LogoutIntent(this.file);
  final File file;

  Future<bool> get exists => file.exists();

  Future<void> begin() async {
    if (await exists) return;
    await file.parent.create(recursive: true);
    await file.writeAsString('pending\n', flush: true);
  }

  Future<void> revoked() async {
    // A partial write is conservatively treated as pending on restart.
    await file.writeAsString('revoked\n', flush: true);
  }

  Future<void> clear() async {
    if (await file.exists()) await file.delete();
  }

  Future<void> resume({
    required Future<void> Function() revoke,
    required Future<void> Function() deleteCredentials,
  }) async {
    if (!await exists) return;
    if (await file.readAsString() != 'revoked\n') {
      // The process may have stopped before receiving the server's reply.
      // Native logout treats an already invalid token as successful sign-out.
      await revoke();
      await revoked();
    }
    await deleteCredentials();
    await clear();
  }
}
