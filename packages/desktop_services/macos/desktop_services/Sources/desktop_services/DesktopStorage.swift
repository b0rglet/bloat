import Foundation
import Security
import Darwin

struct DesktopStorageFailure: Error {
  let code: String
  let message: String
  let status: OSStatus?

  init(_ code: String, _ message: String, status: OSStatus? = nil) {
    self.code = code; self.message = message; self.status = status
  }
  static func keychain(_ status: OSStatus) -> DesktopStorageFailure {
    let code: String
    switch status {
    case errSecUserCanceled: code = "cancelled"
    case errSecAuthFailed, errSecInteractionNotAllowed: code = "denied"
    case errSecNotAvailable: code = "notReady"
    default: code = "failed"
    }
    return DesktopStorageFailure(code, "Secure storage is unavailable; data was preserved.", status: status)
  }
}

/// Injectable Security calls keep failure tests on synthetic records. Production
/// always uses the OS Keychain; this is not an alternate storage backend.
struct DesktopKeychainOperations {
  var copy: ([CFString: Any]) -> (OSStatus, CFTypeRef?)
  var update: ([CFString: Any], [CFString: Any]) -> OSStatus
  var add: ([CFString: Any]) -> OSStatus
  var delete: ([CFString: Any]) -> OSStatus
  static let system = DesktopKeychainOperations(
    copy: { query in
      var value: CFTypeRef?
      return (SecItemCopyMatching(query as CFDictionary, &value), value)
    },
    update: { SecItemUpdate($0 as CFDictionary, $1 as CFDictionary) },
    add: { SecItemAdd($0 as CFDictionary, nil) },
    delete: { SecItemDelete($0 as CFDictionary) })
}

/// One opaque map per bundle/scope. A process-wide queue serializes engines;
/// an advisory lock excludes competing app instances during read/modify/write
/// and returns a retryable error when another instance is using the storage.
/// Only an empty lock file is placed on disk. All values stay in OS Keychain.
final class DesktopStorageNative {
  // Same logical record and total plaintext bounds as Windows ProtectedStore.
  static let maxEntries = 4096, maxKeyBytes = 1024
  static let maxValueBytes = 1024 * 1024, maxRecordBytes = 16 * 1024 * 1024
  private static let queue = DispatchQueue(label: "desktop_services.secure-storage", qos: .userInitiated)
  private let bundleIdentifier: String?
  private let lockRoot: URL?
  private let operations: DesktopKeychainOperations
  private let openKeychain: () throws -> SecKeychain
  private var keychain: SecKeychain?
  private let stateLock = NSLock()
  private var disposed = false

  init(bundleIdentifier: String? = Bundle.main.bundleIdentifier, lockRoot: URL? = nil,
       operations: DesktopKeychainOperations = .system,
       openKeychain: @escaping () throws -> SecKeychain = {
         var value: SecKeychain?
         let status = SecKeychainCopyDefault(&value)
         guard status == errSecSuccess, let value = value else { throw DesktopStorageFailure.keychain(status) }
         return value
       }) {
    self.bundleIdentifier = bundleIdentifier
    self.lockRoot = lockRoot ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    self.operations = operations; self.openKeychain = openKeychain
  }

  func dispose() { stateLock.lock(); disposed = true; stateLock.unlock() }
  private var active: Bool { stateLock.lock(); defer { stateLock.unlock() }; return !disposed }

  func perform(_ method: String, arguments: [String: Any],
               completion: @escaping (Result<String?, DesktopStorageFailure>) -> Void) {
    Self.queue.async { [self] in
      let result: Result<String?, DesktopStorageFailure>
      do {
        guard active else { throw DesktopStorageFailure("cancelled", "Desktop engine detached.") }
        result = .success(try execute(method, arguments: arguments))
      } catch let error as DesktopStorageFailure { result = .failure(error) }
      catch { result = .failure(DesktopStorageFailure("failed", "Secure storage operation failed; data was preserved.")) }
      DispatchQueue.main.async { [self] in
        completion(active ? result : .failure(DesktopStorageFailure("cancelled", "Desktop engine detached.")))
      }
    }
  }

  private func validKey(_ value: String) -> Bool {
    !value.isEmpty && !value.contains("\0") && value.utf8.count <= Self.maxKeyBytes
  }

  private func execute(_ method: String, arguments: [String: Any]) throws -> String? {
    guard let key = arguments["key"] as? String, validKey(key),
          arguments["scope"] == nil || arguments["scope"] is String,
          ["storage.read", "storage.write", "storage.delete"].contains(method) else {
      throw DesktopStorageFailure("invalidInput", "Invalid secure storage request.")
    }
    let scope = arguments["scope"] as? String ?? "default"
    guard validKey(scope) else { throw DesktopStorageFailure("invalidInput", "Invalid secure storage scope.") }
    let value = arguments["value"] as? String
    if method == "storage.write" {
      guard let value = value, value.utf8.count <= Self.maxValueBytes else {
        throw DesktopStorageFailure("invalidInput", "Secure storage value exceeds its supported limit.")
      }
    }
    guard let identifier = bundleIdentifier, !identifier.isEmpty,
          identifier != ".", identifier != "..",
          identifier.utf8.count <= 255,
          identifier.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-").contains($0) }),
          let root = lockRoot else {
      throw DesktopStorageFailure("notReady", "Secure storage requires an application identity.")
    }
    let directory = root.appendingPathComponent("desktop_services", isDirectory: true).appendingPathComponent(identifier, isDirectory: true)
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    catch { throw DesktopStorageFailure("notReady", "Secure storage locking is unavailable.") }
    let path = directory.appendingPathComponent("secure-storage.lock").path
    let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard descriptor >= 0 else { throw DesktopStorageFailure("notReady", "Secure storage locking is unavailable.") }
    defer { Darwin.close(descriptor) }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(), (info.st_mode & S_IFMT) == S_IFREG else {
      throw DesktopStorageFailure("notReady", "Secure storage lock is invalid.")
    }
    guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
      throw DesktopStorageFailure("notReady", "Secure storage is in use. Please retry.")
    }
    defer { flock(descriptor, LOCK_UN) }
    guard active else { throw DesktopStorageFailure("cancelled", "Desktop engine detached.") }
    if keychain == nil { keychain = try openKeychain() }
    let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword,
      kSecAttrService: identifier + ".desktop_services.secure-storage",
      kSecAttrAccount: scope, kSecMatchSearchList: [keychain!]]
    for attempt in 0...1 {
      var records = try readRecord(query)
      if method == "storage.read" { return records[key] }
      if method == "storage.delete" {
        guard records.removeValue(forKey: key) != nil else { return nil }
        if records.isEmpty {
          // Only an explicit deletion of the last logical record removes the
          // physical item. This also lets disposable fixture scopes clean up.
          let status = operations.delete(query)
          guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DesktopStorageFailure.keychain(status)
          }
          return nil
        }
      } else {
        records[key] = value!
      }
      guard records.count <= Self.maxEntries else {
        throw DesktopStorageFailure("invalidInput", "Secure storage exceeds its supported limits.")
      }
      let bytes = try JSONSerialization.data(withJSONObject: ["version": 1, "entries": records], options: [.sortedKeys])
      guard bytes.count <= Self.maxRecordBytes else {
        throw DesktopStorageFailure("invalidInput", "Secure storage exceeds its supported limits.")
      }
      // Preserve the record's original creator ACL. An update failure must never
      // become delete/re-add: denied access or a failed save leaves the old vault.
      var status = operations.update(query, [kSecValueData: bytes])
      if status == errSecItemNotFound {
        var add = query
        add.removeValue(forKey: kSecMatchSearchList)
        add[kSecUseKeychain] = keychain!
        add[kSecValueData] = bytes
        status = operations.add(add)
        // A nonparticipating creator may insert between update and add. Reload
        // and reapply the logical operation once, preserving its other records.
        if status == errSecDuplicateItem && attempt == 0 { continue }
      }
      guard status == errSecSuccess else { throw DesktopStorageFailure.keychain(status) }
      return nil
    }
    throw DesktopStorageFailure("notReady", "Secure storage changed during the operation. Please retry.")
  }

  private func readRecord(_ query: [CFString: Any]) throws -> [String: String] {
    var read = query
    read[kSecReturnData] = true; read[kSecMatchLimit] = kSecMatchLimitOne
    let (status, result) = operations.copy(read)
    if status == errSecItemNotFound { return [:] }
    guard status == errSecSuccess else { throw DesktopStorageFailure.keychain(status) }
    guard let bytes = result as? Data, bytes.count <= Self.maxRecordBytes,
          let object = try? JSONSerialization.jsonObject(with: bytes),
          let record = object as? [String: Any], record.count == 2,
          let version = record["version"] as? NSNumber,
          CFGetTypeID(version) != CFBooleanGetTypeID(), version == 1,
          let entries = record["entries"] as? [String: String], entries.count <= Self.maxEntries,
          entries.allSatisfy({ validKey($0.key) && $0.value.utf8.count <= Self.maxValueBytes }) else {
      throw DesktopStorageFailure("failed", "Secure storage could not be decoded; data was preserved.")
    }
    return entries
  }
}
