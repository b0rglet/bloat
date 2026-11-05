// Capture just the owned Bloat fixture window, never unrelated desktop content.
import AppKit
import ApplicationServices

let args = Array(CommandLine.arguments.dropFirst())
guard args.count == 2, let pid = Int32(args[0]),
  let app = NSRunningApplication(processIdentifier: pid),
  ["dev.slopbot.bloat", "dev.slopbot.bloat.notification-lifecycle"].contains(app.bundleIdentifier ?? ""),
  let windows = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
  let window = windows.first(where: {
    $0[kCGWindowOwnerPID as String] as? Int32 == pid &&
      $0[kCGWindowLayer as String] as? Int == 0 &&
      (($0[kCGWindowBounds as String] as? [String: Any])?["Width"] as? Double ?? 0) > 400
  }), let number = window[kCGWindowNumber as String] as? Int else { exit(2) }
let capture = Process()
capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
capture.arguments = ["-x", "-l", String(number), args[1]]
do { try capture.run(); capture.waitUntilExit(); exit(capture.terminationStatus) }
catch { exit(3) }
