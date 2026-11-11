import Foundation

// Private host input only. Malformed explicit values never remove or silently
// reset the watchdog. All ordinary probes retain their original 180 seconds.
func quitProbeDeadline(_ config: [String: Any]) -> TimeInterval? {
  guard let supplied = config["host_timeout_seconds"] else { return 180 }
  guard let seconds = supplied as? Int, (180...21600).contains(seconds) else { return nil }
  return TimeInterval(seconds)
}
