import Foundation

// Uses the system's time-zone rules; changes no settings.
@main struct TimeZoneTests {
  static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

  static func main() {
    let offset = DesktopTimeZones.offset
    precondition(offset("America/Chicago", date("2026-01-15T12:00:00Z")) == -6 * 3600)
    precondition(offset("America/Chicago", date("2026-07-01T12:00:00Z")) == -5 * 3600)
    // Daylight time starts at 02:00 CST, 08:00 UTC.
    precondition(offset("America/Chicago", date("2026-03-08T07:59:59Z")) == -6 * 3600)
    precondition(offset("America/Chicago", date("2026-03-08T08:00:00Z")) == -5 * 3600)
    precondition(offset("America/Chicago", date("2090-07-01T12:00:00Z")) == -5 * 3600)
    precondition(offset("Asia/Kathmandu", date("2026-07-01T12:00:00Z")) == 5 * 3600 + 45 * 60)
    // Lord Howe Island moves its clocks by half an hour.
    precondition(offset("Australia/Lord_Howe", date("2026-01-15T12:00:00Z")) == 11 * 3600)
    precondition(offset("Australia/Lord_Howe", date("2026-07-01T12:00:00Z")) == 10 * 3600 + 1800)
    precondition(offset("Europe/Dublin", date("2026-01-15T12:00:00Z")) == 0)
    precondition(offset("Europe/Dublin", date("2026-07-01T12:00:00Z")) == 3600)
    precondition(offset("Etc/GMT+5", date("2026-07-01T12:00:00Z")) == -5 * 3600)
    precondition(offset("UTC", date("2026-07-01T12:00:00Z")) == 0)
    precondition(offset("GMT+0", date("2026-07-01T12:00:00Z")) == 0)

    precondition(offset("Mars/Olympus", date("2026-07-01T12:00:00Z")) == nil)
    // Foundation would invent these as fixed offsets east of UTC.
    precondition(offset("GMT+5", date("2026-07-01T12:00:00Z")) == nil)
    // ICU's legacy abbreviations are no IANA zones: BST would be Dhaka.
    precondition(TimeZone(identifier: "BST") != nil)
    precondition(offset("BST", date("2026-07-01T12:00:00Z")) == nil)
    precondition(offset("IST", date("2026-07-01T12:00:00Z")) == nil)
    precondition(offset("EST", date("2026-07-01T12:00:00Z")) == -5 * 3600)
    precondition(offset("Europe/London", date("2026-07-01T12:00:00Z")) == 3600)
    precondition(offset("Europe", date("2026-07-01T12:00:00Z")) == nil)
    precondition(offset("UTC-0530", date("2026-07-01T12:00:00Z")) == nil)

    for name in ["", "/America/Chicago", "America//Chicago", "America/Chicago/", "../etc/passwd",
      "America/./Chicago", "America/Chi cago", "America/Chicago\n", "Europe/Zürich",
      String(repeating: "A", count: 65)] {
      precondition(!DesktopTimeZones.isZoneName(name), name)
      precondition(offset(name, date("2026-07-01T12:00:00Z")) == nil, name)
    }
    precondition(DesktopTimeZones.isZoneName(String(repeating: "A", count: 64)))
    precondition(DesktopTimeZones.isZoneName("America/Argentina/Buenos_Aires"))
    precondition(DesktopTimeZones.isZoneName("America/Port-au-Prince"))

    let current = DesktopTimeZones.current()
    precondition(current.map { DesktopTimeZones.isZoneName($0) && offset($0, Date()) != nil } ?? true)
    // Run with a fixed offset in TZ, Foundation names the zone GMT+0300,
    // which is no IANA name and must not be shared.
    if ProcessInfo.processInfo.environment["TZ"] == "UTC+3" {
      precondition(TimeZone.current.identifier == "GMT+0300")
      precondition(current == nil)
    }
    print("Time zones: Foundation offsets, half-hour and negative daylight time, and name checks passed.")
  }
}
