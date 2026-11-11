import Cocoa
import FlutterMacOS

// Private stdin/stdout protocol. Never forward it to a build log: the ready
// record contains the synthetic fixture account used for cold restoration.
func send(_ value: [String: Any]) {
  guard let data = try? JSONSerialization.data(withJSONObject: value) else { exit(1) }
  FileHandle.standardOutput.write(data)
  FileHandle.standardOutput.write(Data([10]))
}

final class QuitProbeDelegate: FlutterAppDelegate {
  let config: [String: Any]
  private var engine: FlutterEngine?
  private var relay: FlutterMethodChannel?
  private var input = Data()
  private var quitMenu: NSMenu?
  private let quitPresentation = AppQuitPresentation()
  private var offscreenWindow: NSWindow?
  init(_ config: [String: Any]) { self.config = config; super.init() }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    let main = NSMenu()
    let application = NSMenuItem()
    let menu = NSMenu(title: "Quit Probe")
    let quit = NSMenuItem(title: "Quit Quit Probe", action: #selector(requestUserQuit(_:)), keyEquivalent: "q")
    quit.target = self
    quit.keyEquivalentModifierMask = [.command]
    menu.addItem(quit)
    application.submenu = menu
    main.addItem(application)
    NSApp.mainMenu = main
    quitMenu = menu
    let project = FlutterDartProject(precompiledDartBundle: Bundle(path: Bundle.main.privateFrameworksPath! + "/App.framework"))
    let owner = FlutterEngine(name: "quit-probe", project: project, allowHeadlessExecution: true)
    engine = owner
    guard owner.run(withEntrypoint: "main") else { exit(1) }
    if config["presentation"] as? Bool == true {
      // A borderless window far outside every display exercises orderOut
      // without presenting the app or sending physical input.
      let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 32, height: 32), styleMask: .borderless, backing: .buffered, defer: false)
      window.orderFrontRegardless()
      offscreenWindow = window
    }
    quitPresentation.attach(owner.binaryMessenger, window: offscreenWindow)
    let channel = FlutterMethodChannel(name: "dev.slopbot.bloat/quit_probe", binaryMessenger: owner.binaryMessenger)
    relay = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self = self else { reply(nil); return }
      switch call.method {
      case "config": reply(self.config)
      case "stage":
        reply(nil)
        send(["kind": "stage", "stage": call.arguments ?? "unknown"])
      case "ready":
        reply(nil)
        send(["kind": "ready", "record": call.arguments ?? [:]])
      case "checkpoint":
        reply(nil)
        send(["kind": "checkpoint", "saved": (call.arguments as? [String: Any])?["saved"] as? Bool ?? false,
              "record": call.arguments ?? [:]])
      case "finished":
        reply(nil)
        send(["kind": "finished", "record": call.arguments ?? [:]])
        exit(0)
      case "failure":
        reply(nil)
        send(["kind": "failure", "stage": (call.arguments as? [String: Any])?["stage"] ?? "unknown"])
        exit(1)
      default: reply(FlutterMethodNotImplemented)
      }
    }
    FileHandle.standardInput.readabilityHandler = { [weak self] file in
      let data = file.availableData
      if data.isEmpty { return }
      DispatchQueue.main.async { self?.receive(data) }
    }
    // Existing short probes retain their deadline. Sustained probes request a
    // bounded fixture-only watchdog; this never reaches application code.
    guard let timeout = quitProbeDeadline(config) else { exit(1) }
    DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
      send(["kind": "failure", "stage": "host-timeout"])
      exit(1)
    }
  }

  @objc private func requestUserQuit(_ sender: Any?) {
    quitPresentation.requestUserQuit(sender)
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    let withdrawing = !quitPresentation.isWithdrawn
    quitPresentation.beginFromAppKit()
    if config["presentation"] as? Bool == true && withdrawing {
      send(["kind": "withdrawn", "hidden": offscreenWindow?.isVisible == false,
            "prohibited": NSApp.activationPolicy() == .prohibited])
    }
    return quitPresentation.finishTerminationIfApproved(super.applicationShouldTerminate(sender))
  }

  private func receive(_ data: Data) {
    input.append(data)
    guard input.count <= 262144 else { exit(1) }
    while let newline = input.firstIndex(of: 10) {
      let line = input.subdata(in: 0..<newline)
      input.removeSubrange(0...newline)
      guard let command = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { exit(1) }
      if command["command"] as? String == "control" {
        relay?.invokeMethod("control", arguments: command["payload"]) { result in
          send(["kind": "control", "record": result ?? [:]])
        }
      } else if command["command"] as? String == "prepare" {
        relay?.invokeMethod("prepareQuit", arguments: nil) { result in
          guard result as? Bool == true else { exit(1) }
          send(["kind": "prepared"])
        }
      } else if command["route"] as? String == "system" {
        NSApp.terminate(nil)
      } else if command["route"] as? String == "keyboard" {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0, context: nil, characters: "q", charactersIgnoringModifiers: "q", isARepeat: false, keyCode: 12), NSApp.mainMenu?.performKeyEquivalent(with: event) == true else { exit(1) }
      } else {
        quitMenu?.performActionForItem(at: 0)
      }
    }
  }
}

@main struct QuitProbeMain {
  static func main() {
    guard let line = readLine(), let data = line.data(using: .utf8), let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { exit(1) }
    let app = NSApplication.shared
    let delegate = QuitProbeDelegate(config)
    app.delegate = delegate
    app.setActivationPolicy(.prohibited)
    app.run()
  }
}
