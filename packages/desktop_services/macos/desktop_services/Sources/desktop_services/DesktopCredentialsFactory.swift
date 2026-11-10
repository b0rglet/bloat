import Cocoa
import FlutterMacOS

final class DesktopCredentialsFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "dev.slopbot.desktop_services/credentials"
  private let messenger: FlutterBinaryMessenger
  private weak var flutterView: NSView?
  private let resolveFlutterView: ((NSWindow) -> NSView?)?
  private let views = NSHashTable<DesktopCredentialsView>.weakObjects()
  private var disposed = false

  init(messenger: FlutterBinaryMessenger, flutterView: NSView?, resolveFlutterView: ((NSWindow) -> NSView?)? = nil) {
    self.messenger = messenger
    self.flutterView = flutterView
    self.resolveFlutterView = resolveFlutterView
    super.init()
  }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? { FlutterStandardMessageCodec.sharedInstance() }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    guard !disposed else { return NSView() }
    let args = args as? [String: Any] ?? [:]
    // Invalid construction stays inert. Method calls report invalid parameters
    // explicitly; a factory cannot return a FlutterError in place of an NSView.
    let configuration = DesktopCredentialsConfiguration(args) ?? DesktopCredentialsConfiguration([
      "enabled": false, "dark": false, "fontSize": 13,
      "backgroundColor": 0xffffffff, "textColor": 0xff000000,
      "borderColor": 0xff808080, "accentColor": 0xff007aff,
      "usernameLabel": "Username", "passwordLabel": "Password",
    ])!
    let view = DesktopCredentialsView(configuration: configuration)
    view.flutterView = flutterView
    view.flutterViewForWindow = resolveFlutterView
    if let (username, password, revision) = DesktopCredentialsView.values(args) {
      view.setValues(username: username, password: password, revision: revision)
    }
    let bridge = DesktopCredentialsChannel(view: view, viewID: viewId, messenger: messenger)
    view.transport = bridge
    views.add(view)
    return view
  }

  func dispose() {
    guard !disposed else { return }
    disposed = true
    for view in views.allObjects { view.dispose() }
    views.removeAllObjects()
  }

  deinit { dispose() }
}

private final class DesktopCredentialsChannel {
  private weak var view: DesktopCredentialsView?
  private let channel: FlutterMethodChannel

  init(view: DesktopCredentialsView, viewID: Int64, messenger: FlutterBinaryMessenger) {
    self.view = view
    channel = FlutterMethodChannel(name: "\(DesktopCredentialsFactory.viewType)/\(viewID)", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self else {
        result(FlutterError(code: "notReady", message: "The credential fields are detached.", details: nil)); return
      }
      self.handle(call, result: result)
    }
    view.sendEvent = { [weak self] event, value in self?.channel.invokeMethod(event, arguments: value) }
    view.onDispose = { [weak self] in self?.channel.setMethodCallHandler(nil) }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard let view = view, !view.disposed else {
      result(FlutterError(code: "notReady", message: "The credential fields are detached.", details: nil)); return
    }
    let args = call.arguments as? [String: Any] ?? [:]
    func invalid() { result(FlutterError(code: "invalidInput", message: "Invalid credential field parameters.", details: nil)) }
    switch call.method {
    case "configure":
      guard let configuration = DesktopCredentialsConfiguration(args) else { invalid(); return }
      view.configure(configuration); result(nil)
    case "setValues":
      guard let (username, password, revision) = DesktopCredentialsView.values(args) else { invalid(); return }
      view.setValues(username: username, password: password, revision: revision); result(nil)
    case "read": result(view.read())
    case "focus":
      guard let field = args["field"] as? String, field == "username" || field == "password" else { invalid(); return }
      view.focus(field); result(nil)
    case "blur": view.blur(); result(nil)
    case "dispose": view.dispose(); result(nil)
    default: result(FlutterMethodNotImplemented)
    }
  }

  deinit { channel.setMethodCallHandler(nil) }
}
