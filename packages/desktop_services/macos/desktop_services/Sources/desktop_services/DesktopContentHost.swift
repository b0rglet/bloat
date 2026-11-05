import Cocoa

/// Window lookup must also work before attachment and for nested Flutter views.
final class DesktopWindowBinding {
  private(set) weak var view: NSView?
  init(view: NSView?) { self.view = view }
  var window: NSWindow? { view?.window }
  var rootController: NSViewController? {
    guard let view = view, let controller = window?.contentViewController,
      controller.view === view else { return nil }
    return controller
  }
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
