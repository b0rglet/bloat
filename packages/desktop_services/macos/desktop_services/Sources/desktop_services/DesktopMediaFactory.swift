import Cocoa
import FlutterMacOS

final class DesktopMediaFactory: NSObject, FlutterPlatformViewFactory {
  static let viewType = "dev.slopbot.desktop_services/media"
  private let messenger: FlutterBinaryMessenger
  private let views = NSHashTable<DesktopMediaView>.weakObjects()
  private var disposed = false

  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger; super.init() }

  func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? { FlutterStandardMessageCodec.sharedInstance() }

  func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
    guard !disposed else { return NSView() }
    let view = DesktopMediaView()
    view.transport = DesktopMediaChannel(view: view, viewID: viewId, messenger: messenger)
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

private final class DesktopMediaChannel {
  private weak var view: DesktopMediaView?
  private let channel: FlutterMethodChannel

  init(view: DesktopMediaView, viewID: Int64, messenger: FlutterBinaryMessenger) {
    self.view = view
    channel = FlutterMethodChannel(name: "\(DesktopMediaFactory.viewType)/\(viewID)", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self = self, let view = self.view, !view.disposed else {
        result(FlutterError(code: "notReady", message: "Media player detached.", details: nil)); return
      }
      switch call.method {
      case "load":
        guard let args = call.arguments as? [String: Any],
          let bytes = args["bytes"] as? FlutterStandardTypedData,
          let mime = args["mime"] as? String,
          view.load(bytes: bytes.data, mime: mime) else {
          result(FlutterError(code: "invalidInput", message: "Unsupported media format or size.", details: nil)); return
        }
        result(nil)
      case "dispose": view.dispose(); result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
    view.onError = { [weak self] in self?.channel.invokeMethod("error", arguments: nil) }
    view.onDispose = { [weak self] in self?.channel.setMethodCallHandler(nil) }
  }

  deinit { channel.setMethodCallHandler(nil) }
}
