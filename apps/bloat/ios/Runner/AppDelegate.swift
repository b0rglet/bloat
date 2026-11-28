import CoreText
import Flutter
import Security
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
    FlutterMethodChannel(name: "dev.slopbot.bloat/ios-keychain", binaryMessenger: messenger)
      .setMethodCallHandler { call, reply in
        guard call.method == "names", let service = call.arguments as? String else {
          reply(FlutterMethodNotImplemented)
          return
        }
        DispatchQueue.global(qos: .utility).async {
          let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]
          var result: CFTypeRef?
          let status = SecItemCopyMatching(query as CFDictionary, &result)
          let names = (result as? [[String: Any]])?.compactMap { $0[kSecAttrAccount as String] as? String }
          DispatchQueue.main.async {
            if status == errSecItemNotFound { reply([String]()) }
            else if status == errSecSuccess, let names { reply(names) }
            else { reply(FlutterError(code: "keychain", message: "Could not inspect saved account keys.", details: nil)) }
          }
        }
      }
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
            MobilePushAlerts.deliveredTarget(alert.request.content.userInfo, account: account, id: alert.request.identifier)
          }
          DispatchQueue.main.async { reply(targets) }
        }
      case "clearDelivered":
        guard let args = call.arguments as? [String: Any], let account = args["account"] as? String,
          let requested = args["ids"] as? [String] else { reply(nil); return }
        MobilePushAlerts.clearDelivered(account: account, identifiers: Set(requested)) {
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
      case "unregister":
        // No saved account is left to receive alerts. A withdrawn device token
        // makes the push gateway report it unregistered, so homeservers drop
        // pushers that local-only removal could not withdraw.
        UIApplication.shared.unregisterForRemoteNotifications()
        self.token = nil
        self.registering = false
        self.failed = false
        reply(nil)
      case "settings":
        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) { reply($0) }
      default: reply(FlutterMethodNotImplemented)
      }
    }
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

  func opened(_ response: UNNotificationResponse) {
    guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
      let target = MobilePushAlerts.target(response.notification.request.content.userInfo),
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
