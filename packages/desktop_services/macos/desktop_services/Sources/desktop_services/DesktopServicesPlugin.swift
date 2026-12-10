import Cocoa
import FlutterMacOS
import AuthenticationServices
import UserNotifications

public final class DesktopServicesPlugin: NSObject, FlutterPlugin, FlutterStreamHandler,
  UNUserNotificationCenterDelegate, ASWebAuthenticationPresentationContextProviding {
  // UserNotifications has one delegate per process. Secondary engines retain
  // independent window/files/browser services and explicitly report no notification ownership.
  private static weak var notificationOwner: DesktopServicesPlugin?
  private let center = UNUserNotificationCenter.current()
  private let gate: NotificationGate
  private let seenHistory: NotificationSeenHistory
  private let keys: [String: String]
  private let implicitWindowBinding: DesktopWindowBinding
  private let windowRegistry = DesktopWindowRegistry()
  private var windowBinding: DesktopWindowBinding { windowRegistry.primary ?? implicitWindowBinding }
  private var window: NSWindow? { windowBinding.window }
  private var sink: FlutterEventSink?
  private var observers: [NSObjectProtocol] = []
  private var files: DesktopFilesNative
  private let storage = DesktopStorageNative()
  private var credentialsFactory: DesktopCredentialsFactory?
  private var mediaFactory: DesktopMediaFactory?
  private var videoTextures: DesktopVideoTextures?
  private let dropGate = DesktopDropGate()
  private var container: AttachmentDropView?
  private weak var contentHost: DesktopContentHost?
  private var windowMaterials: [ObjectIdentifier: DesktopWindowMaterial] = [:]
  private let displayPreferences = DesktopDisplayPreferencesNative()
  private var spellDocument: DesktopSpelling?
  private var spelling: DesktopSpelling {
    if let spellDocument { return spellDocument }
    let document = DesktopSpelling(); spellDocument = document; return document
  }
  private var callbacks: [UUID: FlutterResult] = [:]
  private var callbackWindows: [UUID: Int64] = [:]
  private var browser: ASWebAuthenticationSession?
  private var browserReply: FlutterResult?
  private var browserID: UUID?
  private var browserWindow: NSWindow?
  private var disposed = false
  private var responses = 0
  #if DEBUG
  private var holdNextResponse = false
  private var heldResponse: DesktopAction?
  private var acceptsTesting: Bool {
    ProcessInfo.processInfo.environment["DESKTOP_SERVICES_ACCEPTANCE"] == "1" ||
      Bundle.main.object(forInfoDictionaryKey: "DesktopServicesTesting") as? Bool == true
  }
  #endif

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = DesktopServicesPlugin(view: registrar.viewController?.view ?? registrar.view)
    let credentialsFactory = DesktopCredentialsFactory(messenger: registrar.messenger, flutterView: instance.windowBinding.view,
      resolveFlutterView: { [weak instance] window in instance?.flutterView(in: window) })
    instance.credentialsFactory = credentialsFactory
    registrar.register(credentialsFactory, withId: DesktopCredentialsFactory.viewType)
    let mediaFactory = DesktopMediaFactory(messenger: registrar.messenger)
    instance.mediaFactory = mediaFactory
    registrar.register(mediaFactory, withId: DesktopMediaFactory.viewType)
    instance.videoTextures = DesktopVideoTextures(registrar: registrar)
    let channel = FlutterMethodChannel(name: "dev.slopbot.desktop_services/methods", binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { [weak instance] call, result in
      guard let instance = instance else { result(FlutterError(code: "notReady", message: "Desktop engine detached.", details: nil)); return }
      instance.handle(call, result: result)
    }
    let events = FlutterEventChannel(name: "dev.slopbot.desktop_services/events", binaryMessenger: registrar.messenger)
    events.setStreamHandler(instance)
    registrar.publish(instance)
    registrar.addApplicationDelegate(instance)
  }

  init(view: NSView?) {
    implicitWindowBinding = DesktopWindowBinding(view: view)
    files = DesktopFilesNative(window: view?.window)
    let namespace = Bundle.main.object(forInfoDictionaryKey: "DesktopServicesNotificationNamespace") as? String ?? "desktop_services.notifications"
    seenHistory = NotificationSeenHistory(defaults: .standard, namespace: namespace)
    gate = NotificationGate(seen: seenHistory.load())
    keys = Bundle.main.object(forInfoDictionaryKey: "DesktopServicesNotificationRoutingKeys") as? [String: String] ?? ["scope":"scope", "target":"target", "marker":"marker"]
    super.init()
    displayPreferences.changed = { [weak self] value in
      guard let self = self, !self.disposed else { return }
      self.publishDisplayPreferences(value)
    }
    _ = ownNotifications()
    files.dropped = { [weak self] context, values in
      guard let self = self else { return }
      guard !self.disposed, self.dropGate.accepts(context), self.sink != nil else {
        self.files.discard(values); return
      }
      if let message = values.first?["error"] as? String { self.sink?(["type":"dropError", "message":message, "context":context.wire]) }
      else { self.sink?(["type":"files", "files":values, "context":context.wire]) }
    }
    // Registration occurs while FlutterViewController is still wiring its view.
    // Reparent only its root view, after registration/awakeFromNib completes.
    DispatchQueue.main.async { [weak self] in self?.attachWindow() }
    for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
                 NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                 NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        DispatchQueue.main.async { [weak self] in
          guard let self = self, !self.disposed else { return }
          self.attachWindow()
          self.publishFocus()
        }
      })
    }
  }

  private func flutterController(in controller: NSViewController?) -> FlutterViewController? {
    guard let controller = controller else { return nil }
    if let flutter = controller as? FlutterViewController { return flutter }
    for child in controller.children {
      if let flutter = flutterController(in: child) { return flutter }
    }
    return nil
  }
  private func flutterView(in window: NSWindow) -> NSView? {
    windowRegistry.view(in: window) ?? flutterController(in: window.contentViewController)?.view
  }

  /// The embedding host validates engine ownership before registering its SDK-created window.
  @discardableResult public func bindWindow(viewId: Int64, window: NSWindow, primary: Bool = false) -> Bool {
    guard !disposed, let view = flutterController(in: window.contentViewController)?.view else { return false }
    let previous = windowRegistry.binding(for: viewId)?.hostWindow
    let oldPrimary = self.window
    let hadPrimary = windowRegistry.primaryViewId != nil || oldPrimary != nil
    guard windowRegistry.bind(viewId: viewId, window: window, view: view, primary: primary) else { return false }
    if let previous = previous, previous !== window { cancelWindowWork(viewId: viewId, window: previous) }
    if oldPrimary !== self.window {
      detachDropHost(from: oldPrimary)
      // Initial registration can follow Dart's first destination update.
      // Only moving an established primary invalidates that destination.
      if hadPrimary { dropGate.bind(nil) }
    }
    attachWindow(); publishFocus()
    return true
  }

  public func unbindWindow(viewId: Int64) {
    let oldPrimary = window
    let registered = windowRegistry.unbind(viewId: viewId)
    if let registered = registered { removeMaterial(in: registered) }
    cancelWindowWork(viewId: viewId, window: registered)
    sink?(["type":"focus", "viewId":viewId, "focused":false])
    if oldPrimary !== window { detachDropHost(from: oldPrimary); dropGate.bind(nil) }
    attachWindow(); publishFocus()
  }

  private func cancelWindowWork(viewId: Int64, window: NSWindow?) {
    let ids = callbackWindows.filter { $0.value == viewId }.map { $0.key }
    for id in ids {
      callbackWindows.removeValue(forKey: id)
      callbacks.removeValue(forKey: id)?(error("cancelled", "The desktop window was closed."))
    }
    if let window = window {
      files.cancel(in: window)
      if browserWindow === window { cancelBrowser() }
    }
  }

  private func detachDropHost(from window: NSWindow?) {
    container?.receiveFiles = nil; container?.acceptsFiles = nil
    if let window = window { contentHost?.restore(in: window) }
    contentHost = nil; container = nil
  }

  private func publishFocus() {
    gate.updateFocus(focused)
    sink?(["type":"focus", "focused":focused])
    for (id, window) in windowRegistry.windows {
      sink?(["type":"focus", "viewId":id, "focused":isFocused(window)])
    }
  }

  private func publishDisplayPreferences(_ value: [String: Bool]) {
    var event: [String: Any] = value
    event["type"] = "displayPreferences"
    sink?(event)
  }

  private func removeMaterial(in window: NSWindow) {
    windowMaterials.removeValue(forKey: ObjectIdentifier(window))?.restore(in: window)
  }

  private func setGlass(_ enabled: Bool, in window: NSWindow) -> Bool {
    if !enabled { removeMaterial(in: window); return true }
    let key = ObjectIdentifier(window)
    if windowMaterials[key] != nil { return true }
    guard let root = window.contentViewController, let flutter = flutterController(in: root) else { return false }
    let responder = window.firstResponder as? NSView
    let restoreResponder = responder.map { $0 === root.view || $0.isDescendant(of: root.view) } ?? false
    let host = DesktopWindowMaterial(hosted: root, window: window) { [weak flutter] color in
      flutter?.backgroundColor = color
    }
    window.contentViewController = host
    window.isOpaque = false
    // The native titlebar is outside the material's content rect. Preserve its
    // backing color; only the Flutter scene above the material is transparent.
    flutter.backgroundColor = .clear
    windowMaterials[key] = host
    if restoreResponder { window.makeFirstResponder(responder) }
    return true
  }

  private func ownNotifications() -> Bool {
    if Self.notificationOwner == nil && center.delegate == nil && !disposed {
      Self.notificationOwner = self; center.delegate = self
    }
    return Self.notificationOwner === self && center.delegate === self
  }
  private func attachWindow() {
    guard !disposed else { return }
    // Services use the actual attached window even when its root is a native
    // controller. Only the optional drop wrapper requires a Flutter root.
    files.window = window
    guard container == nil, let view = windowBinding.view, let window = window,
      let controller = windowBinding.rootController else { return }
    let wrapper = AttachmentDropView(frame: view.frame)
    let responder = window.firstResponder as? NSView
    let restoreResponder = responder.map { $0 === view || $0.isDescendant(of: view) } ?? false
    let host = DesktopContentHost(hosted: controller, container: wrapper)
    window.contentViewController = host
    contentHost = host
    if restoreResponder { window.makeFirstResponder(responder) }
    wrapper.acceptsFiles = { [weak self] in self?.dropGate.current != nil }
    wrapper.receiveFiles = { [weak self] urls in
      guard let self = self, !self.disposed, let context = self.dropGate.current else { return false }
      self.files.drop(urls, context: context)
      return true
    }
    container = wrapper
  }
  private func isFocused(_ window: NSWindow?) -> Bool { NSApp.isActive && window?.isKeyWindow == true && window?.isVisible == true && window?.isMiniaturized == false }
  private var focused: Bool { isFocused(window) }
  private func action(_ info: [AnyHashable: Any]) -> DesktopAction? {
    guard let scope = info[keys["scope"] ?? "scope"] as? String,
      let target = info[keys["target"] ?? "target"] as? String else { return nil }
    return DesktopAction(scope: scope, target: target, marker: info[keys["marker"] ?? "marker"] as? String ?? "")
  }
  private func metadata(_ action: DesktopAction, epoch: UInt64) -> [String: Any] {
    [keys["scope"] ?? "scope":action.scope, keys["target"] ?? "target":action.target,
     keys["marker"] ?? "marker":action.marker, "desktopServicesEpoch":NSNumber(value: epoch)]
  }
  private func logicalIdentifier(_ request: UNNotificationRequest) -> String {
    // Older versions already used threadIdentifier for the logical group.
    request.content.threadIdentifier.isEmpty ? request.identifier : request.content.threadIdentifier
  }
  private func retained(_ request: UNNotificationRequest) -> Bool {
    gate.retains(identifier: logicalIdentifier(request), requestIdentifier: request.identifier)
  }
  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    guard !disposed else { return FlutterError(code: "notReady", message: "Desktop engine detached.", details: nil) }
    sink = events; publishFocus(); publishDisplayPreferences(displayPreferences.value)
    if !gate.actions.isEmpty { events(["type":"actionsAvailable", "newAction":false]) }
    return nil
  }
  public func onCancel(withArguments arguments: Any?) -> FlutterError? { sink = nil; return nil }
  private func error(_ code: String, _ message: String) -> FlutterError { FlutterError(code: code, message: message, details: nil) }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "dispose" { dispose(); result(nil); return }
    guard !disposed else { result(error("notReady", "Desktop engine detached.")); return }
    attachWindow()
    let id = UUID(); callbacks[id] = result
    let reply: FlutterResult = { [weak self] value in
      guard let callback = self?.callbacks.removeValue(forKey: id) else { return }
      self?.callbackWindows.removeValue(forKey: id)
      callback(value)
    }
    let args = call.arguments as? [String: Any] ?? [:]
    let usesWindow = call.method == "capabilities" || ["window.", "files.", "authentication."].contains { call.method.hasPrefix($0) }
    var targetWindow = window
    var targetViewId = windowRegistry.primaryViewId
    if let raw = args["viewId"] {
      guard usesWindow, let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
        number.int64Value >= 0, number.doubleValue == Double(number.int64Value) else {
        reply(error("invalidInput", "Invalid desktop view identifier.")); return
      }
      targetViewId = number.int64Value
      guard let registered = windowRegistry.binding(for: number.int64Value)?.window else {
        reply(error("notReady", "The desktop window is not registered.")); return
      }
      targetWindow = registered
    }
    if usesWindow, let targetViewId = targetViewId { callbackWindows[id] = targetViewId }
    if call.method.hasPrefix("notifications.") && !ownNotifications() {
      reply(error("notReady", "Another engine owns process notification delivery.")); return
    }
    switch call.method {
    case "display.preferences": reply(displayPreferences.value)
    case "storage.read", "storage.write", "storage.delete":
      storage.perform(call.method, arguments: args) { outcome in
        switch outcome {
        case .success(let value): reply(value)
        case .failure(let failure):
          reply(FlutterError(code: failure.code, message: failure.message,
            details: failure.status.map { ["status": $0] }))
        }
      }
    case "capabilities": reply(["notifications":ownNotifications(), "window":targetWindow != nil, "files":targetWindow != nil, "authentication":targetWindow != nil])
    case "window.state": reply(["focused":isFocused(targetWindow), "visible":targetWindow?.isVisible ?? false])
    case "window.appearance":
      guard let window = targetWindow else { reply(error("notReady", "A host window is required.")); return }
      guard let dark = args["dark"] as? Bool, let number = args["backgroundArgb"] as? NSNumber,
        number.doubleValue >= 0, number.doubleValue <= 4294967295,
        number.doubleValue.rounded() == number.doubleValue,
        number.uint32Value >> 24 == 255 else {
        reply(error("invalidInput", "Window backgrounds must be opaque ARGB colors.")); return
      }
      let color = number.uint32Value
      window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      let background = NSColor(srgbRed: CGFloat((color >> 16) & 255) / 255,
        green: CGFloat((color >> 8) & 255) / 255, blue: CGFloat(color & 255) / 255, alpha: 1)
      window.backgroundColor = background
      if let material = windowMaterials[ObjectIdentifier(window)] {
        material.updateBackground(background)
      } else {
        flutterController(in: window.contentViewController)?.backgroundColor = background
      }
      reply(nil)
    case "window.glass":
      guard let window = targetWindow else { reply(error("notReady", "A host window is required.")); return }
      guard let enabled = args["enabled"] as? Bool else {
        reply(error("invalidInput", "A native material preference is required.")); return
      }
      guard setGlass(enabled, in: window) else {
        reply(error("notReady", "A Flutter window is required for the native material.")); return
      }
      reply(nil)
    case "window.show":
      guard let window = targetWindow else { reply(error("notReady", "A host window is required.")); return }
      showWindow(window); reply(nil)
    case "window.close":
      guard let window = targetWindow else { reply(error("notReady", "A host window is required.")); return }
      // Closing may synchronously unbind this view and cancel its outstanding work.
      // Acknowledge the close request before the host's lifecycle callback runs.
      reply(nil); window.performClose(nil)
    case "notifications.settings": settings(reply)
    case "notifications.requestAuthorization":
      center.requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] _, error in DispatchQueue.main.async {
        guard let self = self else { return }
        // macOS can report an authorization error when the user chooses Don't
        // Allow. Return the authoritative denied state so callers can show
        // Settings and avoid treating a normal refusal as a retryable failure.
        self.settings(reply, authorizationFailed: error != nil)
      }}
    case "notifications.openSettings":
      if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")") { NSWorkspace.shared.open(url) }
      reply(nil)
    case "notifications.configure":
      gate.configure(enabled: args["enabled"] as? Bool ?? false, sound: args["sound"] as? Bool ?? true, badge: args["badge"] as? Bool ?? true)
      if args["clearDelivered"] as? Bool == true {
        clearAll()
      } else if !gate.enabled {
        // Suspending future delivery must preserve existing cold-launch cards.
        // The application explicitly requests removal for its privacy policy.
        center.removeAllPendingNotificationRequests()
      }
      if !gate.enabled || !gate.badge { NSApp.dockTile.badgeLabel = nil }
      reply(NSNumber(value: gate.configuration))
    case "notifications.scope":
      let previousSeen = gate.seen
      gate.bind(args["scope"] as? String)
      if previousSeen != gate.seen { seenHistory.save(gate.seen) }
      removeUnregisteredScopes()
      reply(nil)
    case "notifications.scopes":
      guard let scopes = args["scopes"] as? [String], scopes.allSatisfy({ !$0.isEmpty }) else { reply(error("invalidInput", "Notification scopes are required.")); return }
      let previousSeen = gate.seen
      gate.bindScopes(Set(scopes))
      if previousSeen != gate.seen { seenHistory.save(gate.seen) }
      removeUnregisteredScopes(); reply(nil)
    case "notifications.configureScope":
      guard let scope = args["scope"] as? String, gate.scopes.contains(scope) else { reply(error("invalidInput", "A registered notification scope is required.")); return }
      let enabled = args["enabled"] as? Bool ?? false
      let revision = gate.configureScope(scope, enabled: enabled, sound: args["sound"] as? Bool ?? true)
      if args["clearDelivered"] as? Bool == true { clearScope(scope) }
      else if !enabled { clearScope(scope, delivered: false) }
      reply(NSNumber(value: revision))
    case "notifications.view": gate.updateView(targets: args["targets"] as? [String] ?? [], focused: focused, scope: args["scope"] as? String); reply(nil)
    case "notifications.post": post(args, reply)
    case "notifications.markViewed": remove(args, read: true); reply(nil)
    case "notifications.clearTarget": remove(args, read: false); reply(nil)
    case "notifications.clearAll": clearAll(); reply(nil)
    case "notifications.clearScope":
      guard let scope = args["scope"] as? String else { reply(error("invalidInput", "A notification scope is required.")); return }
      clearScope(scope); reply(nil)
    case "notifications.takeActions": reply(gate.takeActions())
    case "notifications.badge":
      let count = args["count"] as? Int ?? 0, request = gate.beginBadgeUpdate()
      if !gate.scopes.isEmpty && gate.enabled && gate.badge && count > 0 {
        center.getNotificationSettings { [weak self] value in DispatchQueue.main.async {
          guard let self = self, !self.disposed, self.gate.currentBadgeUpdate(request) else { return }
          NSApp.dockTile.badgeLabel = value.authorizationStatus == .authorized && value.badgeSetting == .enabled ? (count > 999 ? "999+" : String(count)) : nil
        }}
      } else { NSApp.dockTile.badgeLabel = nil }
      reply(nil)
    case "files.dropContext":
      guard targetWindow === window else { reply(error("unsupported", "File drops belong to the primary window.")); return }
      if args["context"] == nil || args["context"] is NSNull {
        dropGate.bind(nil); reply(nil); return
      }
      guard let value = args["context"] as? [String: Any], let context = DesktopDropContext.decode(value) else {
        reply(error("invalidInput", "Invalid file drop context.")); return
      }
      dropGate.bind(context); reply(nil)
    case "files.pick": files.pick(reply, in: targetWindow)
    case "files.copyImage":
      guard let width = args["width"] as? Int, let height = args["height"] as? Int,
        let pixels = args["rgba"] as? FlutterStandardTypedData,
        let image = DesktopClipboardImage.image(width: width, height: height, rgba: pixels.data) else {
        reply(error("invalidInput", "Invalid clipboard image.")); return
      }
      if DesktopClipboardImage.write(image, to: .general) { reply(nil) }
      else { reply(error("failed", "Could not write the image to the clipboard.")) }
    case "files.paste": files.paste(reply)
    case "files.save": files.save(args, in: targetWindow, result: reply)
    case "files.beginSave": files.beginSave(args, in: targetWindow, result: reply)
    case "files.read", "files.closeRead": files.readChunk(args, close: call.method == "files.closeRead", result: reply)
    case "files.writeSave", "files.commitSave", "files.cancelSave": files.updateSave(call.method, args, in: targetWindow, result: reply)
    case "spelling.check":
      guard let text = args["text"] as? String else { reply(error("invalidInput", "Invalid text to check.")); return }
      spelling.check(text) { reply($0) }
    case "spelling.guesses":
      guard let text = args["text"] as? String, let start = args["start"] as? Int, let end = args["end"] as? Int,
        let guesses = spelling.guesses(text, start: start, end: end) else {
        reply(error("invalidInput", "Invalid word to correct.")); return
      }
      reply(guesses)
    case "spelling.learn", "spelling.ignore":
      guard let word = args["word"] as? String, DesktopSpelling.isWord(word) else {
        reply(error("invalidInput", "Invalid word.")); return
      }
      if call.method == "spelling.learn" { spelling.learn(word) } else { spelling.ignore(word) }
      reply(nil)
    case "timeZones.current": reply(DesktopTimeZones.current())
    case "timeZones.offset":
      guard let zone = args["zone"] as? String, DesktopTimeZones.isZoneName(zone),
        let millis = args["millis"] as? NSNumber, CFGetTypeID(millis) != CFBooleanGetTypeID(),
        millis.doubleValue == Double(millis.int64Value) else {
        reply(error("invalidInput", "Invalid time zone request.")); return
      }
      reply(DesktopTimeZones.offset(zone: zone, at: Date(timeIntervalSince1970: Double(millis.int64Value) / 1000)))
    case "authentication.start": authenticate(args, in: targetWindow, reply)
    case "authentication.cancel":
      guard browser == nil || browserWindow === targetWindow else { reply(error("notReady", "Another window owns browser authentication.")); return }
      cancelBrowser(); reply(nil)
    #if DEBUG
    case "testHoldResponse":
      guard acceptsTesting, heldResponse == nil else { reply(FlutterMethodNotImplemented); return }
      holdNextResponse = true; reply(nil)
    case "testReleaseResponse":
      guard acceptsTesting else { reply(FlutterMethodNotImplemented); return }
      holdNextResponse = false
      let held = heldResponse; heldResponse = nil
      reply(held.map { routeResponse($0) } ?? false)
    case "testPending":
      guard acceptsTesting else { reply(FlutterMethodNotImplemented); return }
      // Deliberately held by the real reply tracker until explicit disposal.
      return
    case "testState":
      guard acceptsTesting,
        let scope = args["scope"] as? String, gate.scopes.isEmpty || gate.scopes.contains(scope) else { reply(FlutterMethodNotImplemented); return }
      center.getDeliveredNotifications { [weak self] values in
        guard let self = self else { return }
        self.center.getPendingNotificationRequests { [weak self] pending in DispatchQueue.main.async {
          guard let self = self else { return }
          reply(["delivered":values.filter { self.action($0.request.content.userInfo)?.scope == scope }.map { item -> [String: Any] in
            let action = self.action(item.request.content.userInfo)!
            return ["identifier":item.request.identifier, "title":item.request.content.title, "body":item.request.content.body,
              "sound":item.request.content.sound != nil, "scope":action.scope, "target":action.target, "marker":action.marker]
          }, "pending":pending.filter { self.action($0.content.userInfo)?.scope == scope }.count,
            "focused":self.focused, "visible":self.window?.isVisible ?? false,
            "miniaturized":self.window?.isMiniaturized ?? false, "responseCount":self.responses,
            "ownsDelegate":self.center.delegate === self, "badge":NSApp.dockTile.badgeLabel ?? "",
            "heldResponse":self.heldResponse != nil])
        }}
      }
    #endif
    default: reply(FlutterMethodNotImplemented)
    }
  }

  private func settings(_ reply: @escaping FlutterResult, authorizationFailed: Bool = false) {
    center.getNotificationSettings { value in DispatchQueue.main.async {
      if authorizationFailed && value.authorizationStatus == .notDetermined {
        reply(self.error("denied", "The OS could not authorize notifications.")); return
      }
      let permission: String
      switch value.authorizationStatus {
      case .notDetermined: permission = "notDetermined"
      case .denied: permission = "denied"
      case .authorized: permission = "authorized"
      case .provisional: permission = "provisional"
      @unknown default: permission = "unknown"
      }
      reply(["permission":permission, "alerts":value.alertSetting == .enabled,
        "sound":value.soundSetting == .enabled, "badge":value.badgeSetting == .enabled])
    }}
  }
  private func clearAll() {
    gate.clear(); center.removeAllDeliveredNotifications(); center.removeAllPendingNotificationRequests()
    NSApp.dockTile.badgeLabel = nil
  }
  private func removeUnregisteredScopes() {
    if gate.scopes.isEmpty { NSApp.dockTile.badgeLabel = nil }
    center.getDeliveredNotifications { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removeDeliveredNotifications(withIdentifiers: values.filter { item in
        guard let value = self.action(item.request.content.userInfo) else { return false }
        return !self.gate.scopes.contains(value.scope) && !self.retained(item.request)
      }.map { $0.request.identifier })
    }}
    center.getPendingNotificationRequests { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removePendingNotificationRequests(withIdentifiers: values.filter { item in
        guard let value = self.action(item.content.userInfo) else { return false }
        return !self.gate.scopes.contains(value.scope) && !self.retained(item)
      }.map(\.identifier))
    }}
  }
  private func clearScope(_ scope: String, delivered: Bool = true) {
    gate.clearScope(scope)
    func matches(_ request: UNNotificationRequest) -> Bool {
      guard let value = action(request.content.userInfo), value.scope == scope else { return false }
      // A newer admitted post must survive an older asynchronous clear.
      return !retained(request)
    }
    if delivered {
      center.getDeliveredNotifications { [weak self] values in DispatchQueue.main.async {
        guard let self = self, !self.disposed else { return }
        self.center.removeDeliveredNotifications(withIdentifiers: values.filter { matches($0.request) }.map { $0.request.identifier })
      }}
    }
    center.getPendingNotificationRequests { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removePendingNotificationRequests(withIdentifiers: values.filter(matches).map(\.identifier))
    }}
  }
  private func remove(_ args: [String: Any], read: Bool) {
    guard let scope = args["scope"] as? String ?? gate.scope, gate.scopes.contains(scope), let target = args["target"] as? String else { return }
    let markers = Set(args["markers"] as? [String] ?? [])
    if read { gate.markViewed(Array(markers), scope: scope) } else { gate.forget(target: target, scope: scope) }
    let shouldRemove = gate.removalFilter(scope: scope, target: target, markers: read ? markers : nil)
    func matches(_ request: UNNotificationRequest) -> Bool {
      guard let value = action(request.content.userInfo) else { return false }
      return shouldRemove(value, logicalIdentifier(request), request.identifier)
    }
    center.getDeliveredNotifications { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removeDeliveredNotifications(withIdentifiers: values.filter { matches($0.request) }.map { $0.request.identifier })
    }}
    center.getPendingNotificationRequests { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removePendingNotificationRequests(withIdentifiers: values.filter(matches).map(\.identifier))
    }}
  }
  private func removeReplaced(identifier: String) {
    center.getDeliveredNotifications { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removeDeliveredNotifications(withIdentifiers: values.filter {
        self.logicalIdentifier($0.request) == identifier && !self.retained($0.request)
      }.map { $0.request.identifier })
    }}
    center.getPendingNotificationRequests { [weak self] values in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      self.center.removePendingNotificationRequests(withIdentifiers: values.filter {
        self.logicalIdentifier($0) == identifier && !self.retained($0)
      }.map(\.identifier))
    }}
  }
  private func post(_ args: [String: Any], _ reply: @escaping FlutterResult) {
    guard let identifier = args["identifier"] as? String, let scope = args["scope"] as? String,
      let target = args["target"] as? String, let marker = args["marker"] as? String,
      !identifier.isEmpty, !scope.isEmpty, !target.isEmpty, !marker.isEmpty else { reply(error("invalidInput", "Notification routing identifiers are required.")); return }
    guard let revision = args["configuration"] as? NSNumber else { reply(error("invalidInput", "A notification configuration revision is required.")); return }
    let visibilityTarget = args["visibilityTarget"] as? String ?? target
    guard !visibilityTarget.isEmpty else { reply(error("invalidInput", "A notification visibility target must not be empty.")); return }
    let requestIdentifier = UUID().uuidString
    let epoch = gate.begin(scope: scope, target: target, marker: marker, identifier: identifier, requestIdentifier: requestIdentifier, visibilityTarget: visibilityTarget, configuration: revision.uint64Value, focused: focused)
    seenHistory.save(gate.seen)
    guard let epoch = epoch else { reply(false); return }
    center.getNotificationSettings { [weak self] settings in DispatchQueue.main.async {
      guard let self = self, !self.disposed else { return }
      guard self.gate.current(epoch: epoch, scope: scope, target: target, marker: marker, identifier: identifier, requestIdentifier: requestIdentifier, focused: self.focused),
        settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else { reply(false); return }
      let content = UNMutableNotificationContent()
      content.title = args["title"] as? String ?? ""
      content.body = args["body"] as? String ?? ""
      content.threadIdentifier = identifier
      content.userInfo = self.metadata(DesktopAction(scope: scope, target: target, marker: marker), epoch: epoch)
      if self.gate.allowsSound(scope) && settings.soundSetting == .enabled && args["sound"] as? Bool == true { content.sound = .default }
      self.center.add(UNNotificationRequest(identifier: requestIdentifier, content: content, trigger: nil)) { [weak self] failure in DispatchQueue.main.async {
        guard let self = self, !self.disposed else { return }
        if !self.gate.current(epoch: epoch, scope: scope, target: target, marker: marker, identifier: identifier, requestIdentifier: requestIdentifier, focused: self.focused) {
          self.center.removeDeliveredNotifications(withIdentifiers: [requestIdentifier])
          self.center.removePendingNotificationRequests(withIdentifiers: [requestIdentifier])
          reply(false); return
        }
        if failure == nil { self.removeReplaced(identifier: identifier) }
        reply(failure == nil ? true : self.error("failed", "The OS could not accept the notification."))
      }}
    }}
  }
  public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void) {
    DispatchQueue.main.async { [weak self] in
      guard let self = self, !self.disposed, let action = self.action(notification.request.content.userInfo),
        let epoch = notification.request.content.userInfo["desktopServicesEpoch"] as? NSNumber,
        self.gate.current(epoch: epoch.uint64Value, scope: action.scope, target: action.target, marker: action.marker, identifier: self.logicalIdentifier(notification.request), requestIdentifier: notification.request.identifier, focused: self.focused) else { completion([]); return }
      var options: UNNotificationPresentationOptions = [.banner, .list]
      if notification.request.content.sound != nil { options.insert(.sound) }
      completion(options)
    }
  }
  public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completion: @escaping () -> Void) {
    DispatchQueue.main.async { [weak self] in
      defer { completion() }
      guard let self = self, !self.disposed else { return }
      self.responses += 1
      guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
        let action = self.action(response.notification.request.content.userInfo) else { return }
      #if DEBUG
      // Hold one actual OS response, after acknowledging the OS, to exercise
      // account teardown racing with delivery. No synthetic action is created.
      if self.holdNextResponse { self.holdNextResponse = false; self.heldResponse = action; return }
      #endif
      self.routeResponse(action)
    }
  }
  @discardableResult private func routeResponse(_ action: DesktopAction) -> Bool {
    guard gate.enqueue(action) else { return false }
    sink?(["type":"actionsAvailable", "newAction":true]); showWindow(); return true
  }
  private func showWindow(_ target: NSWindow? = nil) {
    let selected = target ?? window
    if selected?.isMiniaturized == true { selected?.deminiaturize(nil) }
    selected?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
  }
  public func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { browserWindow ?? NSWindow() }
  private func cancelBrowser() {
    browserID = nil; browser?.cancel(); browser = nil; browserWindow = nil
    browserReply?(error("cancelled", "Browser authentication was cancelled.")); browserReply = nil
  }
  private func authenticate(_ args: [String: Any], in target: NSWindow?, _ reply: @escaping FlutterResult) {
    guard let window = target else { reply(error("notReady", "A visible host window is required.")); return }
    guard browser == nil else { reply(error("notReady", "Browser authentication is already active.")); return }
    guard let value = args["url"] as? String, let url = URL(string: value),
      url.scheme == "https" || url.scheme == "http" && ["127.0.0.1", "localhost", "::1"].contains(url.host ?? ""),
      let callback = args["callback"] as? String, let route = URLComponents(string: callback), let scheme = route.scheme else {
      reply(error("invalidInput", "A secure URL and registered callback are required.")); return
    }
    let id = UUID(); browserID = id; browserReply = reply; browserWindow = window
    let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { [weak self] callback, _ in DispatchQueue.main.async {
      guard let self = self, self.browserID == id else { return }
      self.browserID = nil; self.browser = nil; self.browserWindow = nil
      let result = self.browserReply; self.browserReply = nil
      guard let callback = callback, let actual = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
        result?(self.error("cancelled", "Browser authentication was cancelled.")); return
      }
      guard actual.scheme == route.scheme, actual.host == route.host, actual.path == route.path else {
        result?(self.error("failed", "The browser returned an unexpected callback.")); return
      }
      result?(callback.absoluteString)
    }}
    session.prefersEphemeralWebBrowserSession = args["ephemeral"] as? Bool ?? false
    session.presentationContextProvider = self; browser = session
    if !session.start() { browser = nil; browserID = nil; browserReply = nil; browserWindow = nil; reply(error("failed", "The OS could not start browser authentication.")) }
  }

  public func handleWillTerminate(_ notification: Notification) { dispose() }
  public func dispose() {
    guard !disposed else { return }
    disposed = true; sink?(FlutterEndOfEventStream); sink = nil
    displayPreferences.dispose()
    for material in windowMaterials.values {
      if let window = material.window { material.restore(in: window) }
    }
    windowMaterials.removeAll()
    storage.dispose()
    spellDocument?.close(); spellDocument = nil
    #if DEBUG
    heldResponse = nil; holdNextResponse = false
    #endif
    for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll()
    cancelBrowser(); credentialsFactory?.dispose(); mediaFactory?.dispose(); videoTextures?.dispose(); dropGate.bind(nil); files.dispose(); container?.receiveFiles = nil; container?.acceptsFiles = nil
    if let window = window { contentHost?.restore(in: window) }
    contentHost = nil
    container = nil
    if center.delegate === self { center.delegate = nil }
    if Self.notificationOwner === self { Self.notificationOwner = nil }
    windowRegistry.removeAll()
    let outstanding = Array(callbacks.values); callbacks.removeAll(); callbackWindows.removeAll()
    for reply in outstanding { reply(error("cancelled", "Desktop engine detached.")) }
  }
  deinit {
    storage.dispose()
    for observer in observers { NotificationCenter.default.removeObserver(observer) }
    browser?.cancel()
    credentialsFactory?.dispose()
    mediaFactory?.dispose()
    videoTextures?.dispose()
  }
}
