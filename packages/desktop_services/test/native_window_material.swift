import Cocoa

@main struct WindowMaterialTests {
  static func main() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    for modern in [false, true] {
      let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 420, height: 320),
        styleMask: [.titled, .resizable], backing: .buffered, defer: true)
      window.isReleasedWhenClosed = false
      window.backgroundColor = .darkGray
      window.titlebarAppearsTransparent = true
      let root = NSViewController()
      root.view = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 320))
      let original = NSViewController()
      original.view = NSView(frame: root.view.bounds)
      root.addChild(original)
      root.view.addSubview(original.view)
      window.contentViewController = root
      var restoredColor: NSColor?
      let host = DesktopWindowMaterial(hosted: root, window: window,
        restoreFlutterBackground: { restoredColor = $0 }, useModernGlass: modern)
      window.contentViewController = host
      window.isOpaque = false
      precondition(window.backgroundColor == .darkGray)
      precondition(!window.titlebarAppearsTransparent)
      precondition(root.parent === host)
      precondition(original.view.window === window)
      precondition(original.parent === root)
      if #available(macOS 26.0, *), modern {
        precondition(host.view is NSGlassEffectView && host.materialName == "glass")
        precondition((host.view as! NSGlassEffectView).contentView === root.view)
      } else {
        precondition(host.view is NSVisualEffectView && host.materialName == "vibrancy")
      }
      host.updateBackground(.orange)
      host.restore(in: window)
      precondition(window.contentViewController === root)
      precondition(root.parent == nil && original.parent === root)
      precondition(window.isOpaque && window.backgroundColor == .orange)
      precondition(window.titlebarAppearsTransparent)
      precondition(restoredColor == .orange)
      precondition(original.view.window === window)
      host.restore(in: window) // Already detached; no ownership changes.
      precondition(window.contentViewController === root)
      window.contentViewController = nil
      window.close()
    }
    let preferences = DesktopDisplayPreferencesNative()
    var updates = 0
    preferences.changed = { value in
      precondition(value["reduceTransparency"] != nil && value["alwaysShowScrollbars"] != nil)
      updates += 1
    }
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    precondition(updates == 2)
    preferences.dispose()
    NotificationCenter.default.post(name: NSScroller.preferredScrollerStyleDidChangeNotification, object: nil)
    precondition(updates == 2)
    print("Native window materials: retained root, glass/vibrancy fallback, opaque restoration and preference observer cleanup passed.")
  }
}
