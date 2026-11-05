// Disposable native acceptance host. JSON commands and results use private
// parent/child pipes; never send their contents to an application log.
import Cocoa
import FlutterMacOS

final class NativeAcceptanceDelegate: NSObject, NSApplicationDelegate {
  private var window: NSWindow!
  private var plugin: DesktopServicesPlugin!
  func applicationDidFinishLaunching(_ notification: Notification) {
    window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 620, height: 360),
      styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    window.title = "Bloat Native Acceptance"
    plugin = DesktopServicesPlugin(view: window.contentView)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    emit(["ready": true, "pid": ProcessInfo.processInfo.processIdentifier])
    DispatchQueue.global().async { [weak self] in
      while let line = readLine(), let data = line.data(using: .utf8),
        let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        DispatchQueue.main.async { self?.receive(value) }
      }
      DispatchQueue.main.async { self?.close() }
    }
  }
  private func receive(_ command: [String: Any]) {
    guard let method = command["method"] as? String else { return }
    let id = command["id"] ?? NSNull()
    if method == "host.quit" { emit(["id": id, "value": true]); close(); return }
    plugin.handle(FlutterMethodCall(methodName: method, arguments: command["arguments"])) { value in
      if let error = value as? FlutterError { self.emit(["id": id, "error": error.code]) }
      else { self.emit(["id": id, "value": value ?? NSNull()]) }
    }
  }
  private func emit(_ value: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: value) else { exit(2) }
    FileHandle.standardOutput.write(data + Data([10]))
  }
  private func close() { plugin?.dispose(); NSApp.terminate(nil) }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main struct NativeAcceptanceMain {
  static func main() {
    let application = NSApplication.shared
    let delegate = NativeAcceptanceDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    application.run()
  }
}
