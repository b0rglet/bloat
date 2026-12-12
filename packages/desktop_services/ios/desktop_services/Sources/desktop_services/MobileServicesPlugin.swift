import AuthenticationServices
import Flutter
import PhotosUI
import UIKit
import UniformTypeIdentifiers

public final class MobileServicesPlugin: NSObject, FlutterPlugin, FlutterStreamHandler,
  ASWebAuthenticationPresentationContextProviding,
  UIDocumentPickerDelegate, PHPickerViewControllerDelegate, UIAdaptivePresentationControllerDelegate
{
  private var browser: ASWebAuthenticationSession?
  private var browserWindow: UIWindow?
  private var browserID: UUID?
  private var browserReply: FlutterResult?
  private var selection: FlutterResult?
  private var activePicker: UIViewController?
  private var displayObserver: NSObjectProtocol?
  private let io = DispatchQueue(label: "desktop_services.ios.files")
  private var sources: [String: SelectedFile] = [:]  // accessed on io
  private var videoTextures: MobileVideoTextures?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "dev.slopbot.desktop_services/methods", binaryMessenger: registrar.messenger())
    let plugin = MobileServicesPlugin()
    plugin.videoTextures = MobileVideoTextures(registrar: registrar)
    registrar.addMethodCallDelegate(plugin, channel: channel)
    FlutterEventChannel(name: "dev.slopbot.desktop_services/events", binaryMessenger: registrar.messenger())
      .setStreamHandler(plugin)
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    stopWatchingDisplay()
    let publish = {
      events(["type": "displayPreferences", "reduceTransparency": UIAccessibility.isReduceTransparencyEnabled])
    }
    displayObserver = NotificationCenter.default.addObserver(
      forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification,
      object: nil, queue: .main
    ) { _ in publish() }
    publish()
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    stopWatchingDisplay()
    return nil
  }

  private func stopWatchingDisplay() {
    if let displayObserver { NotificationCenter.default.removeObserver(displayObserver) }
    displayObserver = nil
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    videoTextures?.dispose()
  }

  deinit { stopWatchingDisplay() }

  private var presenter: UIViewController? {
    let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
    var controller = scene?.windows.first(where: { $0.isKeyWindow })?.rootViewController
    while let next = controller?.presentedViewController { controller = next }
    return controller
  }

  private func failure(_ code: String, _ message: String) -> FlutterError {
    FlutterError(code: code, message: message, details: nil)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "display.preferences":
      result(["reduceTransparency": UIAccessibility.isReduceTransparencyEnabled])
    case "capabilities":
      result(["authentication": true])
    case "authentication.start": authenticate(args, result)
    case "authentication.cancel":
      let current = browser
      finishBrowser(failure("cancelled", "Browser sign-in was cancelled."))
      current?.cancel()
      result(nil)
    case "files.pick", "files.pickPhotos":
      guard selection == nil, let controller = presenter else {
        result(failure("busy", "The file picker is unavailable."))
        return
      }
      let picker: UIViewController
      if call.method == "files.pickPhotos" {
        var config = PHPickerConfiguration()
        config.filter = .any(of: [.images, .videos])
        config.selectionLimit = 4
        config.selection = .ordered
        config.preferredAssetRepresentationMode = .current
        let photos = PHPickerViewController(configuration: config)
        photos.delegate = self
        picker = photos
      } else {
        let files = UIDocumentPickerViewController(forOpeningContentTypes: [.data], asCopy: false)
        files.allowsMultipleSelection = true
        files.delegate = self
        picker = files
      }
      selection = result
      activePicker = picker
      controller.present(picker, animated: true)
      picker.presentationController?.delegate = self
    case "files.closeRead":
      io.async {
        if let id = args["id"] as? String { self.sources.removeValue(forKey: id) }
        DispatchQueue.main.async { result(nil) }
      }
    case "files.read":
      io.async {
        do {
          guard let id = args["id"] as? String, let handle = self.sources[id]?.handle,
            let offset = args["offset"] as? Int, offset >= 0,
            let count = args["length"] as? Int, (1...262144).contains(count)
          else { throw CocoaError(.fileReadUnknown) }
          try handle.seek(toOffset: UInt64(offset))
          let bytes = try handle.read(upToCount: count) ?? Data()
          DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: bytes)) }
        } catch {
          DispatchQueue.main.async {
            result(self.failure("failed", "Could not read the selected file."))
          }
        }
      }
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func authenticate(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard browser == nil, let window = presenter?.view.window else {
      result(failure("busy", "Browser sign-in is already open or unavailable."))
      return
    }
    guard let raw = args["url"] as? String, let url = URL(string: raw), let host = url.host,
      url.scheme == "https"
        || (url.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)),
      let rawCallback = args["callback"] as? String,
      let callback = URLComponents(string: rawCallback),
      let scheme = callback.scheme
    else {
      result(failure("invalidInput", "Invalid sign-in address."))
      return
    }
    let id = UUID()
    let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) {
      [weak self] returned, error in
      DispatchQueue.main.async {
        guard let self, self.browserID == id else { return }
        if let returned, let route = URLComponents(url: returned, resolvingAgainstBaseURL: false),
          route.scheme == scheme, route.host == callback.host, route.path == callback.path,
          route.user == nil, route.password == nil, route.port == nil
        {
          self.finishBrowser(returned.absoluteString)
        } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
          self.finishBrowser(self.failure("cancelled", "Browser sign-in was cancelled."))
        } else {
          self.finishBrowser(
            self.failure("failed", "Browser sign-in did not return a valid callback."))
        }
      }
    }
    browserWindow = window
    browserID = id
    browserReply = result
    session.prefersEphemeralWebBrowserSession = args["ephemeral"] as? Bool ?? false
    session.presentationContextProvider = self
    browser = session
    if !session.start() {
      finishBrowser(failure("failed", "Could not open browser sign-in."))
    }
  }

  private func finishBrowser(_ value: Any) {
    let reply = browserReply
    browserReply = nil
    browserID = nil
    browser = nil
    browserWindow = nil
    reply?(value)
  }

  public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    browserWindow ?? ASPresentationAnchor()
  }

  private func finish(_ value: Any) {
    let reply = selection
    selection = nil
    reply?(value)
  }

  // UIKit may report dismissal after a delegate has already delivered the
  // selection. Only the first callback from this presentation owns the reply.
  private func claim(_ picker: UIViewController) -> Bool {
    guard activePicker === picker else { return false }
    activePicker = nil
    return true
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    guard claim(controller) else { return }
    finish([])
  }
  public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
    guard claim(presentationController.presentedViewController) else { return }
    finish([])
  }

  private final class SelectedFile {
    let handle: FileHandle
    let name: String
    let mime: String
    let size: Int

    init(_ url: URL, name: String? = nil, type: UTType? = nil) throws {
      let values = try url.resourceValues(forKeys: [
        .isRegularFileKey, .fileSizeKey, .contentTypeKey,
      ])
      guard values.isRegularFile == true, let count = values.fileSize, count > 0 else {
        throw CocoaError(.fileReadUnknown)
      }
      let suggested = name.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
      let contentType = type ?? values.contentType
      if suggested.isEmpty {
        self.name = url.lastPathComponent
      } else if (suggested as NSString).pathExtension.isEmpty,
        let ext = contentType?.preferredFilenameExtension
      {
        self.name = suggested + "." + ext
      } else {
        self.name = suggested
      }
      mime = contentType?.preferredMIMEType ?? "application/octet-stream"
      size = count
      handle = try FileHandle(forReadingFrom: url)
    }
    deinit {
      try? handle.close()
    }

    // File providers may have to download the document. Open the coordinated
    // snapshot before leaving the accessor, then stream from its descriptor.
    static func document(_ url: URL) throws -> SelectedFile {
      let scoped = url.startAccessingSecurityScopedResource()
      defer { if scoped { url.stopAccessingSecurityScopedResource() } }
      let type =
        (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
        ?? UTType(filenameExtension: url.pathExtension)
      var error: NSError?
      var snapshot: Result<SelectedFile, Error>?
      NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &error) {
        file in
        snapshot = Result { try SelectedFile(file, name: url.lastPathComponent, type: type) }
      }
      if let error { throw error }
      guard let snapshot else { throw CocoaError(.fileReadUnknown) }
      return try snapshot.get()
    }
  }

  // Keep the open descriptor while the composer owns the selection. Photos may
  // unlink the provider's temporary path as soon as its load callback returns.
  private func publish(_ files: [SelectedFile]) {
    io.async {
      let records = files.map { file -> [String: Any] in
        let id = UUID().uuidString
        self.sources[id] = file
        return ["id": id, "size": file.size, "name": file.name, "mime": file.mime]
      }
      DispatchQueue.main.async { self.finish(records) }
    }
  }

  public func documentPicker(
    _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
  ) {
    guard claim(controller) else { return }
    guard urls.count <= 4 else {
      finish(failure("invalidInput", "Choose up to four files."))
      return
    }
    io.async {
      do { self.publish(try urls.map(SelectedFile.document)) } catch {
        DispatchQueue.main.async {
          self.finish(self.failure("failed", "Could not open the selected file."))
        }
      }
    }
  }

  public func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
    guard claim(picker) else { return }
    picker.dismiss(animated: true)
    func load(_ index: Int, _ files: [SelectedFile]) {
      guard index < results.count else {
        publish(files)
        return
      }
      let provider = results[index].itemProvider
      guard
        let type = provider.registeredTypeIdentifiers.compactMap({ UTType($0) })
          .first(where: { $0.conforms(to: .image) || $0.conforms(to: .movie) })
      else {
        finish(failure("failed", "Unsupported photo or video."))
        return
      }
      provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
        let file = url.flatMap { try? SelectedFile($0, name: provider.suggestedName, type: type) }
        DispatchQueue.main.async {
          if let file {
            load(index + 1, files + [file])
          } else {
            self.finish(self.failure("failed", "Could not load the selected photo or video."))
          }
        }
      }
    }
    load(0, [])
  }
}
