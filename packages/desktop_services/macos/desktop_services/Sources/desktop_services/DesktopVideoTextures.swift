import CoreVideo
import FlutterMacOS

/// A Flutter texture showing the frames native code pushes into its sink
/// block (see `DesktopVideoFrames`).
private final class DesktopVideoTexture: NSObject, FlutterTexture {
  let frames = DesktopVideoFrames()
  func copyPixelBuffer() -> Unmanaged<CVPixelBuffer>? { frames.copyLatest() }
}

/// The video textures of one engine, created and disposed from Dart over
/// their own channel.
final class DesktopVideoTextures {
  static let channelName = "dev.slopbot.desktop_services/video"
  private weak var registry: FlutterTextureRegistry?
  private let channel: FlutterMethodChannel
  private var textures: [Int64: DesktopVideoTexture] = [:]
  private var disposed = false

  init(registrar: FlutterPluginRegistrar) {
    registry = registrar.textures
    channel = FlutterMethodChannel(name: Self.channelName, binaryMessenger: registrar.messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, !self.disposed else {
        result(FlutterError(code: "notReady", message: "Desktop engine detached.", details: nil)); return
      }
      self.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "create":
      guard let registry else {
        result(FlutterError(code: "notReady", message: "Desktop engine detached.", details: nil)); return
      }
      let texture = DesktopVideoTexture()
      let id = registry.register(texture)
      guard id != 0 else {
        texture.frames.close()
        result(FlutterError(code: "failed", message: "Could not create a video texture.", details: nil)); return
      }
      texture.frames.onFrame = { [weak registry] in registry?.textureFrameAvailable(id) }
      textures[id] = texture
      result(["id": id, "sink": texture.frames.address])
    case "waitForFirstRead":
      guard let args = call.arguments as? [String: Any], let id = (args["id"] as? NSNumber)?.int64Value,
        let texture = textures[id] else { result(false); return }
      texture.frames.waitForFirstRead { result($0) }
    case "dispose":
      guard let args = call.arguments as? [String: Any], let id = (args["id"] as? NSNumber)?.int64Value,
        let texture = textures.removeValue(forKey: id) else {
        result(FlutterError(code: "invalidInput", message: "Unknown video texture.", details: nil)); return
      }
      texture.frames.close()
      registry?.unregisterTexture(id)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  func dispose() {
    guard !disposed else { return }
    disposed = true
    for (id, texture) in textures {
      texture.frames.close()
      registry?.unregisterTexture(id)
    }
    textures.removeAll()
    channel.setMethodCallHandler(nil)
  }
}
