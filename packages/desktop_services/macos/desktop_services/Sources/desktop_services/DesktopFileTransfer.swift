import Cocoa

/// Security-scoped file descriptors and clipboard buffers stay native. Only
/// fixed-size chunks cross the platform channel, and no file path is exposed.
final class DesktopReadTransaction {
  let size: Int
  private let handle: FileHandle?
  private let memory: Data?
  private let url: URL?
  private let granted: Bool
  private let modified: timespec

  init(url: URL) throws {
    self.url = url; memory = nil
    granted = url.startAccessingSecurityScopedResource()
    let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
    var info = stat()
    guard descriptor >= 0, fstat(descriptor, &info) == 0,
          info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
      if descriptor >= 0 { Darwin.close(descriptor) }
      if granted { url.stopAccessingSecurityScopedResource() }
      throw CocoaError(.fileReadUnknown)
    }
    handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    size = Int(info.st_size); modified = info.st_mtimespec
  }

  init(bytes: Data) {
    memory = bytes; size = bytes.count; handle = nil; url = nil; granted = false
    modified = timespec()
  }

  func read(offset: Int, length: Int) throws -> Data {
    guard offset >= 0, offset < size, length > 0, length <= 256 * 1024,
          length <= size - offset else { throw CocoaError(.fileReadUnknown) }
    if let memory = memory { return memory.subdata(in: offset..<(offset + length)) }
    guard let handle = handle else { throw CocoaError(.fileReadUnknown) }
    var info = stat()
    guard fstat(handle.fileDescriptor, &info) == 0, info.st_size == size,
          info.st_mtimespec.tv_sec == modified.tv_sec,
          info.st_mtimespec.tv_nsec == modified.tv_nsec else { throw CocoaError(.fileReadCorruptFile) }
    var data = Data(count: length)
    let count = data.withUnsafeMutableBytes { bytes in
      pread(handle.fileDescriptor, bytes.baseAddress, length, off_t(offset))
    }
    guard count == length else { throw CocoaError(.fileReadUnknown) }
    return data
  }

  deinit {
    try? handle?.close()
    if granted { url?.stopAccessingSecurityScopedResource() }
  }
}

/// Foundation supplies a private replacement directory on the destination volume.
/// The save-panel grant covers the destination file.
final class DesktopSaveTransaction {
  let owner: ObjectIdentifier
  private let destination: URL
  private let replacementDirectory: URL
  private let stage: URL
  private let handle: FileHandle
  private let granted: Bool
  private let replacing: Bool

  init(destination: URL, owner: ObjectIdentifier) throws {
    self.destination = destination; self.owner = owner
    granted = destination.startAccessingSecurityScopedResource()
    let manager = FileManager.default
    replacing = manager.fileExists(atPath: destination.path)
    do {
      replacementDirectory = try manager.url(for: .itemReplacementDirectory,
        in: .userDomainMask, appropriateFor: destination, create: true)
      stage = replacementDirectory.appendingPathComponent("export")
      let descriptor = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
      guard descriptor >= 0 else {
        let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        try? manager.removeItem(at: replacementDirectory)
        throw error
      }
      handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    } catch {
      if granted { destination.stopAccessingSecurityScopedResource() }
      throw error
    }
  }

  func write(_ bytes: Data) throws { try handle.write(contentsOf: bytes) }

  func commit() throws {
    try handle.synchronize()
    try handle.close()
    if replacing {
      // Foundation preserves the old destination's permissions and metadata.
      _ = try FileManager.default.replaceItemAt(destination, withItemAt: stage)
    } else {
      // Do not overwrite a file which appeared after the user's dialog closed.
      try FileManager.default.moveItem(at: stage, to: destination)
    }
  }

  deinit {
    try? handle.close()
    try? FileManager.default.removeItem(at: replacementDirectory)
    if granted { destination.stopAccessingSecurityScopedResource() }
  }
}
