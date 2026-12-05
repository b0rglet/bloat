/// Share my time zone: puts this device's zone on each account's profile
/// while the setting is on, and takes it off again when it is turned off.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'profile_time_zones.dart';

/// An account whose profile zone Bloat keeps.
typedef TimeZoneAccount = ({String userId, ProfileTimeZoneBackend backend});

/// Keeps each account's profile zone matching Share my time zone.
///
/// Writes to one account run one at a time, and each reads the setting when
/// it runs, so a quick on and off ends with the last choice on the server.
/// The zone put on each account is saved through [onSharesChanged] before
/// it is written, so it is removed even after a restart or while an account
/// was not open when sharing was turned off. A zone the profile no longer
/// has, because another client changed or removed it, is left alone.
class TimeZoneSharing {
  TimeZoneSharing({
    required this.onSharesChanged,
    this.onRetry,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  /// How long a zone this app wrote is trusted before the profile is read
  /// again to see whether another client changed it.
  static const fresh = Duration(minutes: 10);

  /// When a failed write or removal is tried again.
  static const retryAfter = Duration(minutes: 5);

  /// Called with every account's shared zone after it changes, to be saved.
  final void Function(Map<String, String> shares) onSharesChanged;

  /// Called [retryAfter] a failed write, to sync again with the accounts
  /// open then.
  final VoidCallback? onRetry;

  final DateTime Function() _clock;
  final _shares = <String, String>{};
  final _confirmed = <String, ({String zone, DateTime at})>{};
  final _queues = <String, Future<void>>{};
  Timer? _retry;
  bool _share = false;
  bool _disposed = false;

  /// The accounts still to have this device's zone removed, while sharing is
  /// off: offline, failing, or not open since it was turned off.
  final pendingRemovals = ValueNotifier<Set<String>>(const {});

  /// The zone this app put on each account, by account ID.
  Map<String, String> get shares => Map.unmodifiable(_shares);

  /// Adds the zones saved by an earlier run.
  void restore(Map<String, String> saved) {
    for (final MapEntry(:key, :value) in saved.entries) {
      _shares.putIfAbsent(key, () => value);
    }
    _publish();
  }

  /// Brings every account in [accounts] to [share], with [zone] (read when
  /// each write runs) as this device's zone. Returns when they are done.
  Future<void> sync({
    required bool share,
    required Future<String?> Function() zone,
    required Map<String, TimeZoneAccount> accounts,
  }) {
    _share = share;
    _publish();
    return Future.wait([
      for (final MapEntry(key: id, value: account) in accounts.entries)
        _enqueue(id, () => _step(id, account, zone)),
    ]);
  }

  /// Removes this device's zone from an account that is being signed out,
  /// and forgets it whether or not that works: the session is ending.
  Future<void> release(String id, TimeZoneAccount account) async {
    final zone = _shares[id];
    if (zone == null) return;
    try {
      await _enqueue(
        id,
        () => _remove(id, account, zone),
      ).timeout(const Duration(seconds: 5));
    } on Object {
      // Signing out goes ahead.
    }
    _forget(id);
  }

  /// Forgets the accounts not in [ids], which are no longer signed in here.
  void retain(Set<String> ids) {
    for (final id in _shares.keys.where((id) => !ids.contains(id)).toList()) {
      _forget(id);
    }
  }

  void _forget(String id) {
    _confirmed.remove(id);
    if (_shares.remove(id) != null) _changed();
  }

  Future<void> _enqueue(String id, Future<void> Function() step) {
    final next = (_queues[id] ?? Future<void>.value()).then((_) async {
      if (_disposed) return;
      try {
        await step();
      } on Object {
        _scheduleRetry();
      }
    });
    _queues[id] = next;
    return next;
  }

  Future<void> _step(
    String id,
    TimeZoneAccount account,
    Future<String?> Function() current,
  ) async {
    if (!_share) {
      _confirmed.remove(id);
      if (_shares[id] case final zone?) await _remove(id, account, zone);
      return;
    }
    final zone = await current();
    if (zone == null || !_share || _disposed) return;
    final confirmed = _confirmed[id];
    if (confirmed != null && confirmed.zone == zone) {
      if (_clock().difference(confirmed.at) < fresh) return;
      // Another device or client may have changed it since.
      if (await account.backend.profileTimeZone(account.userId) == zone) {
        _confirmed[id] = (zone: zone, at: _clock());
        return;
      }
      if (!_share) return;
    }
    if (_shares[id] != zone) {
      _shares[id] = zone;
      _changed();
    }
    _confirmed.remove(id);
    await account.backend.setProfileTimeZone(zone);
    _confirmed[id] = (zone: zone, at: _clock());
  }

  Future<void> _remove(String id, TimeZoneAccount account, String zone) async {
    // Only the zone this app put there is removed.
    final current = await account.backend.profileTimeZone(account.userId);
    if (current == zone) await account.backend.setProfileTimeZone(null);
    _confirmed.remove(id);
    if (_shares[id] == zone) {
      _shares.remove(id);
      _changed();
    }
  }

  void _changed() {
    onSharesChanged(Map.unmodifiable(_shares));
    _publish();
  }

  void _publish() {
    if (_disposed) return;
    final pending = _share ? const <String>{} : _shares.keys.toSet();
    if (!setEquals(pending, pendingRemovals.value)) {
      pendingRemovals.value = Set.unmodifiable(pending);
    }
  }

  void _scheduleRetry() {
    if (_disposed || onRetry == null || _retry?.isActive == true) return;
    _retry = Timer(retryAfter, () {
      if (!_disposed) onRetry!();
    });
  }

  void dispose() {
    _disposed = true;
    _retry?.cancel();
    pendingRemovals.dispose();
  }
}
