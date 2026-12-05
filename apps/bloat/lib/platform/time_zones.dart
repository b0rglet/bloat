import 'package:desktop_services/desktop_services.dart' as os;
import 'package:flutter/foundation.dart';

import '../core/profile_time_zones.dart';

/// This device's time-zone rules from the desktop services plugin: macOS and
/// Linux so far. Elsewhere they report themselves unsupported.
class SystemTimeZoneRules implements TimeZoneRules {
  const SystemTimeZoneRules();

  os.DesktopTimeZones get _zones => const os.DesktopServices().timeZones;

  @override
  bool get supported => _zones.supported;

  @override
  Future<String?> current() => _zones.current();

  @override
  Future<Duration?> offsetAt(String zone, DateTime instant) async =>
      // Other people's profiles are untrusted; a malformed name is no zone.
      os.DesktopTimeZones.isZoneName(zone)
      ? _zones.offsetAt(zone, instant)
      : null;
}

/// The rules the app uses. Tests replace them.
TimeZoneRules timeZoneRules = const SystemTimeZoneRules();

/// Other people's shared zones, for the whole app.
final profileTimeZones = ProfileTimeZones();

/// How many accounts this device's zone is still to be removed from, after
/// Share my time zone was turned off. The app keeps it; Settings shows it.
final timeZoneRemovals = ValueNotifier<int>(0);
