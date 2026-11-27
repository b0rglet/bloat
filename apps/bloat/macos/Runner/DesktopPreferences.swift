import Cocoa
import FlutterMacOS

// Bloat's persisted preferences remain app policy; OS mechanics live in the plugin.
final class DesktopPreferences {
  init(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "dev.slopbot.bloat/desktop", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      let defaults = UserDefaults.standard
      switch call.method {
      case "bundleIdentifier": result(Bundle.main.bundleIdentifier)
      case "preferences":
        let values = call.arguments as? [String: Any] ?? [:]
        for key in ["enabled", "previews", "sound", "badge", "mentionsOnly"] {
          if let value = values[key] as? Bool { defaults.set(value, forKey: "notification." + key) }
        }
        result(nil)
      case "status":
        result(["preferences":["enabled":defaults.object(forKey: "notification.enabled") as? Bool ?? true,
          "previews":defaults.bool(forKey: "notification.previews"),
          "sound":defaults.object(forKey: "notification.sound") as? Bool ?? true,
          "badge":defaults.object(forKey: "notification.badge") as? Bool ?? true,
          "mentionsOnly":defaults.bool(forKey: "notification.mentionsOnly")]])
      default: result(FlutterMethodNotImplemented)
      }
    }
  }
}
