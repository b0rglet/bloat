import CoreVideo
import Foundation

/// Video frames that native code delivers as `CVPixelBuffer`s, so frames never
/// pass through Dart. The producer gets the address of a sink block: 40 bytes,
/// 8-byte aligned, holding a `UInt64` version (1), a context, and the C
/// functions `retain(context)`, `release(context)` and
/// `push(context, CVPixelBufferRef)`. `push` borrows the buffer for the call
/// and may come from any thread. The frames keep the latest buffer until the
/// next arrives or they close; a producer's reference keeps the frames (and
/// the block) alive until it releases them.
final class DesktopVideoFrames {
  private typealias Retain = @convention(c) (UnsafeMutableRawPointer?) -> Void
  private typealias Push = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void

  private static let retain: Retain = { context in
    guard let context else { return }
    _ = Unmanaged<DesktopVideoFrames>.fromOpaque(context).retain()
  }
  private static let release: Retain = { context in
    guard let context else { return }
    Unmanaged<DesktopVideoFrames>.fromOpaque(context).release()
  }
  private static let push: Push = { context, buffer in
    guard let context, let buffer else { return }
    let frames = Unmanaged<DesktopVideoFrames>.fromOpaque(context).takeUnretainedValue()
    frames.receive(Unmanaged<CVPixelBuffer>.fromOpaque(buffer).takeUnretainedValue())
  }

  /// Runs on the main queue after new frames arrive, at most once for the
  /// frames that arrived since it last ran.
  var onFrame: (() -> Void)?

  /// The sink block a producer reads.
  let block: UnsafeMutableRawPointer
  var address: Int { Int(bitPattern: block) }

  private let lock = NSLock()
  private var latest: CVPixelBuffer?
  private var closed = false
  private var notifying = false
  private var read = false
  private var firstRead: ((Bool) -> Void)?

  init() {
    block = UnsafeMutableRawPointer.allocate(byteCount: 40, alignment: 8)
    block.storeBytes(of: UInt64(1), toByteOffset: 0, as: UInt64.self)
    block.storeBytes(of: Unmanaged.passUnretained(self).toOpaque(), toByteOffset: 8, as: UnsafeMutableRawPointer.self)
    block.storeBytes(of: unsafeBitCast(Self.retain, to: UnsafeRawPointer.self), toByteOffset: 16, as: UnsafeRawPointer.self)
    block.storeBytes(of: unsafeBitCast(Self.release, to: UnsafeRawPointer.self), toByteOffset: 24, as: UnsafeRawPointer.self)
    block.storeBytes(of: unsafeBitCast(Self.push, to: UnsafeRawPointer.self), toByteOffset: 32, as: UnsafeRawPointer.self)
  }

  deinit { block.deallocate() }

  /// The latest frame, retained for the caller; none before the first or
  /// after closing.
  func copyLatest() -> Unmanaged<CVPixelBuffer>? {
    lock.lock(); defer { lock.unlock() }
    guard let latest else { return nil }
    if !read {
      read = true
      if let reply = firstRead {
        firstRead = nil
        DispatchQueue.main.async { reply(true) }
      }
    }
    return Unmanaged.passRetained(latest)
  }

  /// One waiter per texture, registered on the main queue. A frame arriving
  /// at the sink is not enough: the renderer must have requested the buffer.
  func waitForFirstRead(_ reply: @escaping (Bool) -> Void) {
    lock.lock()
    if !closed && !read && firstRead == nil {
      firstRead = reply
      lock.unlock()
      return
    }
    let ready = read && !closed
    lock.unlock()
    reply(ready)
  }

  /// Drops the latest frame and ignores later ones. A producer may still
  /// push until it releases the frames.
  func close() {
    lock.lock()
    closed = true
    latest = nil
    let reply = firstRead
    firstRead = nil
    lock.unlock()
    reply?(false)
  }

  private func receive(_ buffer: CVPixelBuffer) {
    lock.lock()
    guard !closed else { lock.unlock(); return }
    latest = buffer
    let notify = !notifying
    notifying = true
    lock.unlock()
    guard notify else { return }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      self.lock.lock()
      self.notifying = false
      let closed = self.closed
      self.lock.unlock()
      if !closed { self.onFrame?() }
    }
  }
}
