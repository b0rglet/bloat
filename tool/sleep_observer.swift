// Host-only evidence of real machine sleep/wake; no desktop contents or secrets.
import AppKit
import Foundation

let center = NSWorkspace.shared.notificationCenter
let observations = [
  center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
    print("BLOAT_SYSTEM_WILL_SLEEP"); fflush(stdout)
  },
  center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
    print("BLOAT_SYSTEM_DID_WAKE"); fflush(stdout)
  },
]
print("BLOAT_SLEEP_OBSERVER_READY"); fflush(stdout)
RunLoop.main.run()
