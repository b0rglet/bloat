/// Time zones people share on their profiles (`m.tz`, MSC4175). Bloat shares
/// this device's zone and shows other people's only while Share my time zone
/// is on; it is off until the user turns it on.
library;

/// An account that reads and shares profile time zones.
abstract interface class ProfileTimeZoneBackend {
  /// The IANA zone [userId] shares, or null when they share none.
  Future<String?> profileTimeZone(String userId);

  /// Shares [zone] on this account's profile; null stops sharing one.
  Future<void> setProfileTimeZone(String? zone);
}

/// The system's time-zone rules, by IANA zone name.
abstract interface class TimeZoneRules {
  /// Whether this platform provides them.
  bool get supported;

  /// This device's zone, or null when the system names none.
  Future<String?> current();

  /// [zone]'s UTC offset at [instant], or null for a zone the system does not
  /// know.
  Future<Duration?> offsetAt(String zone, DateTime instant);
}

/// Zones other people share, looked up when first needed and kept for an
/// hour. A lookup that fails is tried again after five minutes.
class ProfileTimeZones {
  ProfileTimeZones({DateTime Function()? clock})
    : _clock = clock ?? DateTime.now;

  static const _kept = Duration(hours: 1);
  static const _retry = Duration(minutes: 5);
  static const _limit = 512;

  final DateTime Function() _clock;
  final _entries = <String, ({String? zone, DateTime until})>{};
  final _pending = <String, Future<String?>>{};

  /// The zone [userId] shares, read through [backend] unless it was read
  /// within the hour.
  Future<String?> lookup(String userId, ProfileTimeZoneBackend backend) {
    final entry = _entries[userId];
    if (entry != null && _clock().isBefore(entry.until)) {
      return Future.value(entry.zone);
    }
    return _pending[userId] ??= () async {
      try {
        final zone = await backend.profileTimeZone(userId);
        _store(userId, zone, _kept);
        return zone;
      } on Object {
        _store(userId, null, _retry);
        return null;
      } finally {
        _pending.remove(userId);
      }
    }();
  }

  void _store(String userId, String? zone, Duration kept) {
    _entries.remove(userId);
    if (_entries.length >= _limit) _entries.remove(_entries.keys.first);
    _entries[userId] = (zone: zone, until: _clock().add(kept));
  }

  /// Forgets every zone read, as when sharing is turned off.
  void clear() => _entries.clear();
}
