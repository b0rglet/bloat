// UI actions are restricted to the dedicated disposable acceptance identity.
import AppKit
import ApplicationServices

let args = Array(CommandLine.arguments.dropFirst())
func output(_ value: [String: Any]) {
  FileHandle.standardOutput.write(try! JSONSerialization.data(withJSONObject: value) + Data([10]))
}
func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
  return value
}
func children(_ element: AXUIElement) -> [AXUIElement] {
  attr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
}
func descendants(_ element: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
  guard depth < 8 else { return [] }
  return [element] + children(element).prefix(100).flatMap { descendants($0, depth + 1) }
}
func press(_ element: AXUIElement) -> Bool {
  AXUIElementPerformAction(element, kAXPressAction as CFString) == .success
}
guard args.count == 2, let pid = Int32(args[1]),
  let app = NSRunningApplication(processIdentifier: pid),
  app.bundleIdentifier == "dev.slopbot.bloat.quit-acceptance" else {
  output(["error": "invalid_fixture_process"]); exit(2)
}
let root = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(root, 1)
if args[0] == "state" {
  let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
  let visible = windows.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == pid && ($0[kCGWindowLayer as String] as? Int) == 0 }
  output(["visible_windows": visible.count, "activation_policy": app.activationPolicy.rawValue,
    "frontmost": NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    "accessibility": AXIsProcessTrusted(), "post_events": CGPreflightPostEventAccess()]); exit(0)
}
guard AXIsProcessTrusted() else { output(["error": "accessibility_unavailable"]); exit(2) }
if args[0] == "keyboard" {
  guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
    CGPreflightPostEventAccess() else { output(["error": "fixture_not_frontmost"]); exit(2) }
  let down = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: true)
  let up = CGEvent(keyboardEventSource: nil, virtualKey: 12, keyDown: false)
  down?.flags = .maskCommand
  down?.post(tap: .cghidEventTap)
  up?.flags = []
  up?.post(tap: .cghidEventTap)
  output(["posted": true]); exit(0)
}
if args[0] == "menu", let bar = attr(root, kAXMenuBarAttribute) {
  let menu = bar as! AXUIElement
  if let item = descendants(menu).first(where: {
    (attr($0, kAXTitleAttribute) as? String)?.hasPrefix("Quit ") == true &&
      (attr($0, "AXMenuItemCmdChar") as? String)?.lowercased() == "q"
  }), press(item) { output(["pressed": true]); exit(0) }
}
if args[0] == "close-window", let windows = attr(root, kAXWindowsAttribute) as? [AXUIElement],
  let window = windows.first, let button = attr(window, kAXCloseButtonAttribute), press(button as! AXUIElement) {
  output(["closed": true]); exit(0)
}
if args[0] == "dock", let url = app.bundleURL,
  let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first {
  let dockRoot = AXUIElementCreateApplication(dock.processIdentifier)
  if let item = descendants(dockRoot).first(where: {
    let value = attr($0, kAXURLAttribute)
    let candidate = (value as? URL) ?? (value as? String).flatMap(URL.init(string:))
    return candidate?.standardizedFileURL.path == url.standardizedFileURL.path
  }), press(item) { output(["pressed": true]); exit(0) }
}
output(["error": "fixture_action_unavailable"]); exit(3)
