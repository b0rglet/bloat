import Cocoa
import ImageIO
import UniformTypeIdentifiers

enum DesktopClipboardImage {
  static func image(width: Int, height: Int, rgba: Data) -> NSImage? {
    guard (1...8192).contains(width), (1...8192).contains(height), width * height <= 16777216,
          rgba.count == width * height * 4, let provider = CGDataProvider(data: rgba as CFData),
          let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
      return nil
    }
    return NSImage(cgImage: image, size: NSSize(width: width, height: height))
  }

  static func write(_ image: NSImage, to pasteboard: NSPasteboard) -> Bool {
    pasteboard.clearContents()
    return pasteboard.writeObjects([image])
  }

  static func png(_ data: Data, maximumBytes: Int) -> Data? {
    guard data.count <= maximumBytes,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int,
          let height = properties[kCGImagePropertyPixelHeight] as? Int,
          width > 0, height > 0, width <= 32768, height <= 32768, width * height <= 64 * 1024 * 1024 else {
      return nil
    }
    // A PNG already has its original pixels and metadata. Preview decoding is
    // bounded separately; attaching it must not silently resize or recompress it.
    if CGImageSourceGetType(source) as String? == UTType.png.identifier { return data }
    let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let image = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination), output.length <= maximumBytes else { return nil }
    return output as Data
  }
}
