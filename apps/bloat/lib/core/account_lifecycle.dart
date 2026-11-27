import 'package:flutter/foundation.dart';

import 'models.dart';

/// Browser authentication is cancellable until exchanging the callback starts.
/// Token exchange can create a server session, so finishing then owns the outcome.
class SignInCancellation {
  final _available = ValueNotifier(true);
  bool _cancelled = false, _committing = false, _finished = false;
  ValueListenable<bool> get canCancel => _available;

  void check() {
    if (_cancelled) {
      throw const ChatFailure('Browser sign-in was cancelled.');
    }
    if (_finished || _committing) {
      throw StateError('This browser sign-in attempt has already completed.');
    }
  }

  bool cancel() {
    if (!_available.value) return false;
    _cancelled = true;
    _available.value = false;
    return true;
  }

  /// Retrying an OS cancellation never makes the account committable again.
  void allowCancellationRetry() {
    if (_cancelled && !_finished) _available.value = true;
  }

  Future<T> commit<T>(Future<T> Function() saveAndOpen) async {
    check();
    _committing = true;
    _available.value = false;
    return saveAndOpen();
  }

  void finish() {
    _finished = true;
    _available.value = false;
  }

  void dispose() {
    finish();
    _available.dispose();
  }
}

class PendingSignOutFailure extends ChatFailure {
  const PendingSignOutFailure()
    : super(
        'Could not finish signing out. Bloat will retry sign-out on the next launch.',
        retryable: true,
      );
}

/// Interrupted sign-out stays outside chat while revocation or cleanup retries.
class LogoutCleanupFailure extends ChatFailure {
  const LogoutCleanupFailure({this.retryCleanup, this.prepareLocalRemoval})
    : super(
        'Sign-out cleanup could not finish. Check your connection and unlock secure storage, then retry.',
        kind: ChatFailureKind.storage,
        retryable: true,
      );
  final Future<void> Function()? retryCleanup;
  final Future<void> Function()? prepareLocalRemoval;
}

/// Attempt every cleanup, and retry only steps that have not completed. This
/// prevents a failed Keychain delete from repeating disposed-owner cleanup.
class LogoutCleanup {
  LogoutCleanup(this.steps, {this.onComplete});
  final List<Future<void> Function()> steps;
  final Future<void> Function()? onComplete;
  final _completed = <int>{};
  Future<void>? _running;
  bool _finished = false;

  Future<void> run() => _running ??= _run().whenComplete(() => _running = null);

  Future<void> _run() async {
    if (_finished) return;
    for (var i = 0; i < steps.length; i++) {
      if (_completed.contains(i)) continue;
      try {
        await steps[i]();
        _completed.add(i);
      } catch (_) {
        // Other owners and credential cleanup still need their own attempt.
      }
    }
    if (_completed.length != steps.length) {
      throw const LogoutCleanupFailure();
    }
    try {
      await onComplete?.call();
      _finished = true;
    } catch (_) {
      throw const LogoutCleanupFailure();
    }
  }
}
