// Local macOS acceptance helper. No Matrix credentials or application messages.
import AppKit
import ApplicationServices

let args = Array(CommandLine.arguments.dropFirst())
func output(_ value: [String: Any]) {
  let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
  print(String(data: data, encoding: .utf8)!)
}
func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
  return value
}
func hit(_ point: CGPoint) -> AXUIElement? {
  var element: AXUIElement?
  guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &element) == .success else { return nil }
  return element
}
func findElement(_ root: AXUIElement, depth: Int = 0, matching: (AXUIElement) -> Bool) -> AXUIElement? {
  if matching(root) { return root }
  guard depth < 20 else { return nil }
  for child in attribute(root, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
    if let found = findElement(child, depth: depth + 1, matching: matching) { return found }
  }
  return nil
}
if args.first == "--notification-authorization" || args.first == "--notification-presentation-settings" || args.first == "--notification-global-settings" {
  guard AXIsProcessTrusted() else { exit(2) }
  let globalSettings = args.first == "--notification-global-settings"
  let name = args.count >= 3 ? args[2] : "Bloat"
  let identities = ["Bloat": "dev.slopbot.bloat", "Bloat Notification Lifecycle": "dev.slopbot.bloat.notification-lifecycle",
                    "Bloat Profile Fixture": "dev.slopbot.bloat.profile-fixture"]
  guard let bundleID = identities[name] else { exit(4) }
  NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension" + (globalSettings ? "" : "?id=" + bundleID))!)
  let deadline = Date().addingTimeInterval(12)
  var toggle: AXUIElement?
  var root: AXUIElement?
  while Date() < deadline {
    if let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.systempreferences" }) {
      root = AXUIElementCreateApplication(app.processIdentifier)
      if globalSettings {
        Thread.sleep(forTimeInterval: 1)
        break
      }
      toggle = findElement(root!) { attribute($0, kAXIdentifierAttribute) as? String == "allow-notifications" }
      // A deep link can initially expose the previous app's detail pane. Wait
      // for the requested app before reading or changing its permission.
      if toggle != nil && findElement(root!, matching: {
        attribute($0, kAXValueAttribute) as? String == name
      }) != nil { break }
      if let row = findElement(root!, matching: { element in
        attribute(element, kAXRoleAttribute) as? String == kAXButtonRole &&
          (attribute(element, kAXDescriptionAttribute) as? String)?.hasPrefix(name + ",") == true
      }) {
        _ = AXUIElementPerformAction(row, kAXPressAction as CFString)
      }
    }
    Thread.sleep(forTimeInterval: 0.2)
  }
  guard let root = root else { exit(3) }
  if args.first == "--notification-presentation-settings" || globalSettings {
    var controls = [[String: Any]]()
    func inspect(_ element: AXUIElement, depth: Int = 0) {
      guard depth < 25 else { return }
      let role = attribute(element, kAXRoleAttribute) as? String ?? ""
      if [kAXCheckBoxRole, kAXPopUpButtonRole, "AXSwitch"].contains(role) {
        var control: [String: Any] = ["role": role]
        for (label, key) in [("id", kAXIdentifierAttribute), ("title", kAXTitleAttribute), ("description", kAXDescriptionAttribute)] {
          if let value = attribute(element, key) as? String { control[label] = value }
        }
        if let value = attribute(element, kAXValueAttribute) as? NSNumber { control["value"] = value }
        else if let value = attribute(element, kAXValueAttribute) as? String { control["value"] = value }
        controls.append(control)
      }
      for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] { inspect(child, depth: depth + 1) }
    }
    inspect(root)
    if let close = findElement(root, matching: { attribute($0, kAXSubroleAttribute) as? String == kAXCloseButtonSubrole }) {
      _ = AXUIElementPerformAction(close, kAXPressAction as CFString)
    }
    output(["controls": controls]); exit(0)
  }
  guard let toggle = toggle,
    findElement(root, matching: { attribute($0, kAXValueAttribute) as? String == name }) != nil,
    let original = attribute(toggle, kAXValueAttribute) as? NSNumber else { exit(3) }
  let changePermission = args.count >= 2 && args[1] != "get"
  if changePermission {
    guard ["0", "1"].contains(args[1]) else { exit(4) }
    if original.boolValue != (args[1] == "1") {
      guard AXUIElementPerformAction(toggle, kAXPressAction as CFString) == .success else { exit(5) }
    }
  }
  var actual = original.boolValue
  let updateDeadline = Date().addingTimeInterval(5)
  repeat {
    if let current = findElement(root, matching: { attribute($0, kAXIdentifierAttribute) as? String == "allow-notifications" }),
      let value = attribute(current, kAXValueAttribute) as? NSNumber { actual = value.boolValue }
    if !changePermission || actual == (args[1] == "1") { break }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < updateDeadline
  if changePermission && actual != (args[1] == "1") { exit(6) }
  if let close = findElement(root, matching: { attribute($0, kAXSubroleAttribute) as? String == kAXCloseButtonSubrole }) {
    _ = AXUIElementPerformAction(close, kAXPressAction as CFString)
  }
  output(["enabled": actual, "original": original.boolValue]); exit(0)
}
func notificationCard() -> AXUIElement? {
  let applicationName = args.count == 2 ? args[1] : "Bloat"
  guard let screen = NSScreen.main,
    let element = hit(CGPoint(x: screen.frame.width - 200, y: 75)),
    attribute(element, kAXSubroleAttribute) as? String == "AXNotificationCenterBanner",
    (attribute(element, kAXDescriptionAttribute) as? String)?.hasPrefix(applicationName + ", Bloat,") == true else { return nil }
  return element
}
// Cold activation can outlast a temporary banner. Use the real retained card
// in Notification Center when the banner has expired.
func retainedNotificationCard() -> AXUIElement? {
  let name = args.count == 2 ? args[1] : "Bloat"
  for app in NSWorkspace.shared.runningApplications where
    (app.bundleIdentifier ?? "").localizedCaseInsensitiveContains("notification") ||
    app.bundleIdentifier == "com.apple.controlcenter" {
    let root = AXUIElementCreateApplication(app.processIdentifier)
    if let card = findElement(root, matching: { element in
      guard (attribute(element, kAXDescriptionAttribute) as? String)?.hasPrefix(name + ", Bloat,") == true else { return false }
      var actions: CFArray?
      return AXUIElementCopyActionNames(element, &actions) == .success &&
        ((actions as? [String]) ?? []).contains(kAXPressAction as String)
    }) { return card }
  }
  return nil
}
func toggleNotificationCenter() -> Bool {
  guard let screen = NSScreen.main,
    let clock = hit(CGPoint(x: screen.frame.width - 30, y: 13)),
    attribute(clock, kAXRoleAttribute) as? String == kAXMenuBarItemRole else { return false }
  return AXUIElementPerformAction(clock, kAXPressAction as CFString) == .success
}
func notificationActionCard() -> AXUIElement? {
  if let banner = notificationCard() { return banner }
  if let card = retainedNotificationCard() { return card }
  guard toggleNotificationCenter() else { return nil }
  let deadline = Date().addingTimeInterval(4)
  repeat {
    if let card = retainedNotificationCard() { return card }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  _ = toggleNotificationCenter()
  return nil
}
if args.first == "--notification-visible" {
  output(["visible": notificationCard() != nil]); exit(0)
}
if args.first == "--allow-notification-prompt" {
  let fixture = "Bloat Notification Lifecycle"
  let deadline = Date().addingTimeInterval(15)
  while Date() < deadline {
    for app in NSWorkspace.shared.runningApplications where (app.bundleIdentifier ?? "").localizedCaseInsensitiveContains("notification") {
      let root = AXUIElementCreateApplication(app.processIdentifier)
      guard findElement(root, matching: { element in
        [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute].contains { key in
          (attribute(element, key) as? String)?.contains(fixture) == true
        }
      }) != nil else { continue }
      if let allow = findElement(root, matching: { element in
        attribute(element, kAXRoleAttribute) as? String == kAXButtonRole &&
          [kAXTitleAttribute, kAXDescriptionAttribute].contains { attribute(element, $0) as? String == "Allow" }
      }), AXUIElementPerformAction(allow, kAXPressAction as CFString) == .success {
        output(["allowed": true]); exit(0)
      }
    }
    Thread.sleep(forTimeInterval: 0.2)
  }
  output(["allowed": false]); exit(3)
}
if args.first == "--dnd-state" || args.first == "--set-dnd" {
  guard AXIsProcessTrusted(), let screen = NSScreen.main,
    let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.controlcenter" }) else { exit(2) }
  let root = AXUIElementCreateApplication(app.processIdentifier)
  func find(_ element: AXUIElement, _ description: String, _ depth: Int = 0) -> AXUIElement? {
    let compact = (attribute(element, kAXIdentifierAttribute) as? String)?.hasPrefix("controlcenter-focus-modes") == true
    if description == "Focus", compact { return element }
    if attribute(element, kAXDescriptionAttribute) as? String == description,
      !(description == "Do Not Disturb" && compact) { return element }
    guard depth < 10 else { return nil }
    for child in attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
      if let found = find(child, description, depth + 1) { return found }
    }
    return nil
  }
  func menu() -> AXUIElement? {
    for offset in stride(from: 40, through: 400, by: 10) {
      if let element = hit(CGPoint(x: screen.frame.width - Double(offset), y: 13)),
        ["Control Centre", "Control Center"].contains(attribute(element, kAXDescriptionAttribute) as? String ?? "") { return element }
    }
    return nil
  }
  func waitFor(_ description: String) -> AXUIElement? {
    let deadline = Date().addingTimeInterval(5)
    repeat {
      if let element = find(root, description) { return element }
      Thread.sleep(forTimeInterval: 0.1)
    } while Date() < deadline
    return nil
  }
  if find(root, "Do Not Disturb") == nil {
    if find(root, "Focus") == nil {
      guard let item = menu(), AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { exit(3) }
    }
    guard let focus = waitFor("Focus"), AXUIElementPerformAction(focus, kAXPressAction as CFString) == .success else { exit(4) }
  }
  guard let toggle = waitFor("Do Not Disturb"),
    let original = attribute(toggle, kAXValueAttribute) as? NSNumber else { exit(5) }
  if args.first == "--set-dnd", args.count == 2, let requested = Int(args[1]),
    original.boolValue != (requested != 0) {
    guard AXUIElementPerformAction(toggle, kAXPressAction as CFString) == .success else { exit(6) }
    Thread.sleep(forTimeInterval: 0.7)
  }
  var actual: NSNumber?
  let deadline = Date().addingTimeInterval(5)
  repeat {
    if let updated = find(root, "Do Not Disturb") { actual = attribute(updated, kAXValueAttribute) as? NSNumber }
    if let value = actual, args.first != "--set-dnd" || value.boolValue == (args[1] != "0") { break }
    Thread.sleep(forTimeInterval: 0.1)
  } while Date() < deadline
  guard let actual = actual else { exit(7) }
  if args.first == "--set-dnd", actual.boolValue != (args[1] != "0") { exit(8) }
  // A child Focus panel first returns to the main panel. Close that too:
  // leaving it open would cover the notification and invalidate visibility checks.
  func panelVisible() -> Bool { !(attribute(root, kAXWindowsAttribute) as? [AXUIElement] ?? []).isEmpty }
  for _ in 0..<3 {
    if !panelVisible() { break }
    guard let item = menu(), AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else { exit(9) }
    let closeDeadline = Date().addingTimeInterval(1)
    while panelVisible() && Date() < closeDeadline { Thread.sleep(forTimeInterval: 0.1) }
  }
  guard !panelVisible() else { exit(10) }
  output(["enabled": actual.boolValue, "original": original.boolValue])
  exit(0)
}
if args.first == "--capabilities" || args.first == "--request-access" {
  if args.first == "--request-access" {
    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(options)
  }
  output(["accessibility": AXIsProcessTrusted(), "postEvents": CGPreflightPostEventAccess(),
    "screenCapture": CGPreflightScreenCaptureAccess(),
    "desktopAvailable": NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.loginwindow",
    "frontmostPid": NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0,
    "screenWidth": NSScreen.main?.frame.width ?? 0, "screenHeight": NSScreen.main?.frame.height ?? 0])
  exit(0)
}
if args.first == "--minimize-fixture" {
  func fail(_ code: String, _ status: Int32 = 2, axError: AXError? = nil) -> Never {
    var value: [String: Any] = ["error": code]
    if let axError = axError { value["axError"] = axError.rawValue }
    output(value); exit(status)
  }
  guard args.count == 2, let pid = Int32(args[1]), pid > 0,
    let application = NSRunningApplication(processIdentifier: pid),
    !application.isTerminated,
    application.bundleIdentifier == "dev.slopbot.bloat.notification-lifecycle" else {
    fail("invalid_fixture_process")
  }
  guard AXIsProcessTrusted() else { fail("accessibility_unavailable") }
  let root = AXUIElementCreateApplication(pid)
  AXUIElementSetMessagingTimeout(root, 0.5)
  guard let windows = attribute(root, kAXWindowsAttribute) as? [AXUIElement] else {
    fail("fixture_windows_unavailable", 3)
  }
  let normal = windows.filter {
    AXUIElementSetMessagingTimeout($0, 0.5)
    return attribute($0, kAXRoleAttribute) as? String == kAXWindowRole &&
      attribute($0, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole
  }
  guard normal.count == 1 else { fail("fixture_window_not_unique", 3) }
  guard !application.isTerminated,
    let current = NSRunningApplication(processIdentifier: pid),
    !current.isTerminated,
    current.bundleIdentifier == "dev.slopbot.bloat.notification-lifecycle" else {
    fail("fixture_process_exited")
  }
  // AXWindows can omit a minimized window. The fixture's DEBUG AppKit state
  // verifies minimization; this helper reports only the real OS request.
  let result = AXUIElementSetAttributeValue(normal[0], kAXMinimizedAttribute as CFString, kCFBooleanTrue)
  guard result == .success else { fail("fixture_minimize_failed", 4, axError: result) }
  output(["requested": true, "pid": pid]); exit(0)
}
if args.first == "--activate", args.count == 2, let pid = Int32(args[1]),
   let application = NSRunningApplication(processIdentifier: pid) {
  output(["activated": application.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])])
  exit(0)
}
if args.first == "--quit", args.count == 2, let pid = Int32(args[1]),
  let application = NSRunningApplication(processIdentifier: pid), ["dev.slopbot.bloat", "dev.slopbot.bloat.profile-fixture", "dev.slopbot.bloat.notification-lifecycle"].contains(application.bundleIdentifier ?? "") {
  output(["requested": application.terminate()]); exit(0)
}
if args.first == "--fixture-pids" {
  output(["pids": NSWorkspace.shared.runningApplications.filter { $0.bundleIdentifier == "dev.slopbot.bloat.notification-lifecycle" }.map(\.processIdentifier)]); exit(0)
}
if args.first == "--force-quit-fixture", args.count == 2, let pid = Int32(args[1]),
  let application = NSRunningApplication(processIdentifier: pid), application.bundleIdentifier == "dev.slopbot.bloat.notification-lifecycle" {
  output(["requested":application.forceTerminate()]); exit(0)
}
if args.first == "--press-notification" {
  // This invokes the actual Notification Center card, never an app callback.
  // The fixture clears its older cards before sending the single click target.
  guard AXIsProcessTrusted() else { exit(2) }
  guard let element = notificationActionCard() else {
    output(["error": "The fixture's private Bloat notification card is not visible in its banner or Notification Center."])
    exit(4)
  }
  let result = AXUIElementPerformAction(element, kAXPressAction as CFString)
  output(["pressed": result == .success, "result": result.rawValue])
  exit(result == .success ? 0 : 5)
}
if args.first == "--click", args.count == 3, let x = Double(args[1]), let y = Double(args[2]) {
  guard CGPreflightPostEventAccess() else { output(["error": "macOS Accessibility permission is required for mouse input."]); exit(2) }
  let point = CGPoint(x: x, y: y)
  let source = CGEventSource(stateID: .hidSystemState)
  CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
  usleep(50_000)
  let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
  down?.setIntegerValueField(.mouseEventClickState, value: 1)
  down?.setDoubleValueField(.mouseEventPressure, value: 1)
  down?.post(tap: .cghidEventTap)
  usleep(100_000)
  let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
  up?.setIntegerValueField(.mouseEventClickState, value: 1)
  up?.post(tap: .cghidEventTap)
  output(["posted": true])
  exit(0)
}
if args.first == "--key", args.count == 2, let code = UInt16(args[1]) {
  guard CGPreflightPostEventAccess() else { output(["error": "macOS Accessibility permission is required for keyboard input."]); exit(2) }
  CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)?.post(tap: .cghidEventTap)
  CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)?.post(tap: .cghidEventTap)
  output(["posted": true])
  exit(0)
}

if !args.isEmpty { output(["error": "Invalid command or target process is no longer running."]); exit(2) }

final class FocusDelegate: NSObject, NSApplicationDelegate {
  var window: NSWindow!
  func applicationDidFinishLaunching(_ notification: Notification) {
    window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 440),
      styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    window.title = "Bloat notification focus fixture"
    window.center()
    let label = NSTextField(wrappingLabelWithString: "This separate app gives Bloat a real background state during local notification tests.")
    label.font = .systemFont(ofSize: 20)
    label.frame = NSRect(x: 48, y: 150, width: 600, height: 120)
    window.contentView!.addSubview(label)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
  func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
let application = NSApplication.shared
let delegate = FocusDelegate()
application.delegate = delegate
application.setActivationPolicy(.regular)
application.run()
