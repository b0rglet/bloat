import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers
import ImageIO

// No staging directory or plaintext cache. File grants live only while reading.
final class DesktopFilesNative {
  static let maximumBytes = 16 * 1024 * 1024
  weak var window: NSWindow?
  private var activePanel: NSSavePanel?
  private weak var panelWindow: NSWindow?
  func dispose() { activePanel?.cancel(nil); activePanel = nil; panelWindow = nil; dropped = nil }
  func cancel(in window: NSWindow) {
    guard panelWindow === window else { return }
    let panel = activePanel; activePanel = nil; panelWindow = nil
    panel?.cancel(nil)
  }
  var dropped: ((DesktopDropContext, [[String: Any]]) -> Void)?
  init(window: NSWindow?) { self.window = window }

  private func read(_ urls: [URL], completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        guard !urls.isEmpty, urls.count <= 4 else { throw self.failure() }
        let values = try urls.map { url -> [String: Any] in
          let granted = url.startAccessingSecurityScopedResource()
          defer { if granted { url.stopAccessingSecurityScopedResource() } }
          let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
          guard info.isRegularFile == true, let size = info.fileSize, size > 0, size <= Self.maximumBytes else { throw self.failure() }
          let file = try FileHandle(forReadingFrom: url)
          defer { try? file.close() }
          let data = try file.read(upToCount: Self.maximumBytes + 1) ?? Data()
          guard !data.isEmpty, data.count == size, data.count <= Self.maximumBytes else { throw self.failure() }
          return ["name": url.lastPathComponent, "mime": info.contentType?.preferredMIMEType ?? "application/octet-stream",
                  "bytes": FlutterStandardTypedData(bytes: data)]
        }
        DispatchQueue.main.async { completion(.success(values)) }
      } catch {
        DispatchQueue.main.async { completion(.failure(error)) }
      }
    }
  }
  private func failure() -> NSError {
    NSError(domain: "DesktopFiles", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose up to four regular files, each between 1 byte and 16 MiB."])
  }
  private func reply(_ result: @escaping FlutterResult, _ value: Result<[[String: Any]], Error>) {
    switch value {
    case .success(let files): result(files)
    case .failure: result(FlutterError(code: "failed", message: "Could not read the attachment. Choose up to four files, each between 1 byte and 16 MiB.", details: nil))
    }
  }
  func pick(_ result: @escaping FlutterResult, in target: NSWindow? = nil) {
    guard let window = target ?? window else { result(FlutterError(code: "notReady", message: "A host window is required.", details: nil)); return }
    guard activePanel == nil else { result(FlutterError(code: "notReady", message: "A file dialog is already open.", details: nil)); return }
    let panel = NSOpenPanel()
    activePanel = panel
    panelWindow = window
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = true
    panel.prompt = "Attach"
    panel.beginSheetModal(for: window) { response in
      if self.activePanel === panel { self.activePanel = nil; self.panelWindow = nil }
      guard response == .OK else { result(FlutterError(code: "cancelled", message: "File selection was cancelled.", details: nil)); return }
      self.read(panel.urls) { self.reply(result, $0) }
    }
  }
  func paste(_ result: @escaping FlutterResult) {
    let pasteboard = NSPasteboard.general
    let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    if !urls.isEmpty { read(urls) { self.reply(result, $0) }; return }
    guard let data = pasteboard.data(forType: .png) ?? pasteboard.data(forType: .tiff) else { result([]); return }
    DispatchQueue.global(qos: .userInitiated).async {
      let output = self.clipboardPNG(data)
      DispatchQueue.main.async {
        guard let output = output else {
          result(FlutterError(code: "failed", message: "Clipboard image exceeds the image limits or could not be decoded.", details: nil)); return
        }
        result([["name": "Clipboard image.png", "mime": "image/png", "bytes": FlutterStandardTypedData(bytes: output)]])
      }
    }
  }
  private func clipboardPNG(_ data: Data) -> Data? {
    guard data.count <= Self.maximumBytes,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0, width <= 8192, height <= 8192, width * height <= 16_777_216 else {
      return nil
    }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: 2048, kCGImageSourceCreateThumbnailWithTransform: true]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination), output.length <= Self.maximumBytes else { return nil }
    return output as Data
  }
  func drop(_ urls: [URL], context: DesktopDropContext) {
    read(urls) { value in
      switch value {
      case .success(let files): self.dropped?(context, files)
      case .failure: self.dropped?(context, [["error": "Could not read dropped files. Choose up to four files, each up to 16 MiB."]])
      }
    }
  }
  func save(_ args: [String: Any], in target: NSWindow? = nil, result: @escaping FlutterResult) {
    guard let window = target ?? window, let bytes = args["bytes"] as? FlutterStandardTypedData,
          !bytes.data.isEmpty, bytes.data.count <= Self.maximumBytes, let name = args["name"] as? String else {
      result(FlutterError(code: "invalidInput", message: "Invalid attachment export.", details: nil)); return
    }
    guard activePanel == nil else { result(FlutterError(code: "notReady", message: "A file dialog is already open.", details: nil)); return }
    let panel = NSSavePanel()
    activePanel = panel
    panelWindow = window
    panel.nameFieldStringValue = URL(fileURLWithPath: name).lastPathComponent
    panel.beginSheetModal(for: window) { response in
      if self.activePanel === panel { self.activePanel = nil; self.panelWindow = nil }
      guard response == .OK, let url = panel.url else { result(false); return }
      DispatchQueue.global(qos: .userInitiated).async {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        do {
          // This is the user-selected plaintext export; no app-owned temp file.
          try bytes.data.write(to: url, options: .atomic)
          DispatchQueue.main.async { result(true) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "failed", message: "Could not save the attachment.", details: nil)) }
        }
      }
    }
  }
}

final class AttachmentDropView: NSView {
  var acceptsFiles: (() -> Bool)?
  var receiveFiles: (([URL]) -> Bool)?
  override init(frame: NSRect) {
    super.init(frame: frame)
    registerForDraggedTypes([.fileURL])
  }
  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
  override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    acceptsFiles?() == true && sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) ? .copy : []
  }
  override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    guard !urls.isEmpty else { return false }
    return receiveFiles?(urls) ?? false
  }
}
