import Cocoa
import AVFoundation
import AVKit
import UniformTypeIdentifiers

/// A bounded, memory-only media source. Every resource request must name this
/// exact asset; external container references are forbidden by AVURLAsset too.
final class DesktopMediaSource: NSObject, AVAssetResourceLoaderDelegate {
  static let maximumBytes = 16 * 1024 * 1024
  static let mimeTypes: Set<String> = [
    "audio/mpeg", "audio/mp4", "audio/x-m4a", "audio/aac", "audio/wav",
    "audio/x-wav", "audio/flac", "audio/x-flac", "video/mp4", "video/quicktime",
  ]
  let url: URL
  let type: String
  private(set) var bytes: Data
  private(set) var disposed = false

  init?(bytes: Data, mime: String) {
    let mime = mime.split(separator: ";", maxSplits: 1).first.map(String.init)?
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    guard !bytes.isEmpty, bytes.count <= Self.maximumBytes, Self.mimeTypes.contains(mime),
      let type = UTType(mimeType: mime) else { return nil }
    url = URL(string: "desktop-media://memory/\(UUID().uuidString)")!
      .appendingPathExtension(type.preferredFilenameExtension ?? "media")
    self.bytes = bytes
    self.type = type.identifier
    super.init()
  }

  func asset() -> AVURLAsset {
    let asset = AVURLAsset(url: url, options: [
      AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue,
      AVURLAssetShouldSupportAliasDataReferencesKey: false,
    ])
    asset.resourceLoader.setDelegate(self, queue: .main)
    return asset
  }

  /// Bounds-check before converting offsets to Int or adding lengths.
  func slice(offset: Int64, length: Int, toEnd: Bool) -> Data? {
    guard !disposed, offset >= 0, offset <= Int64(bytes.count), length >= 0 else { return nil }
    let start = Int(offset)
    let count = toEnd ? bytes.count - start : min(length, bytes.count - start)
    return bytes.subdata(in: start..<(start + count))
  }

  func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
    shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
    guard !disposed, request.request.url == url else {
      request.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorNoPermissionsToReadFile))
      return true
    }
    if let information = request.contentInformationRequest {
      information.contentType = type
      information.contentLength = Int64(bytes.count)
      information.isByteRangeAccessSupported = true
      if #available(macOS 13.0, *) { information.isEntireLengthAvailableOnDemand = true }
    }
    if let data = request.dataRequest {
      let offset = max(data.currentOffset, data.requestedOffset)
      guard let value = slice(offset: offset, length: data.requestedLength,
        toEnd: data.requestsAllDataToEndOfResource) else {
        request.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorBadServerResponse))
        return true
      }
      data.respond(with: value)
    }
    request.finishLoading()
    return true
  }

  func dispose() {
    disposed = true
    bytes = Data()
  }
}

final class DesktopMediaView: AVPlayerView {
  private var source: DesktopMediaSource?
  private var statusObserver: NSKeyValueObservation?
  private var closeObserver: NSObjectProtocol?
  private weak var observedWindow: NSWindow?
  private(set) var disposed = false
  var onError: (() -> Void)?
  var onDispose: (() -> Void)?
  var transport: AnyObject?

  init() {
    super.init(frame: .zero)
    controlsStyle = .inline
    showsFullScreenToggleButton = false
    allowsPictureInPicturePlayback = false
    videoGravity = .resizeAspect
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  func load(bytes: Data, mime: String) -> Bool {
    guard !disposed, source == nil, let source = DesktopMediaSource(bytes: bytes, mime: mime) else { return false }
    self.source = source
    let item = AVPlayerItem(asset: source.asset())
    statusObserver = item.observe(\.status, options: [.new]) { [weak self] item, _ in
      if item.status == .failed {
        DispatchQueue.main.async { [weak self] in
          guard let self = self, !self.disposed else { return }
          self.player?.pause()
          self.onError?()
        }
      }
    }
    player = AVPlayer(playerItem: item)
    player?.automaticallyWaitsToMinimizeStalling = false
    // Loading is explicit; native Play remains an independent user action.
    return true
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    guard let window = window else { player?.pause(); return }
    guard !disposed, window !== observedWindow else { return }
    if let closeObserver = closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    observedWindow = window
    closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification,
      object: window, queue: .main) { [weak self] _ in self?.dispose() }
  }

  func dispose() {
    guard !disposed else { return }
    disposed = true
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    statusObserver = nil
    source?.dispose()
    source = nil
    if let closeObserver = closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    closeObserver = nil
    onError = nil
    onDispose?()
    onDispose = nil
  }

  deinit { dispose() }
}
