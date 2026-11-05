import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  let quitPresentation = AppQuitPresentation()

  @objc func requestUserQuit(_ sender: Any?) {
    quitPresentation.requestUserQuit(sender)
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    quitPresentation.beginFromAppKit()
    return quitPresentation.finishTerminationIfApproved(super.applicationShouldTerminate(sender))
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if quitPresentation.reopen() { return true }
    NSApp.windows.first(where: { $0 is MainFlutterWindow })?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
