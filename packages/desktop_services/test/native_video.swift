import CoreVideo
import Foundation

/// Drives a sink block the way the Rust core does: read the fields, retain,
/// push borrowed buffers from another thread, release.
@main struct NativeVideoTests {
  typealias Retain = @convention(c) (UnsafeMutableRawPointer?) -> Void
  typealias Push = @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void

  static func pixels(_ width: Int, _ height: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height,
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &buffer)
    precondition(status == kCVReturnSuccess)
    return buffer!
  }

  static func turn() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

  static func main() {
    weak var gone: DesktopVideoFrames?
    var notified = 0
    var frames: DesktopVideoFrames? = DesktopVideoFrames()
    gone = frames
    frames!.onFrame = { notified += 1 }
    let block = UnsafeRawPointer(bitPattern: frames!.address)!
    precondition(frames!.address % 8 == 0, "The block is 8-byte aligned")
    precondition(block.load(as: UInt64.self) == 1, "Version 1")
    let context = block.load(fromByteOffset: 8, as: UnsafeMutableRawPointer.self)
    let retain = unsafeBitCast(block.load(fromByteOffset: 16, as: UnsafeRawPointer.self), to: Retain.self)
    let release = unsafeBitCast(block.load(fromByteOffset: 24, as: UnsafeRawPointer.self), to: Retain.self)
    let push = unsafeBitCast(block.load(fromByteOffset: 32, as: UnsafeRawPointer.self), to: Push.self)
    // As a producer does, each buffer is alive for its push.
    let send = { (buffer: CVPixelBuffer) in
      withExtendedLifetime(buffer) { push(context, Unmanaged.passUnretained(buffer).toOpaque()) }
    }
    retain(context)
    var reads: [Bool] = []
    frames!.waitForFirstRead { reads.append($0) }
    precondition(frames!.copyLatest() == nil, "No frame before the first push")

    // Three pushes from another thread notify once, and the latest shows.
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      for size in [16, 32, 64] { send(pixels(size, size)) }
      done.signal()
    }
    done.wait()
    turn()
    precondition(notified == 1, "Frames arriving together notify once, got \(notified)")
    precondition(reads.isEmpty, "Pushing frames does not confirm a read")
    let latest = frames!.copyLatest()!.takeRetainedValue()
    turn()
    precondition(reads == [true])
    frames!.waitForFirstRead { reads.append($0) }
    precondition(reads == [true, true], "A late waiter sees an existing read")
    let empty = DesktopVideoFrames()
    empty.waitForFirstRead { reads.append($0) }
    empty.close()
    precondition(reads == [true, true, false], "Closing cancels a pending read")
    precondition(CVPixelBufferGetWidth(latest) == 64, "The latest frame is shown")
    send(pixels(8, 8))
    turn()
    precondition(notified == 2)

    // Closed frames drop their buffer and ignore later pushes, but stay
    // alive while the producer holds them.
    frames!.close()
    precondition(frames!.copyLatest() == nil)
    send(pixels(8, 8))
    turn()
    precondition(notified == 2 && frames!.copyLatest() == nil, "Closed frames ignore pushes")
    frames = nil
    precondition(gone != nil, "The producer's reference keeps the frames")
    send(pixels(8, 8))
    release(context)
    precondition(gone == nil, "Releasing the last reference frees the frames and block")
    print("Native video: sink block layout, cross-thread pushes, coalesced notifications, close and release passed")
  }
}
