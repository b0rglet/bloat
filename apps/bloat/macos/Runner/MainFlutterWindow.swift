import Cocoa
import FlutterMacOS
import desktop_services

class MainFlutterWindow: NSWindow {
  private var desktopPreferences: DesktopPreferences?
  override func awakeFromNib() {
    AppProcessOwner.requirePrimary()
    super.awakeFromNib()
    if (NSApp.delegate as? AppDelegate)?.usesMultiWindow == true {
      // The nib supplies the application menu in both modes. Production windows
      // are created by Dart; never add an implicit view to its shared engine.
      isExcludedFromWindowsMenu = true
      orderOut(nil)
      return
    }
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
    desktopPreferences = DesktopPreferences(messenger: flutterViewController.engine.binaryMessenger)
    (NSApp.delegate as? AppDelegate)?.quitPresentation.attach(
      flutterViewController.engine.binaryMessenger, window: self)
    (NSApp.delegate as? AppDelegate)?.attachAboutMenu(
      flutterViewController.engine.binaryMessenger)
    (NSApp.delegate as? AppDelegate)?.attachSettingsMenu(
      flutterViewController.engine.binaryMessenger)
    self.isReleasedWhenClosed = false

    makeKeyAndOrderFront(nil)
  }
}

func makeAppWindowHost(delegate: AppDelegate) -> AppWindowHost? {
  let engine = FlutterEngine(name: "Bloat", project: nil, allowHeadlessExecution: true)
  RegisterGeneratedPlugins(registry: engine)
  guard let plugin = engine.valuePublished(byPlugin: "DesktopServicesPlugin") as? DesktopServicesPlugin else {
    engine.shutDownEngine()
    return nil
  }
  delegate.quitPresentation.attach(engine.binaryMessenger)
  delegate.attachAboutMenu(engine.binaryMessenger)
  delegate.attachSettingsMenu(engine.binaryMessenger)
  let host = AppWindowHost(
    engine: engine,
    quitPresentation: delegate.quitPresentation,
    bindServices: { [weak delegate] id, window, primary in
      guard plugin.bindWindow(viewId: id, window: window, primary: primary) else { return false }
      if primary { delegate?.mainFlutterWindow = window }
      return true
    },
    unbindServices: { id in plugin.unbindWindow(viewId: id) }
  )
  guard engine.run(withEntrypoint: nil) else {
    engine.shutDownEngine()
    return nil
  }
  return host
}
