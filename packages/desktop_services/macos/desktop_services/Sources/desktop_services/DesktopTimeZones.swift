import Foundation

/// The system's time-zone rules by IANA identifier, such as `Europe/Berlin`.
enum DesktopTimeZones {
  private static let characters = CharacterSet(charactersIn:
    "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/_+-")

  /// Whether [name] has the form of a zone identifier, as the Dart side checks.
  static func isZoneName(_ name: String) -> Bool {
    !name.isEmpty && name.utf16.count <= 64 && !name.hasPrefix("/")
      && name.unicodeScalars.allSatisfy { characters.contains($0) }
      && name.split(separator: "/", omittingEmptySubsequences: false)
        .allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
  }

  /// The current system zone, re-read so a changed setting is seen, or nil
  /// when the system does not name it as an IANA zone. A fixed offset, as
  /// from `TZ=UTC+3`, is named `GMT+0300`, which no IANA reader knows.
  static func current() -> String? {
    NSTimeZone.resetSystemTimeZone()
    let identifier = TimeZone.current.identifier
    return isZoneName(identifier) && !inventedOffset(identifier) && inDatabase(identifier)
      ? identifier : nil
  }

  /// [zone]'s UTC offset in seconds at [date], or nil for an unknown zone.
  static func offset(zone: String, at date: Date) -> Int? {
    guard isZoneName(zone), !inventedOffset(zone), inDatabase(zone),
      let rules = TimeZone(identifier: zone) else { return nil }
    return rules.secondsFromGMT(for: date)
  }

  /// Whether the system's IANA zone database has [zone], as Linux requires.
  /// Foundation also takes ICU's legacy abbreviations, which name other
  /// places: `BST` is Asia/Dhaka there and `IST` is Asia/Kolkata. [zone] has
  /// passed [isZoneName], so it stays inside the database's directory.
  private static func inDatabase(_ zone: String) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: "/usr/share/zoneinfo/\(zone)", isDirectory: &directory)
      && !directory.boolValue
  }

  /// Foundation makes a fixed zone for names such as `GMT+5`, east of UTC,
  /// which IANA does not have; its `Etc/GMT+5` is west. Only `GMT+0` and
  /// `GMT-0` are IANA names of that form.
  private static func inventedOffset(_ zone: String) -> Bool {
    (zone.hasPrefix("GMT+") || zone.hasPrefix("GMT-") || zone.hasPrefix("UTC+") || zone.hasPrefix("UTC-"))
      && zone != "GMT+0" && zone != "GMT-0"
  }
}
