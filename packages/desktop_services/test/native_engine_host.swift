import Cocoa
import FlutterMacOS

// Real engines and channels. --credentials adds a brief non-key test window
// with synthetic values; no Passwords, permission prompts or alerts.
private final class CredentialProbeWindow: NSWindow {
  override var canBecomeKey: Bool { false }
  override var canBecomeMain: Bool { false }
}
final class EngineTestDelegate: FlutterAppDelegate {
  private var primary: FlutterEngine?
  private var secondary: FlutterEngine?
  private var primaryChannel: FlutterMethodChannel?
  private var credentialWindow: NSWindow?
  private var credentialController: FlutterViewController?
  private var credentialView: DesktopCredentialsView?
  private var finished = false
  private func finish(_ passed: Bool) {
    guard !finished else { return }; finished = true
    secondary?.shutDownEngine(); secondary = nil
    credentialWindow?.orderOut(nil); credentialWindow = nil
    credentialController = nil
    primary?.shutDownEngine(); primary = nil
    if passed {
      print(CommandLine.arguments.contains("--credentials")
        ? "Flutter engine: inline native credential fields passed."
        : "Headless Flutter engines: ownership, event completion and detach passed.")
    } else {
      print("Flutter engine lifecycle failed.")
    }
    exit(passed ? 0 : 1)
  }
  override func applicationDidFinishLaunching(_ notification: Notification) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finish(false) }
    if CommandLine.arguments.contains("--credentials") {
      startCredentialView()
      return
    }
    let engine = FlutterEngine(name: "desktop-services-primary", project: FlutterDartProject(precompiledDartBundle: Bundle(path: Bundle.main.privateFrameworksPath! + "/App.framework")), allowHeadlessExecution: true)
    primary = engine
    guard engine.run(withEntrypoint: "desktopEngineIdle") else { finish(false); return }
    DesktopServicesPlugin.register(with: engine.registrar(forPlugin: "DesktopServicesPlugin"))
    let relay = FlutterMethodChannel(name: "dev.slopbot.bloat/engine_probe", binaryMessenger: engine.binaryMessenger)
    primaryChannel = relay
    relay.setMethodCallHandler { [weak self] call, reply in
      reply(nil)
      guard call.method == "primaryReady", (call.arguments as? [String: Any])?["notifications"] as? Bool == true else { self?.finish(false); return }
      self?.startSecondary()
    }
  }
  private func startSecondary() {
    let engine = FlutterEngine(name: "desktop-services-secondary", project: FlutterDartProject(precompiledDartBundle: Bundle(path: Bundle.main.privateFrameworksPath! + "/App.framework")), allowHeadlessExecution: true)
    secondary = engine
    guard engine.run(withEntrypoint: "desktopEngineProbe") else { finish(false); return }
    DesktopServicesPlugin.register(with: engine.registrar(forPlugin: "DesktopServicesPlugin"))
    let relay = FlutterMethodChannel(name: "dev.slopbot.bloat/engine_probe", binaryMessenger: engine.binaryMessenger)
    relay.setMethodCallHandler { [weak self] call, reply in
      reply(nil)
      let passed = call.method == "done" && (call.arguments as? [String: Any])?["passed"] as? Bool == true
      DispatchQueue.main.async {
        guard let self = self, passed else { self?.finish(false); return }
        self.secondary?.shutDownEngine(); self.secondary = nil
        self.primaryChannel?.invokeMethod("verifyPrimary", arguments: nil) { [weak self] value in
          DispatchQueue.main.async {
            guard let self = self, value as? Bool == true else { self?.finish(false); return }
            self.finish(true)
          }
        }
      }
    }
  }

  private func startCredentialView() {
    primary?.shutDownEngine(); primary = nil
    let project = FlutterDartProject(precompiledDartBundle: Bundle(path: Bundle.main.privateFrameworksPath! + "/App.framework"))
    let engine = FlutterEngine(name: "desktop-credentials", project: project, allowHeadlessExecution: true)
    // This non-key fixture drives lifecycle explicitly. Real host occlusion
    // events must not replace its simulated resumed state with inactive.
    removeApplicationLifecycleDelegate(engine)
    primary = engine
    guard engine.run(withEntrypoint: "desktopCredentialsProbe") else { finish(false); return }
    let controller = FlutterViewController(engine: engine, nibName: nil, bundle: nil)
    credentialController = controller
    let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
    let host = CredentialProbeWindow(contentRect: NSRect(x: screen.minX + 30, y: screen.minY + 30, width: 500, height: 400),
      styleMask: [.titled], backing: .buffered, defer: true)
    host.title = "Bloat synthetic credential test"
    host.contentViewController = controller
    // AppKit adopts the controller's initially empty view size on assignment.
    // The production window likewise sets its content size after this step.
    host.setContentSize(NSSize(width: 500, height: 400))
    credentialWindow = host
    DesktopServicesPlugin.register(with: engine.registrar(forPlugin: "DesktopServicesPlugin"))
    let relay = FlutterMethodChannel(name: "dev.slopbot.bloat/credentials_probe", binaryMessenger: engine.binaryMessenger)
    let lifecycle = FlutterBasicMessageChannel(name: "flutter/lifecycle", binaryMessenger: engine.binaryMessenger, codec: FlutterStringCodec.sharedInstance())
    primaryChannel = relay
    relay.setMethodCallHandler { [weak self] call, reply in
      guard let self = self else { reply(false); return }
      func find(_ view: NSView) -> DesktopCredentialsView? {
        if let result = view as? DesktopCredentialsView { return result }
        return view.subviews.compactMap { find($0) }.first
      }
      switch call.method {
      case "lifecycle":
        guard let state = (call.arguments as? [String: Any])?["state"] as? String,
          state == "resumed" || state == "inactive" else { reply(false); return }
        // Simulate system lifecycle without activating the synthetic window or
        // opening any authentication UI on the user's desktop.
        lifecycle.sendMessage("AppLifecycleState.\(state)") { _ in reply(true) }
      case "resizeLogin":
        host.setContentSize(NSSize(width: 800, height: 850)); reply(nil)
      case "checkLoginHits":
        guard let root = host.contentView, let view = find(root) else { reply(false); return }
        let hits = [view.username, view.password].allSatisfy { field in
          let point = root.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), from: field)
          let hit = root.hitTest(point)
          return hit === field || hit?.isDescendant(of: field) == true
        }
        reply(hits)
      case "isAttached":
        reply(self.credentialController.map({ find($0.view)?.window != nil }) ?? false)
      case "seedAndFocus":
        guard let view = self.credentialController.map({ find($0.view) }) ?? nil else {
          print("Inline fixture: native view was not composited into the host."); reply(false); return
        }
        self.credentialView = view
        view.username.stringValue = "native-fixture-user"
        view.password.stringValue = "native-fixture-password"
        guard !host.isKeyWindow else { reply(false); return }
        let focused = view.focus("username")
        print("Inline fixture: attached=\(view.window != nil), focusAccepted=\(focused)")
        reply(focused)
      case "checkFocus":
        print("Inline fixture focus: editor=\(self.credentialView?.username.currentEditor() != nil), visible=\(host.isVisible), key=\(host.isKeyWindow)")
        reply(self.credentialView?.username.currentEditor() != nil && !host.isKeyWindow)
      case "checkDisposed":
        guard let view = self.credentialView else { reply(false); return }
        print("Inline fixture cleanup: disposed=\(view.disposed), valuesEmpty=\(view.username.stringValue.isEmpty && view.password.stringValue.isEmpty)")
        reply(view.disposed && view.username.stringValue.isEmpty && view.password.stringValue.isEmpty)
      case "done":
        let stage = (call.arguments as? [String: Any])?["stage"] as? String ?? "unknown"
        let passed = (call.arguments as? [String: Any])?["passed"] as? Bool == true && stage == "complete"
        print("Inline fixture completion: \(stage)")
        if let failure = (call.arguments as? [String: Any])?["failureType"] as? String {
          print("Inline fixture failure type: \(failure)")
        }
        if !passed {
          print("Inline fixture host: visible=\(host.isVisible), key=\(host.isKeyWindow), occlusion=\(host.occlusionState.rawValue)")
          func dump(_ view: NSView, depth: Int = 0) {
            print("\(String(repeating: " ", count: depth))\(type(of: view)) frame=\(view.frame) hidden=\(view.isHidden)")
            for child in view.subviews { dump(child, depth: depth + 1) }
          }
          if let view = host.contentView { dump(view) }
        }
        reply(nil)
        DispatchQueue.main.async { self.finish(passed) }
      default: reply(FlutterMethodNotImplemented)
      }
    }
    host.orderFrontRegardless()
  }
}

@main struct EngineTestMain {
  static func main() {
    let application = NSApplication.shared
    let delegate = EngineTestDelegate()
    application.delegate = delegate
    application.setActivationPolicy(CommandLine.arguments.contains("--credentials") ? .accessory : .prohibited)
    application.run()
  }
}
