import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// rebuild.py runs this script in a temporary output directory.
let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let fm = FileManager.default
let raw = try Data(contentsOf: source.appendingPathComponent("geometry.json"))
let geometry = try JSONSerialization.jsonObject(with: raw) as! [String: Any]
let palette = geometry["palette"] as! [String: String]
let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ hex: String) -> CGColor {
    let n = UInt32(hex.dropFirst(), radix: 16)!
    return CGColor(colorSpace: srgb, components: [CGFloat((n >> 16) & 255)/255, CGFloat((n >> 8) & 255)/255, CGFloat(n & 255)/255, 1])!
}
func write(_ data: Data, _ name: String) throws {
    let url = root.appendingPathComponent(name)
    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url)
}
func json(_ object: Any, _ name: String) throws {
    try write(JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), name)
}
func path(_ text: String) -> CGPath {
    let t = text.split(separator: " ").map(String.init)
    var i = 0
    let p = CGMutablePath()
    func number() -> CGFloat { defer { i += 1 }; return CGFloat(Double(t[i])!) }
    while i < t.count {
        let cmd = t[i]; i += 1
        switch cmd {
        case "M": p.move(to: CGPoint(x: number(), y: number()))
        case "L": p.addLine(to: CGPoint(x: number(), y: number()))
        case "C":
            let a = CGPoint(x: number(), y: number()), b = CGPoint(x: number(), y: number()), c = CGPoint(x: number(), y: number())
            p.addCurve(to: c, control1: a, control2: b)
        case "Z": p.closeSubpath()
        default: fatalError("Unsupported vector command: \(cmd)")
        }
    }
    return p
}
let primary = geometry["primary"] as! [String: String]
let small = geometry["small"] as! [String: String]
func bird(_ c: CGContext, x: CGFloat, y: CGFloat, scale: CGFloat, fill: CGColor, optical: Bool = false) {
    c.saveGState(); c.translateBy(x: x, y: y); c.scaleBy(x: scale, y: scale)
    c.setFillColor(fill)
    for name in ["body", "wing"] {
        c.addPath(path((optical ? small : primary)[name]!)); c.fillPath()
    }
    c.restoreGState()
}
func raster(_ w: Int, _ h: Int, opaque: Bool = false, draw: (CGContext) -> Void) -> CGImage {
    let alpha = opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast
    guard let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb, bitmapInfo: alpha.rawValue) else { fatalError("Cannot allocate raster") }
    c.translateBy(x: 0, y: CGFloat(h)); c.scaleBy(x: 1, y: -1)
    c.setAllowsAntialiasing(true); c.setShouldAntialias(true)
    draw(c)
    return c.makeImage()!
}
func png(_ image: CGImage, _ name: String) throws {
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGXPixelsPerMeter: 2835, kCGImagePropertyPNGYPixelsPerMeter: 2835]] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("PNG encoding failed: \(name)") }
    try write(data as Data, name)
}
func svg(_ paths: [String: String], size: Int, fill: String, transform: String = "", background: String = "", part: String? = nil) -> Data {
    let body = ["body", "wing"].filter { part == nil || $0 == part }.map { "<path id=\"\($0)\" d=\"\(paths[$0]!)\"/>" }.joined()
    return """
    <svg xmlns="http://www.w3.org/2000/svg" width="\(size)" height="\(size)" viewBox="0 0 \(size) \(size)"><title>Sotto right-facing paper songbird</title>\(background)<g fill="\(fill)" transform="\(transform)">\(body)</g></svg>
    """.data(using: .utf8)!
}

let design = "exports/design/icon"
let markTransform = "translate(170 190) scale(2.15)"
for (name, hex) in [("terracotta", palette["brand"]!), ("black", "#000000"), ("white", "#FFFFFF")] {
    try write(svg(primary, size: 320, fill: hex), "\(design)/masters/songbird-\(name).svg")
}
try write(svg(small, size: 320, fill: "#000000"), "\(design)/masters/songbird-optical-small.svg")
for part in ["body", "wing"] {
    let order = part == "body" ? "01" : "02"
    try write(svg(primary, size: 1024, fill: palette["brand"]!, transform: markTransform, part: part), "\(design)/composer-layers/\(order)-\(part).svg")
}
let combined = svg(primary, size: 1024, fill: palette["brand"]!, transform: markTransform)
try write(combined, "\(design)/composer-layers/01-songbird-combined.svg")
try write(Data(contentsOf: source.appendingPathComponent("composer.json")), "\(design)/Sotto.icon/icon.json")
try write(combined, "\(design)/Sotto.icon/Assets/01-songbird-combined.svg")

// Current-system sources are full bleed and unmasked; classic .icns has its own inset tile.
func appIcon(_ n: Int, foreground: String, background: String, classic: Bool = false) -> CGImage {
    raster(n, n, opaque: !classic) { c in
        c.scaleBy(x: CGFloat(n)/1024, y: CGFloat(n)/1024)
        c.setFillColor(color(background))
        if classic {
            // Intentionally no baked shadow. 80.5% tile matches the quiet classic Dock footprint.
            c.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 184, cornerHeight: 184, transform: nil)); c.fillPath()
            c.translateBy(x: 100, y: 100); c.scaleBy(x: 824/1024, y: 824/1024)
        } else { c.fill(CGRect(x: 0, y: 0, width: 1024, height: 1024)) }
        bird(c, x: 170, y: 190, scale: 2.15, fill: color(foreground), optical: n <= 64)
    }
}
let info: [String: Any] = ["author": "xcode", "version": 1]
let catalog = "exports/iOS/Assets.xcassets"
try json(["info": info], "\(catalog)/Contents.json")
var iosImages: [[String: Any]] = []
for (appearance, fg, bg) in [
    ("default", palette["brand"]!, palette["graphite"]!),
    ("dark", palette["brand"]!, palette["dark"]!),
    ("tinted", "#FFFFFF", "#000000")
] {
    let filename = "Sotto-\(appearance)-1024.png"
    try png(appIcon(1024, foreground: fg, background: bg), "\(catalog)/AppIcon.appiconset/\(filename)")
    let background = "<rect width=\"1024\" height=\"1024\" fill=\"\(bg)\"/>"
    try write(svg(primary, size: 1024, fill: fg, transform: markTransform, background: background),
              "\(design)/masters/app-\(appearance)-unmasked.svg")
    var item: [String: Any] = ["filename": filename, "idiom": "universal", "platform": "ios", "size": "1024x1024"]
    if appearance != "default" { item["appearances"] = [["appearance": "luminosity", "value": appearance]] }
    iosImages.append(item)
}
try json(["images": iosImages, "info": info], "\(catalog)/AppIcon.appiconset/Contents.json")

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let filename = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let image = appIcon(points * scale, foreground: palette["brand"]!, background: palette["graphite"]!, classic: true)
        try png(image, "Sotto.iconset/\(filename)")
    }
}

// One centered 18×18 pt glyph. Recording feedback and state text live in the app.
let glyphBounds = path(small["body"]!).boundingBoxOfPath.union(path(small["wing"]!).boundingBoxOfPath)
let glyphScale: CGFloat = 0.055
let glyphX = 9 - glyphBounds.midX * glyphScale
let glyphY = 9 - glyphBounds.midY * glyphScale
let glyphName = "SottoGlyphTemplate"
for scale in [1, 2] {
    let image = raster(18 * scale, 18 * scale) { c in
        c.scaleBy(x: CGFloat(scale), y: CGFloat(scale))
        bird(c, x: glyphX, y: glyphY, scale: glyphScale, fill: CGColor(gray: 0, alpha: 1), optical: true)
    }
    try png(image, "exports/Resources/SottoStatus/\(glyphName)\(scale == 1 ? "" : "@2x").png")
}
let statusPaths = ["body", "wing"].map { "<path d=\"\(small[$0]!)\"/>" }.joined()
let statusSVG = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"18\" height=\"18\" viewBox=\"0 0 18 18\"><g fill=\"#000000\" transform=\"translate(\(glyphX) \(glyphY)) scale(\(glyphScale))\">\(statusPaths)</g></svg>"
try write(statusSVG.data(using: .utf8)!, "\(design)/status/svg/\(glyphName).svg")
