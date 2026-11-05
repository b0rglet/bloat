import Cocoa
import FlutterMacOS

// Real engines and channels, with no window, input, permission prompts or alerts.
final class EngineTestDelegate: FlutterAppDelegate {
  private var primary: FlutterEngine?
  private var secondary: FlutterEngine?
  private var primaryChannel: FlutterMethodChannel?
  private var finished = false
  private func finish(_ passed: Bool) {
    guard !finished else { return }; finished = true
    secondary?.shutDownEngine(); secondary = nil
    primary?.shutDownEngine(); primary = nil
    print(passed ? "Headless Flutter engines: ownership, unavailable windows, event completion and detach passed." : "Headless Flutter engine lifecycle failed.")
    exit(passed ? 0 : 1)
  }
  override func applicationDidFinishLaunching(_ notification: Notification) {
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
    DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.finish(false) }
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
          DispatchQueue.main.async { self?.finish(value as? Bool == true) }
        }
      }
    }
  }
}

@main struct EngineTestMain {
  static func main() {
    let application = NSApplication.shared
    let delegate = EngineTestDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.prohibited)
    application.run()
  }
}
