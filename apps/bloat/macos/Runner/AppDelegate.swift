import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationWillFinishLaunching(_ notification: Notification) {
    AppProcessOwner.requirePrimary()
    super.applicationWillFinishLaunching(notification)
  }

  let quitPresentation = AppQuitPresentation()
  private var aboutChannel: FlutterMethodChannel?

  func attachAboutMenu(_ messenger: FlutterBinaryMessenger) {
    aboutChannel = FlutterMethodChannel(name: "dev.slopbot.bloat/about", binaryMessenger: messenger)
  }

  @objc func showBloatAbout(_ sender: Any?) {
    aboutChannel?.invokeMethod("show", arguments: nil) { [weak self] result in
      guard let self = self, result as? Bool == true,
            !self.quitPresentation.isWithdrawn else { return }
      self.quitPresentation.showMainWindow()
      NSApp.activate(ignoringOtherApps: true)
    }
  }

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
    quitPresentation.showMainWindow()
    NSApp.activate(ignoringOtherApps: true)
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
