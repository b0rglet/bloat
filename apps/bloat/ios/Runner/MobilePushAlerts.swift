import UserNotifications

enum MobilePushAlerts {
  static func clearDelivered(
    account: String, identifiers: Set<String>,
    completion: @escaping () -> Void
  ) {
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { alerts in
      let owned = alerts.compactMap {
        readAlertID($0.request, account: account, identifiers: identifiers)
      }
      center.removeDeliveredNotifications(withIdentifiers: owned)
      completion()
    }
  }

  static func readAlertID(
    _ request: UNNotificationRequest, account: String, identifiers: Set<String>
  ) -> String? {
    guard identifiers.contains(request.identifier),
      target(request.content.userInfo)?["account"] == account else { return nil }
    return request.identifier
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
}
