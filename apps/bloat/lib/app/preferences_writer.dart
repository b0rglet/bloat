import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../platform/app_preferences.dart';

/// Coalesces shared preferences independently of account and window lifetimes.
/// The app chooses the snapshot; this owner schedules and retries secure writes.
class PreferencesWriter extends ChangeNotifier {
  PreferencesWriter(this.store);

  final AppPreferencesStore store;
  AppPreferences? _pending;
  Future<void>? _saving;
  Timer? _timer;
  String? _signature;
  String? _warning;
  bool _disposed = false;

  String? get warning => _warning;

  void schedule(AppPreferences value) {
    if (_disposed) return;
    final signature = jsonEncode(value.toJson());
    if (signature == _signature) return;
    _signature = signature;
    _pending = value;
    _timer ??= Timer(const Duration(milliseconds: 200), () {
      _timer = null;
      unawaited(flush().catchError((Object _) {}));
    });
  }

  /// Completes only after all snapshots admitted during this save are durable.
  /// Failed writes retain the latest snapshot for an explicit retry.
  Future<void> flush() async {
    _timer?.cancel();
    _timer = null;
    // Do not publish an already-completed empty drain as an in-flight save:
    // a new snapshot and a checked flush can arrive before its cleanup runs.
    while (_pending != null || _saving != null) {
      await (_saving ??= _drain().whenComplete(() => _saving = null));
    }
    // Updates received during an active write may have armed a later timer;
    // the drain already saved them, so no empty follow-up flush is needed.
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _drain() async {
    while (_pending != null) {
      final next = _pending!;
      try {
        await store.write(next);
        if (identical(_pending, next)) _pending = null;
        _setWarning(null);
      } catch (_) {
        _setWarning(
          'App settings could not be saved. Check secure storage and retry.',
        );
        rethrow;
      }
    }
  }

  void _setWarning(String? value) {
    if (_disposed || value == _warning) return;
    _warning = value;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    // A checked flush already in progress still owns its pending snapshots.
    // Teardown stops new scheduling and UI notifications, not that write.
    super.dispose();
  }
}
