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
  private let transfers = DispatchQueue(label: "dev.slopbot.desktop.file-transfers", qos: .userInitiated)
  private var saves: [String: DesktopSaveTransaction] = [:]
  private var reads: [String: DesktopReadTransaction] = [:]
  private var disposed = false
  func dispose() {
    activePanel?.cancel(nil); activePanel = nil; panelWindow = nil; dropped = nil
    transfers.async { self.disposed = true; self.saves.removeAll(); self.reads.removeAll() }
  }
  func cancel(in window: NSWindow) {
    let owner = ObjectIdentifier(window)
    transfers.async { self.saves = self.saves.filter { $0.value.owner != owner } }
    guard panelWindow === window else { return }
    let panel = activePanel; activePanel = nil; panelWindow = nil
    panel?.cancel(nil)
  }
  var dropped: ((DesktopDropContext, [[String: Any]]) -> Void)?
  init(window: NSWindow?) { self.window = window }

  func beginSave(_ args: [String: Any], in target: NSWindow? = nil, result: @escaping FlutterResult) {
    guard let window = target ?? window, let name = args["name"] as? String, !name.isEmpty else {
      result(FlutterError(code: "invalidInput", message: "A filename and host window are required.", details: nil)); return
    }
    guard activePanel == nil else { result(FlutterError(code: "notReady", message: "A file dialog is already open.", details: nil)); return }
    let panel = NSSavePanel()
    activePanel = panel; panelWindow = window
    panel.nameFieldStringValue = URL(fileURLWithPath: name).lastPathComponent
    let owner = ObjectIdentifier(window)
    panel.beginSheetModal(for: window) { response in
      if self.activePanel === panel { self.activePanel = nil; self.panelWindow = nil }
      guard response == .OK, let destination = panel.url else { result(nil); return }
      self.transfers.async {
        do {
          guard !self.disposed else { throw self.failure() }
          let id = UUID().uuidString
          self.saves[id] = try DesktopSaveTransaction(destination: destination, owner: owner)
          DispatchQueue.main.async { result(id) }
        } catch {
          DispatchQueue.main.async { result(FlutterError(code: "failed", message: "Could not open the selected destination.", details: nil)) }
        }
      }
    }
  }

  func updateSave(_ method: String, _ args: [String: Any], in target: NSWindow? = nil, result: @escaping FlutterResult) {
    guard let id = args["id"] as? String, let window = target ?? window else {
      result(FlutterError(code: "invalidInput", message: "Invalid file export.", details: nil)); return
    }
    let owner = ObjectIdentifier(window)
    let bytes = (args["bytes"] as? FlutterStandardTypedData)?.data
    transfers.async {
      if method == "files.cancelSave", self.saves[id] == nil {
        DispatchQueue.main.async { result(nil) }; return
      }
      guard let save = self.saves[id], save.owner == owner else {
        DispatchQueue.main.async { result(FlutterError(code: "invalidInput", message: "The file export is closed or belongs to another window.", details: nil)) }; return
      }
      do {
        switch method {
        case "files.writeSave":
          guard let bytes = bytes, !bytes.isEmpty, bytes.count <= 256 * 1024 else { throw self.failure() }
          try save.write(bytes)
        case "files.commitSave":
          try save.commit(); self.saves.removeValue(forKey: id)
        default: self.saves.removeValue(forKey: id)
        }
        DispatchQueue.main.async { result(nil) }
      } catch {
        self.saves.removeValue(forKey: id)
        DispatchQueue.main.async { result(FlutterError(code: "failed", message: "Could not finish saving the file. The original destination has been preserved.", details: nil)) }
      }
    }
  }

  private func read(_ urls: [URL], completion: @escaping (Result<[[String: Any]], Error>) -> Void) {
    transfers.async {
      do {
        guard !self.disposed, !urls.isEmpty, urls.count <= 4 else { throw self.failure() }
        var opened: [(String, DesktopReadTransaction)] = []
        let values = try urls.map { url -> [String: Any] in
          let file = try DesktopReadTransaction(url: url)
          let info = try url.resourceValues(forKeys: [.contentTypeKey])
          let id = UUID().uuidString
          opened.append((id, file))
          return ["name": url.lastPathComponent, "mime": info.contentType?.preferredMIMEType ?? "application/octet-stream",
                  "id": id, "size": file.size]
        }
        for (id, file) in opened { self.reads[id] = file }
        DispatchQueue.main.async { completion(.success(values)) }
      } catch {
        DispatchQueue.main.async { completion(.failure(error)) }
      }
    }
  }
  private func failure() -> NSError {
    NSError(domain: "DesktopFiles", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose up to four nonempty regular files."])
  }
  private func reply(_ result: @escaping FlutterResult, _ value: Result<[[String: Any]], Error>) {
    switch value {
    case .success(let files): result(files)
    case .failure: result(FlutterError(code: "failed", message: "Could not open the attachment. Choose up to four nonempty regular files.", details: nil))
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
    transfers.async {
      let output = self.clipboardPNG(data)
      let id = UUID().uuidString
      if let output = output, !self.disposed { self.reads[id] = DesktopReadTransaction(bytes: output) }
      DispatchQueue.main.async {
        guard let output = output else {
          result(FlutterError(code: "failed", message: "Clipboard image exceeds the image limits or could not be decoded.", details: nil)); return
        }
        result([["name": "Clipboard image.png", "mime": "image/png", "id": id, "size": output.count,
                 "clipboardImage": true]])
      }
    }
  }
  private func clipboardPNG(_ data: Data) -> Data? {
    DesktopClipboardImage.png(data, maximumBytes: 256 * 1024 * 1024)
  }
  func drop(_ urls: [URL], context: DesktopDropContext) {
    read(urls) { value in
      switch value {
      case .success(let files): self.dropped?(context, files)
      case .failure: self.dropped?(context, [["error": "Could not open dropped files. Choose up to four nonempty regular files."]])
      }
    }
  }
  func discard(_ files: [[String: Any]]) {
    let ids = files.compactMap { $0["id"] as? String }
    transfers.async { for id in ids { self.reads.removeValue(forKey: id) } }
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
  func readChunk(_ args: [String: Any], close: Bool, result: @escaping FlutterResult) {
    guard let id = args["id"] as? String else { result(FlutterError(code: "invalidInput", message: "Invalid file source.", details: nil)); return }
    transfers.async {
      if close { self.reads.removeValue(forKey: id); DispatchQueue.main.async { result(nil) }; return }
      do {
        guard let file = self.reads[id], let offset = args["offset"] as? Int,
              let length = args["length"] as? Int else { throw self.failure() }
        let bytes = try file.read(offset: offset, length: length)
        DispatchQueue.main.async { result(FlutterStandardTypedData(bytes: bytes)) }
      } catch {
        self.reads.removeValue(forKey: id)
        DispatchQueue.main.async { result(FlutterError(code: "failed", message: "The selected file changed or could not be read. Select it again.", details: nil)) }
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
