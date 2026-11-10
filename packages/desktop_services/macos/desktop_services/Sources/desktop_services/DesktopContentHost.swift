import Cocoa

/// Window lookup must also work before attachment and for nested Flutter views.
final class DesktopWindowBinding {
  private(set) weak var view: NSView?
  private weak var registeredWindow: NSWindow?
  private let anchored: Bool
  init(view: NSView?) { self.view = view; anchored = false }
  init(view: NSView, window: NSWindow) {
    self.view = view; registeredWindow = window; anchored = true
  }
  var window: NSWindow? {
    guard let attached = view?.window else { return nil }
    return !anchored || attached === registeredWindow ? attached : nil
  }
  var hostWindow: NSWindow? { anchored ? registeredWindow : view?.window }
  var rootController: NSViewController? {
    guard let view = view, let controller = window?.contentViewController,
      controller.view === view else { return nil }
    return controller
  }
}

/// Native hosts register already-owned windows, never raw handles from Dart.
/// Weak, anchored bindings cannot follow a detached view into another window.
final class DesktopWindowRegistry {
  private var bindings: [Int64: DesktopWindowBinding] = [:]
  private(set) var primaryViewId: Int64?

  @discardableResult func bind(viewId: Int64, window: NSWindow, view: NSView, primary: Bool) -> Bool {
    guard viewId >= 0, view.window === window,
      !bindings.contains(where: { $0.key != viewId && $0.value.window === window }) else { return false }
    bindings[viewId] = DesktopWindowBinding(view: view, window: window)
    if primary { primaryViewId = viewId }
    return true
  }
  func binding(for viewId: Int64) -> DesktopWindowBinding? { bindings[viewId] }
  var primary: DesktopWindowBinding? { primaryViewId.flatMap { bindings[$0] } }
  var windows: [(Int64, NSWindow)] {
    bindings.compactMap { id, binding in binding.window.map { (id, $0) } }
  }
  func view(in window: NSWindow) -> NSView? {
    bindings.values.first { $0.window === window }?.view
  }
  @discardableResult func unbind(viewId: Int64) -> NSWindow? {
    let binding = bindings.removeValue(forKey: viewId)
    if primaryViewId == viewId { primaryViewId = nil }
    return binding?.hostWindow
  }
  func removeAll() { bindings.removeAll(); primaryViewId = nil }
}

/// The window owns this controller and it owns its child through AppKit's
/// normal controller hierarchy. Hosts need no extra Flutter-controller retain.
final class DesktopContentHost: NSViewController {
  private let hosted: NSViewController
  init(hosted: NSViewController, container: NSView) {
    self.hosted = hosted
    super.init(nibName: nil, bundle: nil)
    view = container
    addChild(hosted)
    hosted.view.frame = container.bounds
    hosted.view.autoresizingMask = [.width, .height]
    container.addSubview(hosted.view)
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
  func restore(in window: NSWindow) {
    guard window.contentViewController === self else { return }
    hosted.view.removeFromSuperview()
    hosted.removeFromParent()
    window.contentViewController = hosted
  }
}
