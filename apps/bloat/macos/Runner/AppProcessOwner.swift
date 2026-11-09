import Cocoa
import Darwin

/// Own the app's account storage before starting any Flutter engine. The file
/// descriptor stays open until process exit, including the fast-quit deadline;
/// no cleanup task or child process is needed to release the kernel lock.
enum AppProcessOwner {
  private static var lease: AppProcessLease?

  static func requirePrimary(supportRoot: URL? = nil,
                             identifier: String? = Bundle.main.bundleIdentifier) {
    precondition(Thread.isMainThread)
    if lease != nil { return }
    do {
      guard let identifier = identifier,
            let support = supportRoot ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                                                  in: .userDomainMask).first else {
        throw AppProcessLease.Failure.unavailable
      }
      switch try AppProcessLease.acquire(supportRoot: support, identifier: identifier) {
      case .primary(let owner):
        lease = owner
      case .secondary(let process):
        // Activation does not send an application-reopen request or cancel an
        // already requested quit. A withdrawn primary rejects activation.
        if let process = process,
           let running = NSRunningApplication(processIdentifier: process),
           running.bundleIdentifier == identifier {
          running.activate(options: [.activateAllWindows])
        }
        Darwin._exit(EXIT_SUCCESS)
      }
    } catch {
      // Account data must never be opened without exclusive process ownership.
      fputs("Bloat could not acquire exclusive access to its local storage.\n", stderr)
      Darwin._exit(EXIT_FAILURE)
    }
  }
}

final class AppProcessLease {
  enum Failure: Error { case unavailable }
  enum Acquisition {
    case primary(AppProcessLease)
    case secondary(pid_t?)
  }

  let descriptor: Int32
  private init(descriptor: Int32) { self.descriptor = descriptor }
  deinit { Darwin.close(descriptor) }

  static func acquire(supportRoot: URL, identifier: String) throws -> Acquisition {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
    guard !identifier.isEmpty, identifier != ".", identifier != "..",
          identifier.utf8.count <= 255,
          identifier.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
      throw Failure.unavailable
    }
    // Match path_provider's per-bundle Application Support directory, including
    // the sandbox's own support root. Copies of the same app share this lease.
    let directory = supportRoot.appendingPathComponent(identifier, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
    var directoryInfo = stat()
    guard lstat(directory.path, &directoryInfo) == 0,
          directoryInfo.st_uid == geteuid(),
          (directoryInfo.st_mode & S_IFMT) == S_IFDIR,
          (directoryInfo.st_mode & 0o022) == 0 else { throw Failure.unavailable }
    let path = directory.appendingPathComponent("primary-process.lock").path
    let descriptor = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
    guard descriptor >= 0 else { throw Failure.unavailable }
    var retained = false
    defer { if !retained { Darwin.close(descriptor) } }
    var info = stat()
    guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
          (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1,
          (info.st_mode & 0o077) == 0 else {
      throw Failure.unavailable
    }
    if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
      guard errno == EWOULDBLOCK else { throw Failure.unavailable }
      var bytes = [UInt8](repeating: 0, count: 32)
      let count = pread(descriptor, &bytes, bytes.count, 0)
      let process = count > 0
        ? pid_t(String(decoding: bytes.prefix(count), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        : nil
      return .secondary(process.flatMap { $0 > 0 ? $0 : nil })
    }
    // This is only a best-effort activation hint, never the authority for
    // ownership. A crash can leave a stale PID; flock decides who may start.
    let process = Array("\(getpid())\n".utf8)
    guard ftruncate(descriptor, 0) == 0,
          process.withUnsafeBytes({ pwrite(descriptor, $0.baseAddress, $0.count, 0) }) == process.count else {
      throw Failure.unavailable
    }
    retained = true
    return .primary(AppProcessLease(descriptor: descriptor))
  }
}
