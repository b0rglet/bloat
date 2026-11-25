// Bounded Accessibility actions for our disposable loopback fixtures. Secret
// values arrive on stdin and are written only to matching native web fields.
import AppKit
import ApplicationServices

func attr(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
  var value: CFTypeRef?
  guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else { return nil }
  return value
}
func elements(_ root: AXUIElement, _ depth: Int = 0) -> [AXUIElement] {
  guard depth < 16 else { return [] }
  return [root] + (attr(root, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(100).flatMap { elements($0, depth+1) }
}
func label(_ element: AXUIElement) -> String {
  var keys = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
  if attr(element, kAXRoleAttribute) as? String == kAXStaticTextRole { keys.append(kAXValueAttribute) }
  return keys.compactMap { attr(element, $0) as? String }.joined(separator: " ")
}
func press(_ element: AXUIElement) -> Bool { AXUIElementPerformAction(element, kAXPressAction as CFString) == .success }
func output(_ value: [String: Any]) {
  let data = try! JSONSerialization.data(withJSONObject: value)
  FileHandle.standardOutput.write(data + Data([10]))
}
@main
enum NativeUIDriver {
static func main() {
guard AXIsProcessTrusted(), let line = readLine(), let data = line.data(using: .utf8),
  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
  output(["error": "accessibility_or_input"]); exit(2)
}
let mode = config["mode"] as? String ?? "browser"
let browserPolicy = NativeBrowserPolicy(configured: config["origins"])
guard ["browser", "settings", "notification"].contains(mode),
  mode != "browser" || browserPolicy != nil else {
  output(["error": "invalid_browser_origins"]); exit(2)
}
AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.2)
let name = config["name"] as? String ?? "Bloat Native Acceptance"
var filled = false
var counts: [String: Int] = [:]
for app in NSWorkspace.shared.runningApplications {
  guard let id = app.bundleIdentifier else { continue }
  let root = AXUIElementCreateApplication(app.processIdentifier)
  AXUIElementSetMessagingTimeout(root, 0.3)
  if mode == "settings" {
    guard id == "com.apple.systempreferences" else { continue }
    let all = elements(root)
    guard all.contains(where: { attr($0, kAXValueAttribute) as? String == name }),
      let toggle = all.first(where: { attr($0, kAXIdentifierAttribute) as? String == "allow-notifications" }),
      let value = attr(toggle, kAXValueAttribute) as? NSNumber else { continue }
    var result: [String: Any] = ["fixture_settings": true, "enabled": value.boolValue]
    if config["close"] as? Bool == true,
      let window = all.first(where: { attr($0, kAXRoleAttribute) as? String == kAXWindowRole &&
        elements($0).contains(where: { attr($0, kAXValueAttribute) as? String == name }) }),
      let close = elements(window).first(where: { attr($0, kAXSubroleAttribute) as? String == kAXCloseButtonSubrole }) {
      result["closed"] = press(close)
    }
    output(result); exit(0)
  }
  if mode == "notification" {
    // Our fixture's own bundle ID also contains "notification". It is not
    // the OS permission UI and must not terminate this search early.
    guard id.hasPrefix("com.apple."), id.localizedCaseInsensitiveContains("notification") || id == "com.apple.controlcenter" else { continue }
    let all = elements(root)
    counts["notification_nodes", default: 0] += all.count
    guard all.contains(where: { label($0).contains(name) ||
      (attr($0, kAXValueAttribute) as? String)?.contains(name) == true }) else { continue }
    let choice = config["allow"] as? Bool == true ? "Allow" : "Don’t Allow"
    // Recent macOS versions initially expose permission requests as a compact
    // notification group. Only act within a group naming this disposable host;
    // another application's Allow/Don't Allow control is never a candidate.
    for group in all.reversed() where attr(group, kAXRoleAttribute) as? String == kAXGroupRole {
      guard label(group).contains(name) else { continue }
      if let button = elements(group).first(where: {
        attr($0, kAXRoleAttribute) as? String == kAXButtonRole &&
          [choice, choice.replacingOccurrences(of: "’", with: "'")].contains(attr($0, kAXTitleAttribute) as? String ?? attr($0, kAXDescriptionAttribute) as? String ?? "")
      }), press(button) { output(["acted": true]); exit(0) }
      var names: CFArray?
      _ = AXUIElementCopyActionNames(group, &names)
      if let action = (names as? [String] ?? []).first(where: {
        $0.hasPrefix("Name:"+choice+"\n") ||
          $0.hasPrefix("Name:"+choice.replacingOccurrences(of: "’", with: "'")+"\n")
      }), AXUIElementPerformAction(group, action as CFString) == .success {
        output(["acted": true, "custom_permission_action": true]); exit(0)
      }
    }
    output(["acted": false, "fixture_prompt_found": true,
      "roles": Dictionary(grouping: all, by: { attr($0, kAXRoleAttribute) as? String ?? "unknown" }).mapValues(\.count)]); exit(0)
    continue
  }
  // macOS can present web sign-in consent in an unfocused system window.
  if id == "com.apple.UserNotificationCenter" {
    let prompt = "“\(name)” Wants to Use “127.0.0.1” to Sign In"
    for window in attr(root, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
      let nodes = elements(window)
      guard nodes.contains(where: { node in
        attr(node, kAXRoleAttribute) as? String == kAXStaticTextRole &&
          [kAXValueAttribute, kAXDescriptionAttribute].contains { key in
            attr(node, key) as? String == prompt
          }
      }) else { continue }
      let buttons = nodes.filter {
        attr($0, kAXRoleAttribute) as? String == kAXButtonRole &&
          (attr($0, kAXTitleAttribute) as? String ?? attr($0, kAXDescriptionAttribute) as? String) == "Continue"
      }
      if buttons.count == 1 && press(buttons[0]) {
        output(["acted": true, "stage": "system_consent"]); exit(0)
      }
    }
    continue
  }
  guard id == "com.apple.Safari" || id.localizedCaseInsensitiveContains("AuthenticationServices") ||
    app.localizedName == name else { continue }
  guard let window = attr(root, kAXFocusedWindowAttribute) else { continue }
  let all = elements(window as! AXUIElement)
  // The system consent sheet names our exact host. Never accept another app's request.
  if all.contains(where: { label($0).contains(name) && label($0).localizedCaseInsensitiveContains("sign in") }),
    let button = all.first(where: { attr($0, kAXRoleAttribute) as? String == kAXButtonRole &&
      (attr($0, kAXTitleAttribute) as? String ?? attr($0, kAXDescriptionAttribute) as? String) == "Continue" }), press(button) {
    output(["acted": true, "stage": "system_consent"]); exit(0)
  }
  for area in all where attr(area, kAXRoleAttribute) as? String == "AXWebArea" {
    let urlValue = attr(area, "AXURL")
    let url = (urlValue as? URL) ?? (urlValue as? String).flatMap(URL.init(string:))
    guard let url = url, browserPolicy?.contains(url) == true else { continue }
    let web = elements(area)
    for element in web {
      let role = attr(element, kAXRoleAttribute) as? String ?? ""
      let identifier = attr(element, kAXIdentifierAttribute) as? String ?? ""
      if role == kAXTextFieldRole && (identifier == "username" || label(element).localizedCaseInsensitiveContains("username")) {
        filled = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, "alice" as CFString) == .success || filled
      }
      if role == "AXSecureTextField" || role == kAXTextFieldRole && attr(element, kAXSubroleAttribute) as? String == "AXSecureTextField",
        let password = config["password"] as? String {
        filled = AXUIElementSetAttributeValue(element, kAXValueAttribute as CFString, password as CFString) == .success || filled
      }
      counts[role, default: 0] += 1
    }
    let choices = ["Sign in", "Log in", "Continue", "Allow", "Authorize", "Approve", "Continue to Bloat"]
    if let button = web.first(where: { element in
      let role = attr(element, kAXRoleAttribute) as? String
      let title = attr(element, kAXTitleAttribute) as? String ?? attr(element, kAXDescriptionAttribute) as? String ?? ""
      return role == kAXButtonRole && choices.contains(title) || role == "AXLink" && title == "Continue"
    }), press(button) { output(["acted": true, "stage": "loopback_web", "filled": filled]); exit(0) }
  }
}
if mode == "notification", config["openCenter"] as? Bool == true, let screen = NSScreen.main {
  // A compact permission request can be retained in Notification Center after
  // its banner expires. The host requests this once, then retries its scoped
  // prompt lookup; no notification preferences or global settings are changed.
  var clock: AXUIElement?
  if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(screen.frame.width - 30), 13, &clock) == .success,
    let clock = clock, attr(clock, kAXRoleAttribute) as? String == kAXMenuBarItemRole {
    output(["acted": false, "roles": counts, "opened_center": press(clock)]); exit(0)
  }
}
output(["acted": false, "roles": counts])
}
}
