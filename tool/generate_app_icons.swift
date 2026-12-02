// Generates Bloat's application icons from one vector description of the
// mark. Run from the repository root on macOS:
//
//   xcrun swift tool/generate_app_icons.swift [--proof <file.png>]
//
// It rewrites the Icon Composer documents (AppIcon.icon) from which Xcode 26
// and later build the macOS and iOS icons for every supported release, the
// flat asset catalog icons that older Xcode and Flutter's checks read, the
// Windows .ico and the SVG masters in apps/bloat/branding. Linux installs the
// macOS asset catalog PNGs. The output is deterministic, so running it again
// without changes leaves Git clean. --proof also writes a sheet of the flat
// icons at their real sizes on light and dark backgrounds, for review only.

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: Palettes

struct Colour {
  let r: Double, g: Double, b: Double
  init(_ hex: UInt32) {
    r = Double((hex >> 16) & 0xff) / 255
    g = Double((hex >> 8) & 0xff) / 255
    b = Double(hex & 0xff) / 255
  }
  var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
  var svg: String {
    String(format: "#%02X%02X%02X", Int((r * 255).rounded()), Int((g * 255).rounded()), Int((b * 255).rounded()))
  }
  var iconComposer: String { String(format: "srgb:%.5f,%.5f,%.5f,1.00000", r, g, b) }
}

/// The mark has two pieces: the left piece in the accent colour and the right
/// piece, whose cut-outs draw the "B", in the ink colour.
struct Palette {
  let background: Colour
  let accent: Colour
  let ink: Colour
}

let light = Palette(background: Colour(0xF5F4F0), accent: Colour(0x7056B2), ink: Colour(0x242433))
let dark = Palette(background: Colour(0x2F1535), accent: Colour(0xCA9DEA), ink: Colour(0xF1E8F8))

// MARK: Geometry

/// Mark units: the diamond's centre is the origin, y points down and the
/// distance from the centre to each (unrounded) corner is `half`. Every
/// slanted edge is at 45 degrees and every channel between the pieces has the
/// same width.
struct Mark {
  var half = 426.0
  var outerRadius = 54.0
  var innerRadius = 8.0
  var tongueRadius = 16.0
  var channel = 64.0
  var stemLeft = -84.0
  var top = -162.0, bottom = 183.0
  var tongueTop = -18.0, tongueBottom = 28.0
  var upperApex = 151.0, lowerApex = 186.0
  var footEnd = 70.0
  /// Drops the bowls of the "B", leaving a straight channel, for renders too
  /// small to show them.
  var simple = false
  /// Visible width of the mark as a fraction of its canvas or plate.
  var fraction = 0.6435

  struct Corner { let x: Double, y: Double, radius: Double }

  var pieces: (left: [Corner], right: [Corner]) {
    let diagonal = channel * 2.0.squareRoot()
    let stemRight = stemLeft + channel
    let upperRight = stemRight - top            // x - y of the right piece's upper edge
    let upperLeft = upperRight - diagonal       // x - y of the left piece's upper edge
    let lowerRight = footEnd - bottom           // x - y of the right piece's lower edge
    let lowerLeft = lowerRight - diagonal       // x - y of the left piece's lower edge
    let upperMid = (top + tongueTop) / 2, upperRise = (tongueTop - top) / 2
    let lowerMid = (tongueBottom + bottom) / 2, lowerRise = (bottom - tongueBottom) / 2
    let r = innerRadius, R = outerRadius, h = half
    let left: [Corner] = [
      .init(x: (-h + upperLeft) / 2, y: (-h - upperLeft) / 2, radius: r),
      .init(x: stemLeft, y: stemLeft - upperLeft, radius: r),
      .init(x: stemLeft, y: stemLeft - lowerLeft, radius: r),
      .init(x: (h + lowerLeft) / 2, y: (h - lowerLeft) / 2, radius: r),
      .init(x: 0, y: h, radius: R),
      .init(x: -h, y: 0, radius: R),
    ]
    if simple {
      return (left, [
        .init(x: 0, y: -h, radius: R),
        .init(x: h, y: 0, radius: R),
        .init(x: (h + lowerRight) / 2, y: (h - lowerRight) / 2, radius: r),
        .init(x: stemRight, y: stemRight - lowerRight, radius: r),
        .init(x: stemRight, y: top, radius: r),
        .init(x: (-h + upperRight) / 2, y: (-h - upperRight) / 2, radius: r),
      ])
    }
    let right: [Corner] = [
      .init(x: 0, y: -h, radius: R),
      .init(x: h, y: 0, radius: R),
      .init(x: (h + lowerRight) / 2, y: (h - lowerRight) / 2, radius: r),
      // The foot is a 45-degree point; its radius stays small.
      .init(x: footEnd, y: bottom, radius: min(r, 8)),
      .init(x: lowerApex - lowerRise, y: bottom, radius: r),
      .init(x: lowerApex, y: lowerMid, radius: r),
      .init(x: lowerApex - lowerRise, y: tongueBottom, radius: r),
      .init(x: stemRight, y: tongueBottom, radius: tongueRadius),
      .init(x: stemRight, y: tongueTop, radius: tongueRadius),
      .init(x: upperApex - upperRise, y: tongueTop, radius: r),
      .init(x: upperApex, y: upperMid, radius: r),
      .init(x: upperApex - upperRise, y: top, radius: r),
      .init(x: stemRight, y: top, radius: r),
      .init(x: (-h + upperRight) / 2, y: (-h - upperRight) / 2, radius: r),
    ]
    return (left, right)
  }

  /// Width of the visible (rounded) diamond.
  var visibleWidth: Double { 2 * (half - outerRadius * (2.0.squareRoot() - 1)) }
}

/// Below 48 px the mark grows within its plate and its channels widen, so the
/// two pieces stay apart; below 24 px the bowls of the "B" are dropped.
func mark(forPixels size: Double) -> Mark {
  var m = Mark()
  if size < 48 {
    let t = max(0, min(1, (48 - size) / 32))  // 0 at 48 px, 1 at 16 px
    m.channel += 40 * t
    m.stemLeft -= 20 * t
    m.innerRadius += 6 * t
    m.fraction += (0.76 - m.fraction) * t
    m.simple = size < 24
  }
  return m
}

struct Point { var x: Double, y: Double }

enum Segment {
  case move(Point)
  case line(Point)
  case arc(corner: Point, end: Point, radius: Double, clockwise: Bool)
  case close
}

/// Rounds each corner of a polygon with a circular arc tangent to both edges.
func outline(_ corners: [Mark.Corner]) -> [Segment] {
  let n = corners.count
  func tangentLength(_ i: Int) -> Double {
    let p = corners[(i + n - 1) % n], c = corners[i], q = corners[(i + 1) % n]
    let ax = p.x - c.x, ay = p.y - c.y, bx = q.x - c.x, by = q.y - c.y
    let cosine = (ax * bx + ay * by) / ((ax * ax + ay * ay).squareRoot() * (bx * bx + by * by).squareRoot())
    return c.radius / tan(acos(max(-1, min(1, cosine))) / 2)
  }
  let tangents = (0..<n).map(tangentLength)
  for i in 0..<n {
    let c = corners[i], q = corners[(i + 1) % n]
    let length = ((q.x - c.x) * (q.x - c.x) + (q.y - c.y) * (q.y - c.y)).squareRoot()
    precondition(tangents[i] + tangents[(i + 1) % n] <= length + 1e-6, "corners \(i) and \(i + 1) overlap")
  }
  var segments: [Segment] = []
  for i in 0..<n {
    let p = corners[(i + n - 1) % n], c = corners[i], q = corners[(i + 1) % n]
    let ax = p.x - c.x, ay = p.y - c.y, bx = q.x - c.x, by = q.y - c.y
    let la = (ax * ax + ay * ay).squareRoot(), lb = (bx * bx + by * by).squareRoot()
    let tangent = tangents[i]
    let start = Point(x: c.x + ax / la * tangent, y: c.y + ay / la * tangent)
    let end = Point(x: c.x + bx / lb * tangent, y: c.y + by / lb * tangent)
    // With y pointing down, a positive cross product is a clockwise turn.
    let clockwise = (-ax) * by - (-ay) * bx > 0
    segments.append(i == 0 ? .move(start) : .line(start))
    segments.append(.arc(corner: Point(x: c.x, y: c.y), end: end, radius: c.radius, clockwise: clockwise))
  }
  segments.append(.close)
  return segments
}

/// Maps mark units onto a square canvas of `size` pixels.
struct Placement {
  let scale: Double, cx: Double, cy: Double
  /// The mark's visible width is this fraction of the canvas, as in the
  /// source artwork, and it sits slightly above centre.
  static func on(canvas size: Double, origin: Double = 0, mark: Mark) -> Placement {
    Placement(scale: size * mark.fraction / mark.visibleWidth,
              cx: origin + size / 2,
              cy: origin + size / 2 - size * 0.007)
  }
  func apply(_ p: Point) -> CGPoint { CGPoint(x: cx + p.x * scale, y: cy + p.y * scale) }
}

func cgPath(_ segments: [Segment], _ place: Placement) -> CGPath {
  let path = CGMutablePath()
  for s in segments {
    switch s {
    case .move(let p): path.move(to: place.apply(p))
    case .line(let p): path.addLine(to: place.apply(p))
    case .arc(let corner, let end, let radius, _):
      path.addArc(tangent1End: place.apply(corner), tangent2End: place.apply(end), radius: radius * place.scale)
    case .close: path.closeSubpath()
    }
  }
  return path
}

func svgPath(_ segments: [Segment], _ place: Placement) -> String {
  func f(_ v: Double) -> String {
    var s = String(format: "%.3f", v)
    while s.hasSuffix("0") { s.removeLast() }
    if s.hasSuffix(".") { s.removeLast() }
    return s == "-0" ? "0" : s
  }
  var out: [String] = []
  for s in segments {
    switch s {
    case .move(let p): let q = place.apply(p); out.append("M\(f(q.x)) \(f(q.y))")
    case .line(let p): let q = place.apply(p); out.append("L\(f(q.x)) \(f(q.y))")
    case .arc(_, let end, let radius, let clockwise):
      let q = place.apply(end), r = f(radius * place.scale)
      out.append("A\(r) \(r) 0 0 \(clockwise ? 1 : 0) \(f(q.x)) \(f(q.y))")
    case .close: out.append("Z")
    }
  }
  return out.joined(separator: " ")
}

// MARK: Plates

/// A superellipse, close to the continuous-curvature rounded square of macOS
/// and iOS icons. `rect` is in y-down canvas coordinates.
func plate(_ rect: CGRect, exponent: Double = 5) -> CGPath {
  let path = CGMutablePath()
  let a = rect.width / 2, b = rect.height / 2
  let steps = 1024
  for i in 0..<steps {
    let t = Double(i) / Double(steps) * 2 * Double.pi
    let c = cos(t), s = sin(t)
    let x = rect.midX + a * (c < 0 ? -1 : 1) * pow(abs(c), 2 / exponent)
    let y = rect.midY + b * (s < 0 ? -1 : 1) * pow(abs(s), 2 / exponent)
    i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
  }
  path.closeSubpath()
  return path
}

// MARK: Rendering

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func context(_ size: Int, opaque: Bool = false) -> CGContext {
  let info = opaque ? CGImageAlphaInfo.noneSkipLast.rawValue : CGImageAlphaInfo.premultipliedLast.rawValue
  let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                      space: srgb, bitmapInfo: info)!
  // Draw in y-down coordinates, like SVG.
  ctx.translateBy(x: 0, y: CGFloat(size))
  ctx.scaleBy(x: 1, y: -1)
  ctx.setShouldAntialias(true)
  ctx.interpolationQuality = .high
  return ctx
}

func drawMark(_ ctx: CGContext, _ palette: Palette, canvas: Double, origin: Double = 0, pixels: Double) {
  let m = mark(forPixels: pixels)
  let place = Placement.on(canvas: canvas, origin: origin, mark: m)
  let (left, right) = m.pieces
  ctx.addPath(cgPath(outline(left), place)); ctx.setFillColor(palette.accent.cg); ctx.fillPath()
  ctx.addPath(cgPath(outline(right), place)); ctx.setFillColor(palette.ink.cg); ctx.fillPath()
}

/// The flat iOS icon: a full-bleed opaque square; the system applies the mask.
func fullBleed(_ size: Int, _ palette: Palette) -> CGImage {
  let ctx = context(size, opaque: true)
  ctx.setFillColor(palette.background.cg)
  ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
  drawMark(ctx, palette, canvas: Double(size), pixels: Double(size))
  return ctx.makeImage()!
}

/// The flat macOS icon, which Linux installs: Apple's icon grid, a 824/1024
/// plate with a soft shadow, on a transparent canvas.
func macPlate(_ size: Int, _ palette: Palette) -> CGImage {
  let ctx = context(size)
  let s = Double(size)
  let body = s * 824 / 1024, inset = (s - body) / 2
  let rect = CGRect(x: inset, y: inset, width: body, height: body)
  ctx.saveGState()
  if size >= 64 {
    // Shadow offsets are in device space, where y points up.
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 10 / 1024), blur: s * 20 / 1024,
                  color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.3))
  }
  ctx.addPath(plate(rect)); ctx.setFillColor(palette.background.cg); ctx.fillPath()
  ctx.restoreGState()
  edge(ctx, rect, size: s)
  ctx.addPath(plate(rect)); ctx.clip()
  drawMark(ctx, palette, canvas: body, origin: inset, pixels: body)
  return ctx.makeImage()!
}

/// Windows: the plate fills the canvas apart from a small margin and has no
/// shadow, like other Windows application icons.
func windowsPlate(_ size: Int, _ palette: Palette) -> CGImage {
  let ctx = context(size)
  let s = Double(size)
  let inset = max(1, (s / 32).rounded()), body = s - 2 * inset
  let rect = CGRect(x: inset, y: inset, width: body, height: body)
  ctx.addPath(plate(rect, exponent: 4.5)); ctx.setFillColor(palette.background.cg); ctx.fillPath()
  edge(ctx, rect, size: s, exponent: 4.5)
  ctx.addPath(plate(rect, exponent: 4.5)); ctx.clip()
  drawMark(ctx, palette, canvas: body, origin: inset, pixels: body)
  return ctx.makeImage()!
}

/// A light plate needs a faint edge to stand off white windows and docks.
func edge(_ ctx: CGContext, _ rect: CGRect, size: Double, exponent: Double = 5) {
  let width = max(1, size / 256)
  ctx.saveGState()
  ctx.addPath(plate(rect.insetBy(dx: width / 2, dy: width / 2), exponent: exponent))
  ctx.setStrokeColor(CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.12))
  ctx.setLineWidth(width)
  ctx.strokePath()
  ctx.restoreGState()
}

func png(_ image: CGImage) -> Data {
  let data = NSMutableData()
  let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
  CGImageDestinationAddImage(dest, image, nil)
  precondition(CGImageDestinationFinalize(dest))
  return data as Data
}

/// An .ico whose entries are all PNG, as Windows has accepted since Vista.
func ico(_ images: [(Int, Data)]) -> Data {
  var out = Data()
  func u16(_ v: Int) { out.append(contentsOf: [UInt8(v & 0xff), UInt8((v >> 8) & 0xff)]) }
  func u32(_ v: Int) { u16(v & 0xffff); u16((v >> 16) & 0xffff) }
  u16(0); u16(1); u16(images.count)
  var offset = 6 + 16 * images.count
  for (size, data) in images {
    out.append(UInt8(size >= 256 ? 0 : size)); out.append(UInt8(size >= 256 ? 0 : size))
    out.append(0); out.append(0)
    u16(1); u16(32); u32(data.count); u32(offset)
    offset += data.count
  }
  for (_, data) in images { out.append(data) }
  return out
}

// MARK: Vector outputs

func svgDocument(_ palette: Palette?, pieces which: [String], size: Int = 1024) -> String {
  let m = Mark()
  let place = Placement.on(canvas: Double(size), mark: m)
  let (left, right) = m.pieces
  var body = ""
  if let palette { body += "  <rect width=\"\(size)\" height=\"\(size)\" fill=\"\(palette.background.svg)\"/>\n" }
  let colours = palette ?? light
  if which.contains("left") { body += "  <path fill=\"\(colours.accent.svg)\" d=\"\(svgPath(outline(left), place))\"/>\n" }
  if which.contains("right") { body += "  <path fill=\"\(colours.ink.svg)\" d=\"\(svgPath(outline(right), place))\"/>\n" }
  return """
    <svg xmlns="http://www.w3.org/2000/svg" width="\(size)" height="\(size)" viewBox="0 0 \(size) \(size)">
    \(body)</svg>

    """
}

/// Icon Composer document: the system supplies the shape, the glass and the
/// tinted and clear appearances, and derives the flat icons for releases before
/// 26 from it; Bloat supplies the light and dark colours. The layers are opaque,
/// like Apple's icons: translucent glass washes each piece into a gradient whose
/// edges fade into the plate, which reads as blur at Quick Look sizes.
func iconComposerJSON() -> Data {
  func fills(_ l: Colour, _ d: Colour) -> [[String: Any]] {
    [["value": ["solid": l.iconComposer]],
     ["appearance": "dark", "value": ["solid": d.iconComposer]]]
  }
  func layer(_ name: String, _ l: Colour, _ d: Colour) -> [String: Any] {
    ["name": name, "image-name": "\(name).svg", "glass": true, "fill-specializations": fills(l, d)]
  }
  let document: [String: Any] = [
    "fill-specializations": fills(light.background, dark.background),
    "groups": [[
      "layers": [layer("right", light.ink, dark.ink), layer("left", light.accent, dark.accent)],
      "shadow": ["kind": "neutral", "opacity": 0.5],
      "translucency": ["enabled": false, "value": 0.5],
    ]],
    "supported-platforms": ["squares": "shared"],
  ]
  var data = try! JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
  data.append(0x0a)
  return data
}

// MARK: Proof sheet

func proof(to url: URL) {
  let w = 1100, h = 1300
  let sheet = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
  sheet.translateBy(x: 0, y: CGFloat(h)); sheet.scaleBy(x: 1, y: -1)
  sheet.interpolationQuality = .none
  func put(_ img: CGImage, _ x: Double, _ y: Double, scale: Double = 1) {
    let r = CGRect(x: x, y: y, width: Double(img.width) * scale, height: Double(img.height) * scale)
    sheet.saveGState()
    sheet.translateBy(x: r.minX, y: r.maxY); sheet.scaleBy(x: 1, y: -1)
    sheet.draw(img, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
    sheet.restoreGState()
  }
  for (row, bg) in [Colour(0xFFFFFF), Colour(0x1E1E1E)].enumerated() {
    let y0 = Double(row * h / 2)
    sheet.setFillColor(bg.cg); sheet.fill(CGRect(x: 0, y: y0, width: Double(w), height: Double(h / 2)))
    // macOS and Linux sizes, then Windows sizes, at their real size.
    var x = 16.0
    for size in [16, 32, 64, 128, 256] {
      put(macPlate(size, light), x, y0 + 16); x += Double(size) + 16
    }
    x += 16
    for size in [16, 20, 24, 32, 48] {
      put(windowsPlate(size, light), x, y0 + 16); x += Double(size) + 12
    }
    // The smallest sizes enlarged to 128 px with nearest-neighbour sampling.
    var mx = 16.0
    for img in [macPlate(16, light), macPlate(32, light), windowsPlate(16, light),
                windowsPlate(20, light), windowsPlate(24, light), windowsPlate(32, light)] {
      put(img, mx, y0 + 290, scale: 128 / Double(img.width)); mx += 128 + 16
    }
    // Full-bleed light and dark icons, masked as a home screen shows them.
    var ix = 16.0
    for p in [light, dark] {
      let img = fullBleed(180, p)
      sheet.saveGState()
      sheet.addPath(plate(CGRect(x: ix, y: y0 + 440, width: 180, height: 180)))
      sheet.clip()
      put(img, ix, y0 + 440)
      sheet.restoreGState()
      ix += 196
    }
  }
  try! png(sheet.makeImage()!).write(to: url)
}

// MARK: Main

let fm = FileManager.default
guard fm.fileExists(atPath: "apps/bloat/pubspec.yaml") else {
  FileHandle.standardError.write("Run from the repository root.\n".data(using: .utf8)!)
  exit(2)
}
var arguments = Array(CommandLine.arguments.dropFirst())
var proofFile: String?
if arguments.first == "--proof", arguments.count == 2 { proofFile = arguments[1]; arguments = [] }
guard arguments.isEmpty else {
  FileHandle.standardError.write("Usage: xcrun swift tool/generate_app_icons.swift [--proof <file.png>]\n".data(using: .utf8)!)
  exit(2)
}

func write(_ data: Data, _ path: String) {
  let url = URL(fileURLWithPath: path)
  try! fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
  try! data.write(to: url)
}
func write(_ text: String, _ path: String) { write(text.data(using: .utf8)!, path) }

// SVG masters.
write(svgDocument(light, pieces: ["left", "right"]), "apps/bloat/branding/bloat-icon-light.svg")
write(svgDocument(dark, pieces: ["left", "right"]), "apps/bloat/branding/bloat-icon-dark.svg")

// macOS asset catalog (also installed on Linux).
let macIcons = "apps/bloat/macos/Runner/Assets.xcassets/AppIcon.appiconset"
for size in [16, 32, 64, 128, 256, 512, 1024] {
  write(png(macPlate(size, light)), "\(macIcons)/app_icon_\(size).png")
}

// iOS asset catalog icon, read by Flutter's archive checks.
write(png(fullBleed(1024, light)), "apps/bloat/ios/Runner/Assets.xcassets/AppIcon.appiconset/Bloat.png")

// Icon Composer documents. Xcode 26 and later build every macOS and iOS icon,
// including those for earlier releases, from these and ignore the asset
// catalog icons above.
for runner in ["apps/bloat/macos/Runner", "apps/bloat/ios/Runner"] {
  write(iconComposerJSON(), "\(runner)/AppIcon.icon/icon.json")
  write(svgDocument(nil, pieces: ["left"]), "\(runner)/AppIcon.icon/Assets/left.svg")
  write(svgDocument(nil, pieces: ["right"]), "\(runner)/AppIcon.icon/Assets/right.svg")
}

// Windows, also used by the installer.
write(ico([16, 20, 24, 32, 40, 48, 64, 96, 128, 256].map { ($0, png(windowsPlate($0, light))) }),
      "apps/bloat/windows/runner/resources/app_icon.ico")

if let proofFile { proof(to: URL(fileURLWithPath: proofFile)) }
