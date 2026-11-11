import Foundation

@main struct QuitProbeDeadlineTests {
  static func main() {
    precondition(quitProbeDeadline([:]) == 180)
    precondition(quitProbeDeadline(["host_timeout_seconds": 180]) == 180)
    precondition(quitProbeDeadline(["host_timeout_seconds": 21600]) == 21600)
    for invalid: Any in [179, 21601, "600", true, NSNull()] {
      precondition(quitProbeDeadline(["host_timeout_seconds": invalid]) == nil)
    }
    print("Private quit host watchdog boundaries passed.")
  }
}
