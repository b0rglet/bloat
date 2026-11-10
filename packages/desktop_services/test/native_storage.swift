import Foundation
import Security
import Darwin

private struct TestFailure: Error, CustomStringConvertible { let description: String }
private func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
  if try !condition() { throw TestFailure(description: message) }
}
private func waitUntil(_ condition: () -> Bool) throws {
  let limit = Date().addingTimeInterval(10)
  while !condition() && Date() < limit {
    _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
  }
  try check(condition(), "Timed out waiting for storage completion.")
}
private func invoke(_ store: DesktopStorageNative, _ method: String, _ key: String,
                    _ value: String? = nil, scope: String = "fixture") throws -> Result<String?, DesktopStorageFailure> {
  var result: Result<String?, DesktopStorageFailure>?
  var args: [String: Any] = ["key": key, "scope": scope]
  if let value = value { args["value"] = value }
  store.perform("storage." + method, arguments: args) { outcome in
    precondition(Thread.isMainThread, "Storage completion left the main thread")
    precondition(result == nil, "Storage replied twice")
    result = outcome
  }
  try waitUntil { result != nil }
  return result!
}
private func value(_ result: Result<String?, DesktopStorageFailure>) throws -> String? { try result.get() }
private func failure(_ result: Result<String?, DesktopStorageFailure>, code: String, status: OSStatus? = nil) throws {
  guard case .failure(let error) = result else { throw TestFailure(description: "Expected storage failure") }
  try check(error.code == code, "Unexpected safe storage classification")
  if let status = status { try check(error.status == status, "Storage discarded OS status") }
}
private func encoded(_ entries: [String: String]) -> Data {
  try! JSONSerialization.data(withJSONObject: ["version": 1, "entries": entries], options: [.sortedKeys])
}

private final class FakeSecurity {
  var record: Data?
  var reads = 0, updates = 0, adds = 0, deletes = 0
  var updateFailure: OSStatus?
  var readFailure: OSStatus?, deleteFailure: OSStatus?
  var duplicateWinner: Data?
  var readEntered: DispatchSemaphore?, releaseRead: DispatchSemaphore?
  var operations: DesktopKeychainOperations {
    DesktopKeychainOperations(copy: { [self] _ in
      precondition(!Thread.isMainThread, "Keychain work blocked the main thread")
      reads += 1
      readEntered?.signal(); releaseRead?.wait()
      if let status = readFailure { return (status, nil) }
      return record.map { (errSecSuccess, $0 as CFData) } ?? (errSecItemNotFound, nil)
    }, update: { [self] _, attributes in
      precondition(!Thread.isMainThread)
      updates += 1
      if let status = updateFailure { return status }
      guard record != nil else { return errSecItemNotFound }
      record = attributes[kSecValueData] as? Data
      return errSecSuccess
    }, add: { [self] attributes in
      precondition(!Thread.isMainThread)
      adds += 1
      if let winner = duplicateWinner {
        record = winner; duplicateWinner = nil
        return errSecDuplicateItem
      }
      guard record == nil else { return errSecDuplicateItem }
      record = attributes[kSecValueData] as? Data
      return errSecSuccess
    }, delete: { [self] _ in
      precondition(!Thread.isMainThread)
      deletes += 1
      if let status = deleteFailure { return status }
      record = nil; return errSecSuccess
    })
  }
}

@main struct NativeStorageTests {
  static func main() {
    do {
      if CommandLine.arguments.count > 1 { try child(); return }
      try run()
      print("Native secure storage: atomic failure preservation, scoped maps, race merge, locks, callback lifetime and creator ACL passed.")
    } catch {
      fputs("\(error)\n", stderr); exit(1)
    }
  }

  private static func child() throws {
    let args = CommandLine.arguments
    if args[1] == "hold" {
      let descriptor = Darwin.open(args[2], O_RDWR)
      try check(descriptor >= 0 && flock(descriptor, LOCK_EX) == 0, "Could not hold fixture lock")
      defer { flock(descriptor, LOCK_UN); close(descriptor) }
      FileHandle.standardOutput.write(Data("ready\n".utf8))
      _ = try FileHandle.standardInput.read(upToCount: 1)
      return
    }
    var keychain: SecKeychain?
    try check(SecKeychainOpen(args[2], &keychain) == errSecSuccess, "Could not open fixture Keychain")
    SecKeychainSetUserInteractionAllowed(false)
    let store = DesktopStorageNative(bundleIdentifier: "dev.desktop-services.storage-test",
      lockRoot: URL(fileURLWithPath: args[3]), openKeychain: { keychain! })
    if args[1] == "write" {
      _ = try value(invoke(store, "write", "child", "synthetic child"))
    } else {
      try failure(invoke(store, "read", "owner"), code: "denied")
    }
  }

  private static func run() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("desktop-storage-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    var original: CFArray?, keychain: SecKeychain?
    try check(SecKeychainCopySearchList(&original) == errSecSuccess, "Could not retain original search list")
    let password = Data(UUID().uuidString.utf8)
    let path = root.appendingPathComponent("synthetic.keychain-db").path
    let created = password.withUnsafeBytes { SecKeychainCreate(path, UInt32($0.count), $0.baseAddress, false, nil, &keychain) }
    try check(created == errSecSuccess, "Could not create isolated fixture Keychain")
    defer { if let keychain = keychain { SecKeychainDelete(keychain) }; if let original = original { SecKeychainSetSearchList(original) } }
    try check(SecKeychainSetSearchList(original!) == errSecSuccess, "Could not restore search list")
    SecKeychainSetUserInteractionAllowed(false)
    let identifier = "dev.desktop-services.storage-test"
    func store(_ operations: DesktopKeychainOperations = .system, identifier id: String = identifier) -> DesktopStorageNative {
      DesktopStorageNative(bundleIdentifier: id, lockRoot: root, operations: operations, openKeychain: { keychain! })
    }

    let fake = FakeSecurity(), owner = store()
    let controlled = store(fake.operations)
    fake.record = encoded(["old": "synthetic old"])
    let before = fake.record
    fake.updateFailure = errSecAuthFailed
    try failure(invoke(controlled, "write", "new", "synthetic new"), code: "denied", status: errSecAuthFailed)
    try check(fake.record == before && fake.adds == 0 && fake.deletes == 0, "Denied update modified the committed record")
    fake.updateFailure = errSecNotAvailable
    // Deleting the last item is explicitly permitted; use two logical records
    // to exercise a failing map replacement for a logical deletion instead.
    fake.record = encoded(["old": "synthetic old", "keep": "synthetic keep"])
    let twoBefore = fake.record
    try failure(invoke(controlled, "delete", "old"), code: "notReady", status: errSecNotAvailable)
    try check(fake.record == twoBefore && fake.adds == 0, "Failed logical deletion changed other records")
    fake.updateFailure = nil
    fake.record = before; fake.deleteFailure = errSecAuthFailed
    try failure(invoke(controlled, "delete", "old"), code: "denied", status: errSecAuthFailed)
    try check(fake.record == before, "Denied final-item deletion removed the record")
    fake.deleteFailure = nil; fake.readFailure = errSecInteractionNotAllowed
    let deniedMutationCount = fake.updates + fake.adds + fake.deletes
    try failure(invoke(controlled, "write", "new", "synthetic"), code: "denied", status: errSecInteractionNotAllowed)
    try check(fake.record == before && fake.updates + fake.adds + fake.deletes == deniedMutationCount, "Denied read became a replacement write")
    fake.readFailure = nil
    fake.record = nil; fake.duplicateWinner = encoded(["winner": "synthetic winner"])
    _ = try value(invoke(controlled, "write", "mine", "synthetic mine"))
    try check(try value(invoke(controlled, "read", "winner")) == "synthetic winner", "Duplicate-add retry lost the winner's data")
    try check(try value(invoke(controlled, "read", "mine")) == "synthetic mine", "Duplicate-add retry lost the requested update")
    let malformed = Data("{malformed".utf8)
    fake.record = malformed
    let mutationCount = fake.updates + fake.adds + fake.deletes
    try failure(invoke(controlled, "write", "new", "synthetic"), code: "failed")
    try failure(invoke(controlled, "delete", "new"), code: "failed")
    try check(fake.record == malformed && fake.updates + fake.adds + fake.deletes == mutationCount, "Malformed storage was overwritten")
    fake.record = Data(repeating: 0, count: DesktopStorageNative.maxRecordBytes + 1)
    let oversized = fake.record
    try failure(invoke(controlled, "read", "key"), code: "failed")
    try failure(invoke(controlled, "write", "key", "synthetic"), code: "failed")
    try failure(invoke(controlled, "delete", "key"), code: "failed")
    try check(fake.record == oversized && fake.updates + fake.adds + fake.deletes == mutationCount, "Oversized storage was overwritten")
    try failure(invoke(controlled, "write", "key", String(repeating: "x", count: DesktopStorageNative.maxValueBytes + 1)), code: "invalidInput")
    try failure(invoke(controlled, "write", "", "synthetic"), code: "invalidInput")
    try failure(invoke(controlled, "write", "key", "synthetic", scope: ""), code: "invalidInput")
    for invalidIdentifier in [".", "..", "dev/test"] {
      try failure(invoke(store(fake.operations, identifier: invalidIdentifier), "read", "key"), code: "notReady")
    }
    fake.record = encoded(Dictionary(uniqueKeysWithValues: (0..<DesktopStorageNative.maxEntries).map { ("key\($0)", "synthetic") }))
    let full = fake.record
    try failure(invoke(controlled, "write", "extra", "synthetic"), code: "invalidInput")
    try check(fake.record == full, "Full storage discarded existing records")

    _ = try value(invoke(owner, "write", "owner", "synthetic owner"))
    _ = try value(invoke(owner, "write", "second", "synthetic second"))
    try check(try value(invoke(owner, "read", "owner")) == "synthetic owner", "Real Keychain replacement lost a record")
    try check(try value(invoke(owner, "read", "owner", scope: "other")) == nil, "Scopes leaked records")
    try check(try value(invoke(store(identifier: "dev.desktop-services.other"), "read", "owner")) == nil, "Bundle services leaked records")
    var completions = 0
    for index in 0..<12 {
      store().perform("storage.write", arguments: ["scope": "concurrent", "key": "key\(index)", "value": "value\(index)"]) { result in
        precondition(Thread.isMainThread)
        if case .failure = result { preconditionFailure("Concurrent storage write failed") }
        completions += 1
      }
    }
    try waitUntil { completions == 12 }
    for index in 0..<12 {
      try check(try value(invoke(owner, "read", "key\(index)", scope: "concurrent")) == "value\(index)", "Cross-instance update was lost")
    }

    let blocked = FakeSecurity(), cancelled = store(blocked.operations)
    blocked.record = encoded(["key": "synthetic"])
    blocked.readEntered = DispatchSemaphore(value: 0); blocked.releaseRead = DispatchSemaphore(value: 0)
    var cancelledReplies = 0
    cancelled.perform("storage.read", arguments: ["key": "key"]) { result in
      precondition(Thread.isMainThread)
      if case .failure(let error) = result { precondition(error.code == "cancelled") } else { preconditionFailure("Disposed storage replied success") }
      cancelledReplies += 1
    }
    try check(blocked.readEntered!.wait(timeout: .now() + 2) == .success, "Blocked worker did not start")
    cancelled.dispose()
    cancelled.perform("storage.write", arguments: ["key": "new", "value": "synthetic"]) { result in
      if case .failure(let error) = result { precondition(error.code == "cancelled") } else { preconditionFailure("Disposed storage accepted work") }
      cancelledReplies += 1
    }
    blocked.releaseRead!.signal()
    try waitUntil { cancelledReplies == 2 }
    try check(blocked.reads == 1 && blocked.updates == 0 && blocked.adds == 0, "Queued disposed work mutated storage")

    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    let lockPath = root.appendingPathComponent("desktop_services/\(identifier)/secure-storage.lock").path
    let holder = Process(), input = Pipe(), output = Pipe()
    holder.executableURL = URL(fileURLWithPath: executable); holder.arguments = ["hold", lockPath]
    holder.standardInput = input; holder.standardOutput = output
    try holder.run()
    defer { if holder.isRunning { holder.terminate(); holder.waitUntilExit() } }
    try check(try output.fileHandleForReading.read(upToCount: 6) == Data("ready\n".utf8), "Lock holder did not become ready")
    try failure(invoke(owner, "write", "blocked", "synthetic"), code: "notReady")
    input.fileHandleForWriting.write(Data([1])); holder.waitUntilExit()
    try check(holder.terminationStatus == 0, "Lock holder failed")
    let child = Process()
    child.executableURL = URL(fileURLWithPath: executable); child.arguments = ["write", path, root.path]
    try child.run(); child.waitUntilExit()
    try check(child.terminationStatus == 0, "Second app instance could not update shared storage")
    try check(try value(invoke(owner, "read", "child")) == "synthetic child", "Process-local storage cache hid a new record")
    try check(try value(invoke(owner, "read", "owner")) == "synthetic owner", "Second app instance lost the original record")
    try check(try value(invoke(owner, "read", "blocked")) == nil, "Lock conflict still changed storage")

    let unrelated = root.appendingPathComponent("unrelated-signer").path
    try FileManager.default.copyItem(atPath: executable, toPath: unrelated)
    let signer = Process()
    signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
    signer.arguments = ["--force", "--sign", "-", "--identifier", "dev.desktop-services.unrelated", unrelated]
    try signer.run(); signer.waitUntilExit()
    try check(signer.terminationStatus == 0, "Could not prepare unrelated signer fixture")
    let denied = Process()
    denied.executableURL = URL(fileURLWithPath: unrelated); denied.arguments = ["denied", path, root.path]
    try denied.run(); denied.waitUntilExit()
    try check(denied.terminationStatus == 0, "Creator ACL permitted an unrelated signer")

    _ = try value(invoke(owner, "delete", "owner"))
    _ = try value(invoke(owner, "delete", "second"))
    _ = try value(invoke(owner, "delete", "child"))
    let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword,
      kSecAttrService: identifier + ".desktop_services.secure-storage", kSecAttrAccount: "fixture",
      kSecMatchSearchList: [keychain!]] as CFDictionary, nil)
    try check(status == errSecItemNotFound, "Last-record deletion left an empty fixture item")
  }
}
