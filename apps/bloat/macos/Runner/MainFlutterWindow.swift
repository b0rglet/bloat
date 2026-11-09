import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  private var desktopPreferences: DesktopPreferences?
  override func awakeFromNib() {
    AppProcessOwner.requirePrimary()
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 760, height: 560)
    self.setContentSize(NSSize(width: 1180, height: 780))
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    desktopPreferences = DesktopPreferences(controller: flutterViewController)
    (NSApp.delegate as? AppDelegate)?.quitPresentation.attach(
      flutterViewController.engine.binaryMessenger, window: self)
    (NSApp.delegate as? AppDelegate)?.attachAboutMenu(
      flutterViewController.engine.binaryMessenger)
    self.isReleasedWhenClosed = false

    super.awakeFromNib()
  }
}
