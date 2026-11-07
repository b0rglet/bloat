import 'dart:async';

import 'package:flutter/foundation.dart';

import 'session_vault.dart';
import '../core/models.dart';

// OAuth refreshes rotate tokens. Serialize keychain writes so an older token
// cannot overwrite a newer one, and retain the latest value if Keychain is locked.
class SessionPersistence {
  SessionPersistence(this.account, this.vault);
  StoredAccount account;
  final SessionVault vault;
  final warning = ValueNotifier<String?>(null);
  StoredAccount? _pending;
  Future<void>? _writing;
  Timer? _retry;
  bool _closed = false;

  void update(StoredAccount value) {
    if (_closed ||
        (value.sessionJson == account.sessionJson && _pending == null)) {
      return;
    }
    _pending = value;
    unawaited(flush());
  }

  Future<void> flush() async {
    if (_closed) return;
    if (_writing != null) return _writing;
    _retry?.cancel();
    _retry = null;
    _writing = _drain();
    await _writing;
    _writing = null;
    if (_pending != null && _retry == null && !_closed) await flush();
  }

  Future<void> _drain() async {
    while (_pending != null && !_closed) {
      final next = _pending!;
      try {
        await vault.write(next);
        account = next;
        if (identical(_pending, next)) _pending = null;
        if (!_closed) warning.value = null;
      } catch (_) {
        if (_closed) return;
        warning.value = defaultTargetPlatform == TargetPlatform.windows
            ? 'Your refreshed session could not be saved to Windows secure storage. Check disk access and keep Bloat open while it retries.'
            : 'Your refreshed session could not be saved to Keychain. Unlock Keychain and keep Bloat open while it retries.';
        _retry = Timer(const Duration(seconds: 10), () => unawaited(flush()));
        return;
      }
    }
  }

  Future<void> flushChecked() async {
    await flush();
    if (_pending != null) {
      throw ChatFailure(
        defaultTargetPlatform == TargetPlatform.windows
            ? 'The refreshed session has not been saved to Windows secure storage. Check disk access and retry before quitting.'
            : 'The refreshed session has not been saved to Keychain. Unlock Keychain and retry before quitting.',
      );
    }
  }

  Future<void> close() async {
    if (_closed) return;
    // Keep the writer and retry path live if the latest rotation cannot be
    // saved; closing must never silently abandon a pending secure write.
    await flushChecked();
    _closed = true;
    _retry?.cancel();
    warning.dispose();
  }

  /// Revoked credentials must never be written after their deletion. Stop
  /// retries first, then wait for an already running secure write to settle.
  Future<void> discard() async {
    if (_closed) return;
    _closed = true;
    _pending = null;
    _retry?.cancel();
    _retry = null;
    await _writing;
    warning.dispose();
  }
}
