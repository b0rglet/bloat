import UIKit
import UserNotifications

@main
final class FixtureApp: UIResponder, UIApplicationDelegate {}

/// This isolated simulator app shares the Runner's alert selection and removal code.
@objc(NotificationFixtureScene)
final class NotificationFixtureScene: UIResponder, UIWindowSceneDelegate, UNUserNotificationCenterDelegate {
  var window: UIWindow?
  private let owner = String(repeating: "a", count: 32)
  private let other = String(repeating: "b", count: 32)

  func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
    guard let scene = scene as? UIWindowScene else { return }
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIViewController()
    window.makeKeyAndVisible()
    self.window = window
    let center = UNUserNotificationCenter.current()
    center.delegate = self
    Task {
      do {
        guard try await center.requestAuthorization(options: [.provisional, .alert]) else {
          return report("authorization-denied")
        }
        for (id, account) in [("read", owner), ("unread", owner), ("foreign", other)] {
          let content = UNMutableNotificationContent()
          content.title = "Read receipt fixture"
          content.body = id
          content.userInfo = ["bloat_account": account, "room_id": "!room:example", "event_id": "$" + id]
          try await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
        guard await delivered(["read", "unread", "foreign"], center) else { return report("delivery-failed") }
        await withCheckedContinuation { continuation in
          MobilePushAlerts.clearDelivered(account: owner, identifiers: ["read", "foreign"]) {
            continuation.resume()
          }
        }
        report(await delivered(["unread", "foreign"], center) ? "passed" : "withdrawal-failed")
      } catch {
        report("request-failed")
      }
    }
  }

  private func delivered(_ expected: Set<String>, _ center: UNUserNotificationCenter) async -> Bool {
    for _ in 0..<50 {
      let alerts = await center.deliveredNotifications()
      if Set(alerts.map { $0.request.identifier }) == expected { return true }
      try? await Task.sleep(nanoseconds: 100_000_000)
    }
    return false
  }

  private func report(_ outcome: String) {
    let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    try? Data(outcome.utf8).write(to: dir.appendingPathComponent("result"), options: .atomic)
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completion: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completion([.list])
  }
}
