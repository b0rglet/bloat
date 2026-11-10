import Cocoa

@main struct ContentHostTests {
  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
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

    let secondary = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 300),
      styleMask: [.titled], backing: .buffered, defer: true)
    let secondaryController = NSViewController()
    secondaryController.view = NSView(frame: nested.view.bounds)
    secondary.contentViewController = secondaryController
    let registry = DesktopWindowRegistry()
    precondition(registry.bind(viewId: 7, window: window, view: nested.view, primary: true))
    precondition(registry.bind(viewId: 12, window: secondary, view: secondaryController.view, primary: false))
    precondition(registry.primaryViewId == 7 && registry.primary?.window === window)
    precondition(registry.binding(for: 12)?.window === secondary)
    precondition(registry.view(in: secondary) === secondaryController.view)
    precondition(!registry.bind(viewId: 13, window: secondary, view: secondaryController.view, primary: false),
      "One window must not acquire two view identities")
    precondition(!registry.bind(viewId: 14, window: secondary, view: nested.view, primary: true),
      "A root from another window must not replace the primary binding")
    precondition(registry.primary?.window === window)
    secondary.contentViewController = nil
    precondition(registry.binding(for: 12)?.window == nil, "Detached windows become unavailable")
    precondition(registry.unbind(viewId: 12) === secondary,
      "Cleanup retains the original weak anchor even after its view has detached")
    precondition(registry.primary?.window === window && registry.windows.count == 1,
      "Closing Settings must preserve main-window targeting")
    secondary.contentViewController = nested
    precondition(registry.binding(for: 7)?.window == nil,
      "Registered services must not follow their root into a different window")
    precondition(registry.unbind(viewId: 7) === window)
    precondition(registry.primary == nil && registry.windows.isEmpty)
    secondary.contentViewController = nil
    window.contentViewController = nil
    print("Native content host: retention, restoration and registered window isolation passed.")
  }
}
