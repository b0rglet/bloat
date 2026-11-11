import Cocoa
import Darwin
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationWillFinishLaunching(_ notification: Notification) {
    AppProcessOwner.requirePrimary()
    super.applicationWillFinishLaunching(notification)
  }

  let quitPresentation = AppQuitPresentation()
  private var aboutChannel: FlutterMethodChannel?
  private var settingsChannel: FlutterMethodChannel?
  private var windowHost: AppWindowHost?

  // Fixture bundles explicitly keep their existing runApp/implicit-view entrypoints.
  var usesMultiWindow: Bool {
    let value = Bundle.main.object(forInfoDictionaryKey: "BloatMultiWindow")
    if let enabled = value as? Bool { return enabled }
    return (value as? NSString)?.boolValue ?? false
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    guard usesMultiWindow else { return }
    guard let host = makeAppWindowHost(delegate: self) else {
      NSLog("Bloat could not initialize its native window host.")
      Darwin.exit(EXIT_FAILURE)
    }
    windowHost = host
  }

  func attachAboutMenu(_ messenger: FlutterBinaryMessenger) {
    aboutChannel = FlutterMethodChannel(name: "dev.slopbot.bloat/about", binaryMessenger: messenger)
  }

  func attachSettingsMenu(_ messenger: FlutterBinaryMessenger) {
    settingsChannel = FlutterMethodChannel(name: "dev.slopbot.bloat/settings", binaryMessenger: messenger)
  }

  @objc func showBloatSettings(_ sender: Any?) {
    guard !quitPresentation.isWithdrawn else { return }
    settingsChannel?.invokeMethod("show", arguments: nil) { [weak self] result in
      guard let self = self, result as? Bool == true,
            !self.quitPresentation.isWithdrawn else { return }
      // The Dart window owner reveals Settings itself. Revealing main here
      // would immediately steal focus back from the newly opened window.
      guard !self.usesMultiWindow else { return }
      self.quitPresentation.showMainWindow()
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  @objc func showBloatAbout(_ sender: Any?) {
    guard !quitPresentation.isWithdrawn else { return }
    aboutChannel?.invokeMethod("show", arguments: nil) { [weak self] result in
      guard let self = self, result as? Bool == true,
            !self.quitPresentation.isWithdrawn else { return }
      // About owns its native presentation and focus, just like Settings.
      guard !self.usesMultiWindow else { return }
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
