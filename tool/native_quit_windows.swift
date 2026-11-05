import Cocoa
import FlutterMacOS

// The real controller type and production wrapper, without starting Dart or
// touching a fixture account. All windows remain far outside every display.
final class QuitWindowFlutterController: FlutterViewController {
  override func loadView() {
    view = NSView(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
  }
  override func viewDidLoad() {}
  override func viewWillAppear() {}
}

final class QuitTestWindow: NSWindow {
  // Exercise minimized-window policy without triggering a Dock animation.
  var minimized = false
  var focusRequests = 0
  var deminiaturizations = 0
  override var isMiniaturized: Bool { minimized }
  override func deminiaturize(_ sender: Any?) {
    minimized = false
    deminiaturizations += 1
  }
  override func makeKeyAndOrderFront(_ sender: Any?) {
    focusRequests += 1
    super.makeKeyAndOrderFront(sender)
  }
}

@main struct QuitWindowTests {
  static func window(wrapped: Bool = false) -> QuitTestWindow {
    let window = QuitTestWindow(
      contentRect: NSRect(x: -20000, y: -20000, width: 32, height: 32),
      styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    if wrapped {
      let controller = QuitWindowFlutterController()
      window.contentViewController = controller
      window.contentViewController = DesktopContentHost(hosted: controller,
        container: NSView(frame: controller.view.frame))
    }
    return window
  }

  static func cleanup(_ windows: [NSWindow]) {
    for window in windows {
      window.orderOut(nil)
      window.contentViewController = nil
      window.close()
    }
  }

  static func main() {
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)

    for auxiliaryVisible in [false, true] {
      let primary = window(wrapped: true), auxiliary = window()
      let presentation = AppQuitPresentation(window: primary)
      precondition(!presentation.reopen(), "Normal reopening is not a pending quit")
      primary.orderFrontRegardless()
      primary.close()
      if auxiliaryVisible { auxiliary.orderFrontRegardless() }
      presentation.begin()
      presentation.begin() // A repeat must not replace the original snapshot.
      precondition(!primary.isVisible && !auxiliary.isVisible)
      presentation.restore()
      precondition(primary.contentViewController is DesktopContentHost)
      precondition(primary.isVisible, "A closed wrapped primary must show the save-failure dialog")
      precondition(auxiliary.isVisible == auxiliaryVisible, "Restore only previously visible auxiliaries")
      precondition(primary.focusRequests == 1 && auxiliary.focusRequests == 0)
      primary.close()
      precondition(presentation.reopen())
      precondition(primary.isVisible, "Dock reopening must recover a closed save-failure window")
      cleanup([primary, auxiliary])
    }

    let primary = window(wrapped: true), minimized = window(), visible = window()
    primary.minimized = true
    minimized.minimized = true
    visible.orderFrontRegardless()
    let presentation = AppQuitPresentation(window: primary)
    presentation.begin()
    precondition(presentation.reopen(), "Reopening while withdrawn must restore")
    precondition(primary.isVisible && !primary.isMiniaturized)
    precondition(primary.deminiaturizations == 1 && primary.focusRequests == 1)
    precondition(minimized.isMiniaturized && minimized.deminiaturizations == 0)
    precondition(!minimized.isVisible && minimized.focusRequests == 0)
    precondition(visible.isVisible && visible.focusRequests == 0)
    cleanup([primary, minimized, visible])

    // Normal Dock reopening uses the same bound primary even outside a quit.
    let closed = window(wrapped: true)
    AppQuitPresentation(window: closed).showMainWindow()
    precondition(closed.isVisible)
    cleanup([closed])
    print("Native quit windows: closed wrapped primary, auxiliary visibility, minimized state, repeated withdrawal and reopening passed.")
  }
}
