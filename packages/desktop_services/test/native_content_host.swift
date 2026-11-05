import Cocoa

@main struct ContentHostTests {
  static func main() {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled], backing: .buffered, defer: true)
    weak var weakOriginal: NSViewController?
    weak var weakHost: DesktopContentHost?
    autoreleasepool {
      let original = NSViewController()
      original.view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
      weakOriginal = original
      window.contentViewController = original
      let host = DesktopContentHost(hosted: original, container: NSView(frame: original.view.frame))
      weakHost = host
      window.contentViewController = host
    }
    precondition(weakOriginal != nil, "The window's child controller must survive without an app-owned retain.")
    precondition(weakOriginal?.parent === weakHost)
    weakHost?.restore(in: window)
    precondition(window.contentViewController === weakOriginal)
    precondition(weakOriginal?.parent == nil)
    window.contentViewController = nil
    let nestedRoot = NSViewController()
    nestedRoot.view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
    let nested = NSViewController()
    nested.view = NSView(frame: nestedRoot.view.bounds)
    let binding = DesktopWindowBinding(view: nested.view)
    precondition(binding.window == nil, "Plugin registration may precede attachment")
    window.contentViewController = nestedRoot
    nestedRoot.addChild(nested)
    nestedRoot.view.addSubview(nested.view)
    precondition(binding.window === window, "Nested hosts retain all window services after attachment")
    precondition(binding.rootController == nil, "Nested hosts must preserve the native root hierarchy")
    precondition(window.contentViewController === nestedRoot)
    nested.view.removeFromSuperview()
    precondition(binding.window == nil, "Detached views cannot keep targeting a former window")
    nested.removeFromParent()
    window.contentViewController = nested
    precondition(binding.window === window)
    precondition(binding.rootController === nested)
    window.contentViewController = nil
    print("Native content host: controller retention and restoration passed.")
  }
}
