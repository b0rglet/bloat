import Darwin
import Flutter
import Foundation
import PhotosUI
import Testing
import UIKit
import UserNotifications
import desktop_services

@testable import Runner

struct RunnerTests {
  @MainActor @Test func filePickerStreamsSelectedDocumentAndPhotosCanCancel() async throws {
    func root() -> UIViewController? {
      UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        .first(where: { $0.activationState == .foregroundActive })?
        .windows.first(where: { $0.isKeyWindow })?.rootViewController
    }
    for _ in 0..<50 where root() == nil { try await Task.sleep(nanoseconds: 100_000_000) }
    let host = try #require(root())
    let plugin = MobileServicesPlugin()
    func presented<T: UIViewController>(_ type: T.Type) async -> T? {
      for _ in 0..<100 {
        var view = host.presentedViewController
        while let current = view {
          if let picker = current as? T, !picker.isBeingPresented,
            picker.viewIfLoaded?.window != nil
          {
            return picker
          }
          view = current.presentedViewController
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
      }
      return nil
    }
    func invoke(
      _ method: String, _ args: [String: Any]? = nil,
      choose: @MainActor () async throws -> Void = {}
    ) async throws -> Any? {
      var replied = false
      var value: Any?
      plugin.handle(FlutterMethodCall(methodName: method, arguments: args)) { reply in
        #expect(!replied)
        value = reply
        replied = true
      }
      try await choose()
      for _ in 0..<100 where !replied { try await Task.sleep(nanoseconds: 50_000_000) }
      try #require(replied, "Timed out waiting for \(method)")
      return value
    }
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).appendingPathExtension("txt")
    defer { try? FileManager.default.removeItem(at: file) }
    try Data("abcdef".utf8).write(to: file)
    var previousPicker: UIDocumentPickerViewController?
    let records =
      try await invoke("files.pick") {
        let presentedPicker = await presented(UIDocumentPickerViewController.self)
        let picker = try #require(presentedPicker)
        previousPicker = picker
        plugin.documentPicker(picker, didPickDocumentsAt: [file])
        plugin.documentPickerWasCancelled(picker)
      } as? [[String: Any]]
    if let picker = host.presentedViewController {
      await withCheckedContinuation { continuation in
        picker.dismiss(animated: false) { continuation.resume() }
      }
    }
    let record = try #require(records?.first)
    let id = try #require(record["id"] as? String)
    #expect(record["name"] as? String == file.lastPathComponent)
    #expect(record["mime"] as? String == "text/plain")
    #expect(record["size"] as? Int == 6)
    let range: [String: Any] = ["id": id, "offset": 2, "length": 3]
    let read = try await invoke("files.read", range) as? FlutterStandardTypedData
    #expect(read?.data == Data("cde".utf8))
    _ = try await invoke("files.closeRead", ["id": id])
    let closed = try await invoke("files.read", range)
    #expect(closed is FlutterError)
    let cancelled =
      try await invoke("files.pickPhotos") {
        let presentedPicker = await presented(PHPickerViewController.self)
        let picker = try #require(presentedPicker)
        if let previousPicker {
          plugin.documentPickerWasCancelled(previousPicker)
          var overlap: FlutterError?
          plugin.handle(FlutterMethodCall(methodName: "files.pick", arguments: nil)) {
            overlap = $0 as? FlutterError
          }
          #expect(overlap?.code == "busy")
        }
        plugin.picker(picker, didFinishPicking: [])
      } as? [[String: Any]]
    #expect(cancelled?.isEmpty == true)
  }

  @Test func pushTapsRequireAnAccountRoomAndEvent() {
    let id = String(repeating: "a", count: 32)
    let valid: [String: String] = [
      "bloat_account": id, "room_id": "!r:example", "event_id": "$reply",
    ]
    #expect(MobilePushAlerts.target(valid) == ["account": id, "room": "!r:example", "event": "$reply"])
    #expect(MobilePushAlerts.deliveredTarget(valid, account: id, id: "request")?["id"] == "request")
    #expect(MobilePushAlerts.deliveredTarget(valid, account: String(repeating: "b", count: 32), id: "other") == nil)
    for field in valid.keys {
      var bad = valid
      bad[field] = ""
      #expect(MobilePushAlerts.target(bad) == nil)
    }
  }

  @Test func bundledMatrixFrameworkLoads() throws {
    let frameworks = try #require(Bundle.main.privateFrameworksURL)
    let library = frameworks.appendingPathComponent("bloat_core.framework/bloat_core")
    let handle = try #require(dlopen(library.path, RTLD_NOW | RTLD_LOCAL))
    defer { dlclose(handle) }
    #expect(dlsym(handle, "bloat_abi_version") != nil)
  }

  @Test func onlyReadAlertsFromTheRequestedAccountAreRemoved() {
    let account = String(repeating: "a", count: 32)
    let other = String(repeating: "b", count: 32)
    func alert(_ id: String, owner: String, event: String) -> UNNotificationRequest {
      let content = UNMutableNotificationContent()
      content.userInfo = ["bloat_account": owner, "room_id": "!room:example", "event_id": event]
      return UNNotificationRequest(identifier: id, content: content, trigger: nil)
    }
    let requests = [
      alert("read", owner: account, event: "$read"),
      alert("unread", owner: account, event: "$unread"),
      alert("foreign", owner: other, event: "$read"),
      alert("malformed", owner: account, event: ""),
    ]
    let requested: Set<String> = ["read", "foreign", "malformed", "missing"]
    let removed = requests.compactMap {
      MobilePushAlerts.readAlertID($0, account: account, identifiers: requested)
    }
    #expect(removed == ["read"])
  }
}
