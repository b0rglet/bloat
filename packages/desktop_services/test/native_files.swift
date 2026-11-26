import Cocoa
import ImageIO
import UniformTypeIdentifiers

@main
struct FilesTest {
  static func encodedImage(_ width: Int, _ height: Int, type: UTType) -> Data {
    let context = CGContext(data: nil, width: width, height: height,
        bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(gray: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(output, context.makeImage()!, nil)
    precondition(CGImageDestinationFinalize(output))
    return data as Data
  }

  static func main() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let pixels = Data([255, 128, 0, 255, 0, 0, 0, 0])
    precondition(DesktopClipboardImage.image(width: 3, height: 1, rgba: pixels) == nil)
    let image = DesktopClipboardImage.image(width: 2, height: 1, rgba: pixels)!
    precondition(DesktopClipboardImage.write(image, to: pasteboard))
    let pasted = NSBitmapImageRep(data: pasteboard.data(forType: .tiff)!)!
    precondition(pasted.pixelsWide == 2 && pasted.pixelsHigh == 1)
    precondition(pasted.colorAt(x: 1, y: 0)!.alphaComponent == 0)
    for (width, height) in [(3840, 2160), (6016, 3384)] {
      let input = encodedImage(width, height, type: .png)
      let output = DesktopClipboardImage.png(input, maximumBytes: 16 * 1024 * 1024)
      precondition(output == input, "Clipboard PNG must retain original encoded pixels and metadata")
    }
    let tiff = encodedImage(3840, 2160, type: .tiff)
    let output = DesktopClipboardImage.png(tiff, maximumBytes: 64 * 1024 * 1024)!
    let source = CGImageSourceCreateWithData(output as CFData, nil)!
    let dimensions = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
    precondition(dimensions[kCGImagePropertyPixelWidth] as? Int == 3840)
    precondition(dimensions[kCGImagePropertyPixelHeight] as? Int == 2160)
    precondition(DesktopClipboardImage.png(Data([1, 2, 3]), maximumBytes: 16) == nil)

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let pipe = directory.appendingPathComponent("not-a-regular-file")
    precondition(mkfifo(pipe.path, 0o600) == 0)
    do {
      _ = try DesktopReadTransaction(url: pipe)
      preconditionFailure("File picker should reject non-regular files")
    } catch { }
    try FileManager.default.removeItem(at: pipe)
    let destination = directory.appendingPathComponent("result.bin")
    let original = Data("preserved until commit".utf8)
    try original.write(to: destination)
    let owner = NSObject()
    do {
      let cancelled = try DesktopSaveTransaction(destination: destination, owner: ObjectIdentifier(owner))
      try cancelled.write(Data("incomplete".utf8))
      let visible = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      precondition(visible == [destination.lastPathComponent], "A file-only grant cannot create siblings")
      let unchanged = try Data(contentsOf: destination)
      precondition(unchanged == original)
    }
    let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
    precondition(remaining.count == 1)
    let newDestination = directory.appendingPathComponent("new.bin")
    do {
      let save = try DesktopSaveTransaction(destination: newDestination, owner: ObjectIdentifier(owner))
      try save.write(original)
      precondition(!FileManager.default.fileExists(atPath: newDestination.path))
      try save.commit()
      let saved = try Data(contentsOf: newDestination)
      precondition(saved == original)
    }
    try FileManager.default.removeItem(at: newDestination)
    do {
      let save = try DesktopSaveTransaction(destination: newDestination, owner: ObjectIdentifier(owner))
      try save.write(Data([0]))
      try original.write(to: newDestination)
      do {
        try save.commit()
        preconditionFailure("A newly appeared destination must survive")
      } catch {}
      let saved = try Data(contentsOf: newDestination)
      precondition(saved == original)
    }
    let save = try DesktopSaveTransaction(destination: destination, owner: ObjectIdentifier(owner))
    let chunk = Data(repeating: 7, count: 256 * 1024)
    for _ in 0..<80 { try save.write(chunk) }
    let unchanged = try Data(contentsOf: destination)
    precondition(unchanged == original)
    try save.commit()
    let info = try destination.resourceValues(forKeys: [.fileSizeKey])
    precondition(info.fileSize == 20 * 1024 * 1024)
    let reader = try DesktopReadTransaction(url: destination)
    precondition(reader.size == 20 * 1024 * 1024)
    for offset in stride(from: 0, to: reader.size, by: 256 * 1024) {
      let bytes = try reader.read(offset: offset, length: 256 * 1024)
      precondition(bytes.count == 256 * 1024 && bytes.allSatisfy { $0 == 7 })
    }
    do {
      _ = try reader.read(offset: 0, length: 256 * 1024 + 1)
      preconditionFailure("Oversized reads must be rejected")
    } catch {}
    try Data([1]).write(to: destination)
    do {
      _ = try reader.read(offset: 0, length: 256 * 1024)
      preconditionFailure("Changed sources must be rejected")
    } catch {}
    print("Desktop file tests passed: full-resolution clipboard, source-change protection, bounded reads, cancel cleanup, atomic streamed 20 MiB export")
  }
}
