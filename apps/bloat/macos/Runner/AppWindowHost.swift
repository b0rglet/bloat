import Cocoa
import FlutterMacOS
import IOSurface
import QuartzCore

/// One engine owns every Dart window. The app retains account/quit policy;
/// desktop_services receives validated AppKit windows, never Dart pointers.
final class AppWindowHost {
  private final class WindowReference {
    weak var window: NSWindow?
    init(_ window: NSWindow) { self.window = window }
  }

  private let engine: FlutterEngine
  private let quitPresentation: AppQuitPresentation
  private let bindServices: (Int64, NSWindow, Bool) -> Bool
  private let unbindServices: (Int64) -> Void
  private let preferences: DesktopPreferences
  private let channel: FlutterMethodChannel
  private var windows: [Int64: WindowReference] = [:]
  private var primaryViewId: Int64?
  private var closeObserver: NSObjectProtocol?
  private var creationObserver: NSObjectProtocol?
  #if DEBUG
  private var acceptanceCloseStarts: [Int64: TimeInterval] = [:]
  private var acceptanceCloseHideMs: [String: Double] = [:]
  private var acceptanceCloseDispatchMs: [String: Double] = [:]
  private var acceptanceCreationVisible: [Int64: Bool] = [:]
  private var acceptanceBindAlpha: [Int64: Double] = [:]
  private var acceptanceShowCounts: [Int64: Int] = [:]
  private var acceptanceFirstRevealHasContents: [Int64: Bool] = [:]
  private var acceptancePresentationBlocked = false
  #endif

  init(engine: FlutterEngine, quitPresentation: AppQuitPresentation,
       bindServices: @escaping (Int64, NSWindow, Bool) -> Bool,
       unbindServices: @escaping (Int64) -> Void) {
    self.engine = engine
    self.quitPresentation = quitPresentation
    self.bindServices = bindServices
    self.unbindServices = unbindServices
    preferences = DesktopPreferences(messenger: engine.binaryMessenger)
    channel = FlutterMethodChannel(name: "dev.slopbot.bloat/windows", binaryMessenger: engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self = self else {
        reply(FlutterError(code: "notReady", message: "The window owner has closed.", details: nil))
        return
      }
      self.handle(call, reply: reply)
    }
    // Flutter 3.47 orders a new regular window front inside its constructor,
    // before Dart can bind, position or populate it. Its explicit content size
    // sends this notification synchronously before that first order-front.
    // Conceal only new secondary windows owned by this engine, keeping them
    // ordered so Flutter can render before the app explicitly reveals them.
    creationObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
      object: nil, queue: nil) { [weak self] notification in
        guard let self = self, self.primaryViewId != nil,
              let window = notification.object as? NSWindow,
              let controller = Self.flutterController(in: window.contentViewController),
              controller.attached(), controller.engine === self.engine,
              self.windows[controller.viewIdentifier] == nil else { return }
        #if DEBUG
        if Bundle.main.object(forInfoDictionaryKey: "DesktopServicesTesting") as? Bool == true,
           self.acceptanceCreationVisible[controller.viewIdentifier] == nil {
          self.acceptanceCreationVisible[controller.viewIdentifier] = window.isVisible
        }
        #endif
        window.alphaValue = 0
      }
    closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
      object: nil, queue: .main) { [weak self] notification in
        guard let self = self, let window = notification.object as? NSWindow else { return }
        for id in self.windows.compactMap({ $0.value.window === window ? $0.key : nil }) {
          self.unbind(id)
        }
      }
  }

  private static func integer(_ value: Any?) -> Int64? {
    guard let value = value as? NSNumber,
          CFGetTypeID(value) != CFBooleanGetTypeID(),
          value.doubleValue.isFinite,
          value.doubleValue == Double(value.int64Value) else { return nil }
    return value.int64Value
  }

  private static func flutterController(in controller: NSViewController?) -> FlutterViewController? {
    guard let controller = controller else { return nil }
    if let flutter = controller as? FlutterViewController { return flutter }
    return controller.children.lazy.compactMap { flutterController(in: $0) }.first
  }

  private func handle(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    if call.method == "enabled" { reply(true); return }
    #if DEBUG
    if call.method.hasPrefix("testing."),
       Bundle.main.object(forInfoDictionaryKey: "DesktopServicesTesting") as? Bool == true {
      handleAcceptance(call, reply: reply)
      return
    }
    #endif
    let args = call.arguments as? [String: Any] ?? [:]
    guard let id = Self.integer(args["viewId"]), id > 0 else {
      reply(FlutterError(code: "invalidInput", message: "A valid Flutter view is required.", details: nil))
      return
    }
    switch call.method {
    case "bind":
      guard let handle = Self.integer(args["windowHandle"]), handle > 0,
            let primary = args["primary"] as? Bool,
            let window = NSApp.windows.first(where: {
              UInt(bitPattern: Unmanaged.passUnretained($0).toOpaque()) == UInt(handle)
            }),
            let controller = Self.flutterController(in: window.contentViewController),
            controller.attached(), controller.engine === engine, controller.viewIdentifier == id,
            windows[id]?.window == nil || windows[id]?.window === window,
            !primary || primaryViewId == nil || primaryViewId == id else {
        reply(FlutterError(code: "invalidInput", message: "The window does not belong to this Flutter view.", details: nil))
        return
      }
      guard !quitPresentation.isWithdrawn else {
        window.orderOut(nil)
        reply(FlutterError(code: "notReady", message: "Bloat is quitting.", details: nil))
        return
      }
      #if DEBUG
      if Bundle.main.object(forInfoDictionaryKey: "DesktopServicesTesting") as? Bool == true,
         acceptanceBindAlpha[id] == nil {
        acceptanceBindAlpha[id] = Double(window.alphaValue)
      }
      #endif
      guard bindServices(id, window, primary) else {
        reply(FlutterError(code: "notReady", message: "The desktop window could not be attached.", details: nil))
        return
      }
      let firstBinding = windows[id] == nil
      windows[id] = WindowReference(window)
      if primary {
        primaryViewId = id
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        quitPresentation.bindMainWindow(window)
      }
      if firstBinding { window.center() }
      reply(nil)
    case "unbind":
      unbind(id)
      reply(nil)
    case "show", "hide":
      guard let window = windows[id]?.window else {
        reply(FlutterError(code: "notReady", message: "The window has closed.", details: nil))
        return
      }
      if call.method == "hide" {
        window.orderOut(nil)
        #if DEBUG
        if let start = acceptanceCloseStarts.removeValue(forKey: id), !window.isVisible {
          acceptanceCloseHideMs[String(id)] = (ProcessInfo.processInfo.systemUptime - start) * 1000
        }
        #endif
      } else {
        show(window, id: id, deadline: ProcessInfo.processInfo.systemUptime + 2, reply: reply)
        return
      }
      reply(nil)
    default:
      reply(FlutterMethodNotImplemented)
    }
  }

  private func show(_ window: NSWindow, id: Int64, deadline: TimeInterval,
                    reply: @escaping FlutterResult) {
    guard windows[id]?.window === window else {
      reply(FlutterError(code: "notReady", message: "The window has closed.", details: nil))
      return
    }
    guard !quitPresentation.isWithdrawn else {
      reply(FlutterError(code: "notReady", message: "Bloat is quitting.", details: nil))
      return
    }
    if window.alphaValue == 0 {
      guard window.isVisible else {
        reply(FlutterError(code: "notReady", message: "The window has been hidden.", details: nil))
        return
      }
      guard ProcessInfo.processInfo.systemUptime < deadline else {
        reply(FlutterError(code: "notReady", message: "The window did not finish drawing. Try again.", details: nil))
        return
      }
      // endOfFrame submits a scene; the raster thread can still be filling its
      // first surface. Keep the initial window concealed until that surface is
      // attached through AppKit's public view/layer tree. Existing windows do
      // not wait here; quit can withdraw them while this callback is pending.
      var ready = Self.hasViewContents(Self.flutterController(in: window.contentViewController)?.view)
      #if DEBUG
      if acceptancePresentationBlocked { ready = false }
      #endif
      if !ready {
        let refreshRate = window.screen?.maximumFramesPerSecond ?? 60
        let interval = 1.0 / Double(refreshRate > 0 ? refreshRate : 60)
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self, weak window] in
          guard let self = self, let window = window else {
            reply(FlutterError(code: "notReady", message: "The window has closed.", details: nil))
            return
          }
          self.show(window, id: id, deadline: deadline, reply: reply)
        }
        return
      }
    }
    #if DEBUG
    if Bundle.main.object(forInfoDictionaryKey: "DesktopServicesTesting") as? Bool == true {
      if acceptanceFirstRevealHasContents[id] == nil {
        acceptanceFirstRevealHasContents[id] = Self.hasViewContents(
          Self.flutterController(in: window.contentViewController)?.view)
      }
      acceptanceShowCounts[id, default: 0] += 1
    }
    #endif
    window.alphaValue = 1
    if window.isMiniaturized { window.deminiaturize(nil) }
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
    reply(nil)
  }

  private func unbind(_ id: Int64) {
    guard windows.removeValue(forKey: id) != nil else { return }
    unbindServices(id)
    if primaryViewId == id {
      primaryViewId = nil
      quitPresentation.bindMainWindow(nil)
    }
  }

  deinit {
    if let observer = closeObserver { NotificationCenter.default.removeObserver(observer) }
    if let observer = creationObserver { NotificationCenter.default.removeObserver(observer) }
    channel.setMethodCallHandler(nil)
  }

  private static func hasViewContents(_ controllerView: NSView?) -> Bool {
    // Flutter 3.47 puts its rendering view first inside the controller's
    // wrapper. Keep this assumption beside the creation workaround above and
    // verify it when updating Flutter; do not search hosted native controls.
    guard let view = controllerView?.subviews.first else { return false }
    // Flutter's macOS renderer publishes its base surface as an IOSurface on
    // a direct child layer. A native text field's CGImage or a hosted child
    // view's backing layer must not count as the Flutter view's first frame.
    let childLayers = Set(view.subviews.compactMap { $0.layer }.map { ObjectIdentifier($0) })
    return view.layer?.sublayers?.contains(where: {
      !childLayers.contains(ObjectIdentifier($0)) && $0.contents is IOSurface
    }) == true
  }

  #if DEBUG
  // Real-host acceptance is enabled only in explicitly marked disposable Debug
  // bundles. Release contains neither these commands nor synthetic input.
  private func handleAcceptance(_ call: FlutterMethodCall, reply: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    let id = Self.integer(args["viewId"])
    let window = id.flatMap { windows[$0]?.window }
    func descendants(_ root: NSView?) -> [NSView] {
      guard let root = root else { return [] }
      return [root] + root.subviews.flatMap { descendants($0) }
    }
    switch call.method {
    case "testing.headless":
      NSApp.setActivationPolicy(.prohibited)
      reply(nil)
    case "testing.snapshot":
      reply(windows.compactMap { id, reference -> [String: Any]? in
        guard let window = reference.window else { return nil }
        var value: [String: Any] = ["viewId": id, "primary": primaryViewId == id, "visible": window.isVisible,
          "title": window.title,
          "nativeMaterial": window.contentViewController.map { String(describing: type(of: $0)) } ?? "none",
          "windowOpaque": window.isOpaque,
          "flutterBackgroundAlpha": Self.flutterController(in: window.contentViewController)?.backgroundColor?.alphaComponent ?? 1,
          "titlebarTransparent": window.titlebarAppearsTransparent,
          "windowBackgroundAlpha": window.backgroundColor.alphaComponent,
          "dark": window.appearance?.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
          "attachedSheet": window.attachedSheet != nil,
          "alpha": Double(window.alphaValue), "showCount": acceptanceShowCounts[id] ?? 0,
          "frame": [window.frame.origin.x, window.frame.origin.y, window.frame.width, window.frame.height],
          "focused": NSApp.isActive && window.isKeyWindow,
          "minimumWidth": window.contentMinSize.width, "minimumHeight": window.contentMinSize.height,
          "credentialFields": descendants(window.contentView).filter { $0 is NSSecureTextField }.count,
          "currentFlutterContents": Self.hasViewContents(Self.flutterController(in: window.contentViewController)?.view),
          "sameEngine": Self.flutterController(in: window.contentViewController)?.engine === engine]
        if let visible = acceptanceCreationVisible[id] { value["visibleBeforeConcealment"] = visible }
        if let alpha = acceptanceBindAlpha[id] { value["alphaAtFirstBind"] = alpha }
        if let hasContents = acceptanceFirstRevealHasContents[id] {
          value["firstRevealHasFlutterContents"] = hasContents
        }
        return value
      })
    case "testing.resize":
      window?.setContentSize(NSSize(width: 640, height: 720))
      reply(window != nil)
    case "testing.blockPresentation":
      guard let blocked = args["blocked"] as? Bool else {
        reply(FlutterError(code: "invalidInput", message: "A blocked flag is required.", details: nil))
        return
      }
      acceptancePresentationBlocked = blocked
      reply(nil)
    case "testing.presentationReadiness":
      reply(Dictionary(uniqueKeysWithValues: acceptanceFirstRevealHasContents.map { (String($0.key), $0.value) }))
    case "testing.hideAll":
      for reference in windows.values { reference.window?.orderOut(nil) }
      reply(nil)
    case "testing.settings":
      reply(NSApp.sendAction(NSSelectorFromString("showBloatSettings:"), to: NSApp.delegate, from: nil))
    case "testing.about":
      reply(NSApp.sendAction(NSSelectorFromString("showBloatAbout:"), to: NSApp.delegate, from: nil))
    case "testing.reopen":
      _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
      reply(nil)
    case "testing.close":
      let dispatchStart = ProcessInfo.processInfo.systemUptime
      if let id = id, window != nil {
        acceptanceCloseStarts[id] = dispatchStart
      }
      window?.performClose(nil)
      if let id = id {
        acceptanceCloseDispatchMs[String(id)] = (ProcessInfo.processInfo.systemUptime - dispatchStart) * 1000
      }
      reply(window != nil)
    case "testing.closeIdle":
      guard let id = id, let window = window else { reply(false); return }
      // Complete the channel call before issuing a native close. Calling
      // performClose inside the channel handler gives Dart an unrelated event
      // that can drain microtasks and conceal an idle native-callback stall.
      window.makeFirstResponder(nil)
      reply(true)
      DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self, weak window] in
        guard let self = self, let window = window,
              self.windows[id]?.window === window else { return }
        let start = ProcessInfo.processInfo.systemUptime
        self.acceptanceCloseStarts[id] = start
        window.performClose(nil)
        self.acceptanceCloseDispatchMs[String(id)] =
          (ProcessInfo.processInfo.systemUptime - start) * 1000
      }
    case "testing.closeHideTimes":
      reply(acceptanceCloseHideMs)
    case "testing.closeDispatchTimes":
      reply(acceptanceCloseDispatchMs)
    case "testing.makeKey":
      if let window = window {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
      }
      reply(window != nil)
    case "testing.type":
      let secure = args["secure"] as? Bool ?? false
      guard let window = window,
            let field = descendants(window.contentView).compactMap({ $0 as? NSTextField })
              .first(where: { $0.isEditable && ($0 is NSSecureTextField) == secure }),
            window.makeFirstResponder(field), let editor = field.currentEditor() as? NSTextView else {
        reply(FlutterError(code: "notReady", message: "The synthetic credential editor is unavailable.", details: nil))
        return
      }
      editor.selectAll(nil)
      editor.insertText(secure ? "synthetic-window-password" : "synthetic-window-user", replacementRange: editor.selectedRange())
      reply(nil)
    case "testing.userQuit":
      reply(nil)
      DispatchQueue.main.async {
        print("BLOAT_WINDOWS_NATIVE_QUIT \(Date().timeIntervalSince1970)")
        fflush(stdout)
        _ = NSApp.sendAction(NSSelectorFromString("requestUserQuit:"), to: NSApp.delegate, from: nil)
        if args["stallMain"] as? Bool == true { Thread.sleep(forTimeInterval: 5) }
      }
    default: reply(FlutterMethodNotImplemented)
    }
  }
  #endif
}
