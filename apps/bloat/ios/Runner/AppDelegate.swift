import CoreText
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  let push = MobilePush()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = push
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let messenger = engineBridge.applicationRegistrar.messenger()
    push.bind(messenger)
    FlutterMethodChannel(name: "dev.slopbot.bloat/emoji", binaryMessenger: messenger)
      .setMethodCallHandler { call, reply in
        guard call.method == "missingBases", let bases = call.arguments as? [Int] else {
          reply(FlutterMethodNotImplemented)
          return
        }
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 24, nil)
        let characters = CTFontCopyCharacterSet(font)
        reply(bases.filter { base in
          guard let scalar = Unicode.Scalar(base) else { return true }
          return !CFCharacterSetIsLongCharacterMember(characters, scalar.value)
        })
      }
  }

  override func application(
    _ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken token: Data
  ) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: token)
    push.registered(token)
  }

  override func application(
    _ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    push.registered(nil)
  }
}

final class MobilePush: NSObject, UNUserNotificationCenterDelegate {
  private var channel: FlutterMethodChannel?
  private var token: String?
  private var registering = false
  private var failed = false
  private var pending: [String: String]?
  private var lastResponse: String?

  func bind(_ messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(
      name: "dev.slopbot.bloat/mobile_push", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, reply in
      guard let self else {
        reply(nil)
        return
      }
      switch call.method {
      case "registration": self.registration(call.arguments as? Bool == true, reply)
      case "takeAction":
        reply(self.pending)
        self.pending = nil
      case "delivered":
        guard let account = call.arguments as? String else { reply([]); return }
        UNUserNotificationCenter.current().getDeliveredNotifications { alerts in
          let targets = alerts.compactMap { alert -> [String: String]? in
            Self.deliveredTarget(alert.request.content.userInfo, account: account, id: alert.request.identifier)
          }
          DispatchQueue.main.async { reply(targets) }
        }
      case "clearDelivered":
        guard let args = call.arguments as? [String: Any], let account = args["account"] as? String,
          let requested = args["ids"] as? [String] else { reply(nil); return }
        let identifiers = Set(requested)
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { alerts in
          let owned = alerts.compactMap {
            Self.readAlertID($0.request, account: account, identifiers: identifiers)
          }
          center.removeDeliveredNotifications(withIdentifiers: owned)
          DispatchQueue.main.async { reply(nil) }
        }
      case "clear":
        guard let account = call.arguments as? String else {
          reply(nil)
          return
        }
        if self.pending?["account"] == account { self.pending = nil }
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
          let ids = notifications.filter {
            $0.request.content.userInfo["bloat_account"] as? String == account
          }.map { $0.request.identifier }
          center.removeDeliveredNotifications(withIdentifiers: ids)
          DispatchQueue.main.async { reply(nil) }
        }
      case "settings":
        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) { reply($0) }
      default: reply(FlutterMethodNotImplemented)
      }
    }
  }

  static func readAlertID(
    _ request: UNNotificationRequest, account: String, identifiers: Set<String>
  ) -> String? {
    guard identifiers.contains(request.identifier),
      target(request.content.userInfo)?["account"] == account else { return nil }
    return request.identifier
  }

  func registered(_ data: Data?) {
    registering = false
    failed = data == nil
    let next = data?.base64EncodedString()
    let changed = next != token
    token = next
    if changed || failed { channel?.invokeMethod("registrationChanged", arguments: nil) }
  }

  private func registration(_ request: Bool, _ reply: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
      if request && settings.authorizationStatus == .notDetermined {
        // Badge counts need a foreground and background owner before requesting access.
        center.requestAuthorization(options: [.alert, .sound]) { _, error in
          DispatchQueue.main.async {
            if error != nil {
              reply(
                FlutterError(
                  code: "permission", message: "Could not request notification permission.",
                  details: nil))
            } else {
              self.registration(false, reply)
            }
          }
        }
        return
      }
      DispatchQueue.main.async {
        let allowed = [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus)
        if allowed && self.token == nil && !self.registering && (!self.failed || request) {
          self.registering = true
          self.failed = false
          UIApplication.shared.registerForRemoteNotifications()
        }
        var state: [String: Any] = [
          "permission": allowed
            ? "allowed" : (settings.authorizationStatus == .denied ? "denied" : "undecided"),
          "failed": self.failed,
        ]
        if allowed, let token = self.token { state["token"] = token }
        reply(state)
      }
    }
  }

  static func target(_ info: [AnyHashable: Any]) -> [String: String]? {
    guard let account = info["bloat_account"] as? String, account.utf8.count == 32,
      account.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
      let room = info["room_id"] as? String, room.hasPrefix("!"), room.utf8.count <= 255,
      let event = info["event_id"] as? String, event.hasPrefix("$"), event.utf8.count <= 255
    else { return nil }
    return ["account": account, "room": room, "event": event]
  }

  static func deliveredTarget(_ info: [AnyHashable: Any], account: String, id: String) -> [String: String]? {
    guard var target = target(info), target["account"] == account else { return nil }
    target["id"] = id
    return target
  }

  func opened(_ response: UNNotificationResponse) {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let target = Self.target(response.notification.request.content.userInfo),
      lastResponse != response.notification.request.identifier
    else { return }
    lastResponse = response.notification.request.identifier
    pending = target
    channel?.invokeMethod("action", arguments: nil)
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completion: @escaping () -> Void
  ) {
    DispatchQueue.main.async {
      self.opened(response)
      completion()
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completion([])  // The foreground timeline and unread counters already reflect sync.
  }
}
