import Cocoa
import AVFoundation
import CoreVideo

private func wave() -> Data {
  var data = Data()
  func text(_ value: String) { data.append(contentsOf: value.utf8) }
  func u16(_ value: UInt16) { data.append(UInt8(value & 255)); data.append(UInt8(value >> 8)) }
  func u32(_ value: UInt32) { u16(UInt16(value & 65535)); u16(UInt16(value >> 16)) }
  let samples: UInt32 = 800
  text("RIFF"); u32(36 + samples * 2); text("WAVEfmt "); u32(16)
  u16(1); u16(1); u32(8000); u32(16000); u16(2); u16(16)
  text("data"); u32(samples * 2)
  data.append(Data(repeating: 0, count: Int(samples * 2)))
  return data
}

private func video() async throws -> Data {
  // Public synthetic fixture only. Production playback never writes bytes out.
  let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
  defer { try? FileManager.default.removeItem(at: url) }
  let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
  let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
    AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
  ])
  let adapter = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input,
    sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
      kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64])
  writer.add(input)
  precondition(writer.startWriting())
  writer.startSession(atSourceTime: .zero)
  var buffer: CVPixelBuffer?
  precondition(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
  let frame = buffer!
  CVPixelBufferLockBaseAddress(frame, [])
  memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
  CVPixelBufferUnlockBaseAddress(frame, [])
  for index in 0..<3 {
    let deadline = Date().addingTimeInterval(5)
    while !input.isReadyForMoreMediaData && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
    precondition(adapter.append(frame, withPresentationTime: CMTime(value: Int64(index), timescale: 2)))
  }
  input.markAsFinished()
  await writer.finishWriting()
  precondition(writer.status == .completed)
  return try Data(contentsOf: url)
}

@main struct DesktopMediaTests {
  static func main() {
    let application = NSApplication.shared
    application.setActivationPolicy(.prohibited)
    Task { @MainActor in
      await checks()
      exit(0)
    }
    application.run()
  }

  @MainActor static func checks() async {
    let bytes = wave()
    precondition(DesktopMediaSource(bytes: Data(), mime: "audio/wav") == nil)
    precondition(DesktopMediaSource(bytes: bytes, mime: "application/vnd.apple.mpegurl") == nil)
    precondition(DesktopMediaSource(bytes: Data(repeating: 0, count: DesktopMediaSource.maximumBytes + 1), mime: "audio/wav") == nil)
    let source = DesktopMediaSource(bytes: bytes, mime: "audio/wav")!
    precondition(source.slice(offset: -1, length: 1, toEnd: false) == nil)
    precondition(source.slice(offset: Int64.max, length: 1, toEnd: false) == nil)
    precondition(source.slice(offset: 0, length: -1, toEnd: false) == nil)
    precondition(source.slice(offset: 1, length: 2, toEnd: false) == bytes.subdata(in: 1..<3))
    precondition(source.slice(offset: 0, length: Int.max, toEnd: false) == bytes)
    precondition(source.slice(offset: Int64(bytes.count), length: 10, toEnd: false) == Data())
    precondition(source.slice(offset: 4, length: 0, toEnd: true) == bytes.dropFirst(4))

    let view = DesktopMediaView()
    let window = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 320, height: 100),
      styleMask: [.titled], backing: .buffered, defer: true)
    window.contentView = view
    precondition(view.load(bytes: bytes, mime: "audio/wav"))
    precondition(!view.load(bytes: bytes, mime: "audio/wav"), "An active source cannot be silently replaced")
    guard let item = view.player?.currentItem else { preconditionFailure("Expected player item") }
    precondition(item.asset.referenceRestrictions == .forbidAll)
    let playable = try! await item.asset.load(.isPlayable)
    view.player?.isMuted = true
    precondition(view.player?.rate == 0, "Opening a player must not start audio")
    view.player?.play()
    let deadline = Date().addingTimeInterval(10)
    while item.status == .unknown && Date() < deadline {
      try! await Task.sleep(nanoseconds: 10_000_000)
    }
    precondition(playable == true, "Memory-only WAV must become playable: \(String(describing: item.error))")
    precondition(item.status == .readyToPlay, "Player item did not become ready: \(String(describing: item.error)); player \(String(describing: view.player?.status)) error \(String(describing: view.player?.error)); waiting \(String(describing: view.player?.reasonForWaitingToPlay))")
    view.player?.pause()
    var disposed = 0
    view.onDispose = { disposed += 1 }
    view.dispose(); view.dispose()
    precondition(view.disposed && view.player == nil && disposed == 1)
    precondition(!view.load(bytes: bytes, mime: "audio/wav"))
    source.dispose()
    precondition(source.bytes.isEmpty && source.slice(offset: 0, length: 0, toEnd: true) == nil)
    let videoView = DesktopMediaView()
    window.contentView = videoView
    let videoBytes = try! await video()
    precondition(videoView.load(bytes: videoBytes, mime: "video/mp4"))
    let videoItem = videoView.player!.currentItem!
    let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
      kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ])
    videoItem.add(output)
    videoView.player?.isMuted = true
    videoView.player?.play()
    let videoDeadline = Date().addingTimeInterval(10)
    while videoItem.status == .unknown && Date() < videoDeadline { try! await Task.sleep(nanoseconds: 10_000_000) }
    precondition(videoItem.status == .readyToPlay, "Memory-only video must become ready")
    var renderedFrame: CVPixelBuffer?
    while renderedFrame == nil && Date() < videoDeadline {
      renderedFrame = output.copyPixelBuffer(forItemTime: videoItem.currentTime(), itemTimeForDisplay: nil)
      try! await Task.sleep(nanoseconds: 10_000_000)
    }
    precondition(renderedFrame != nil, "The player must produce a decoded video frame")
    precondition(CVPixelBufferGetWidth(renderedFrame!) == 64 && CVPixelBufferGetHeight(renderedFrame!) == 64)
    videoView.removeFromSuperview()
    precondition(!videoView.disposed && videoView.player?.rate == 0)
    window.contentView = videoView
    precondition(videoView.player?.currentItem === videoItem, "Reattaching must retain the media")
    NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
    precondition(videoView.disposed)
    videoView.dispose()
    precondition(videoView.player == nil)
    window.orderOut(nil)
    print("Native media: memory-only audio/video playback, decoded video frame, reference restrictions, bounds and teardown passed")
  }
}
