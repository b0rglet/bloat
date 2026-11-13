import Cocoa

/// A retained native material behind the Flutter scene. The app decides which
/// parts of its scene are transparent; message content can remain fully opaque.
final class DesktopWindowMaterial: NSViewController {
  private(set) weak var window: NSWindow?
  private let hosted: NSViewController
  private let wasOpaque: Bool
  private let wasTitlebarTransparent: Bool
  private let restoreFlutterBackground: (NSColor) -> Void
  private(set) var backgroundColor: NSColor
  let materialName: String

  init(hosted: NSViewController, window: NSWindow,
       restoreFlutterBackground: @escaping (NSColor) -> Void,
       useModernGlass: Bool = true) {
    self.hosted = hosted
    self.window = window
    self.wasOpaque = window.isOpaque
    self.wasTitlebarTransparent = window.titlebarAppearsTransparent
    self.backgroundColor = window.backgroundColor
    self.restoreFlutterBackground = restoreFlutterBackground
    let material: NSView
    if #available(macOS 26.0, *), useModernGlass {
      let glass = NSGlassEffectView(frame: hosted.view.frame)
      glass.style = .regular
      glass.cornerRadius = 0
      material = glass
      materialName = "glass"
    } else {
      let effect = NSVisualEffectView(frame: hosted.view.frame)
      effect.material = .sidebar
      effect.blendingMode = .behindWindow
      effect.state = .followsWindowActiveState
      material = effect
      materialName = "vibrancy"
    }
    super.init(nibName: nil, bundle: nil)
    // Without full-size content, this material stops below the titlebar. A
    // transparent titlebar would leave that strip without its native material.
    if !window.styleMask.contains(.fullSizeContentView) {
      window.titlebarAppearsTransparent = false
    }
    view = material
    addChild(hosted)
    hosted.view.frame = material.bounds
    hosted.view.autoresizingMask = [.width, .height]
    if #available(macOS 26.0, *), let glass = material as? NSGlassEffectView {
      // AppKit only guarantees ordering for contentView, not arbitrary subviews.
      glass.contentView = hosted.view
    } else {
      material.addSubview(hosted.view)
    }
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func updateBackground(_ color: NSColor) { backgroundColor = color }

  func restore(in window: NSWindow) {
    guard window.contentViewController === self else { return }
    let responder = window.firstResponder as? NSView
    let restoreResponder = responder.map { $0 === hosted.view || $0.isDescendant(of: hosted.view) } ?? false
    if #available(macOS 26.0, *), let glass = view as? NSGlassEffectView {
      glass.contentView = nil
    } else {
      hosted.view.removeFromSuperview()
    }
    hosted.removeFromParent()
    window.contentViewController = hosted
    window.backgroundColor = backgroundColor
    window.isOpaque = wasOpaque
    window.titlebarAppearsTransparent = wasTitlebarTransparent
    restoreFlutterBackground(backgroundColor)
    if restoreResponder { window.makeFirstResponder(responder) }
  }
}

/// Effective system presentation preferences, independent of app policy.
final class DesktopDisplayPreferencesNative {
  private var observers: [(NotificationCenter, NSObjectProtocol)] = []
  var changed: (([String: Bool]) -> Void)?
  var value: [String: Bool] {
    ["reduceTransparency": NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency,
     "alwaysShowScrollbars": NSScroller.preferredScrollerStyle == .legacy]
  }

  init() {
    for (center, name) in [
      (NSWorkspace.shared.notificationCenter, NSWorkspace.accessibilityDisplayOptionsDidChangeNotification),
      (NotificationCenter.default, NSScroller.preferredScrollerStyleDidChangeNotification),
    ] {
      let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        guard let self = self else { return }
        self.changed?(self.value)
      }
      observers.append((center, observer))
    }
  }

  func dispose() {
    changed = nil
    for (center, observer) in observers { center.removeObserver(observer) }
    observers.removeAll()
  }

  deinit { dispose() }
}
