import AppKit
import ImageIO

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
var checks = 0
@MainActor
func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else { fatalError("ARTWORK VALIDATION FAILED: \(message)") }
    checks += 1
}
@MainActor
func load(_ relative: String, size: Int) -> CGImage {
    let url = root.appendingPathComponent(relative)
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let im = CGImageSourceCreateImageAtIndex(source, 0, nil) else { fatalError("Cannot decode \(relative)") }
    require(im.width == size && im.height == size, "expected \(size)×\(size): \(relative)")
    require(im.colorSpace?.name == CGColorSpace.sRGB, "not sRGB: \(relative)")
    return im
}
func pixels(_ im: CGImage) -> [UInt8] {
    var data = [UInt8](repeating: 0, count: im.width * im.height * 4)
    data.withUnsafeMutableBytes { raw in
        let c = CGContext(data: raw.baseAddress, width: im.width, height: im.height, bitsPerComponent: 8, bytesPerRow: im.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
        c.draw(im, in: CGRect(x: 0, y: 0, width: im.width, height: im.height))
    }
    return data
}

let catalog = "exports/iOS/Assets.xcassets/AppIcon.appiconset"
let data = try Data(contentsOf: root.appendingPathComponent("\(catalog)/Contents.json"))
let contents = try JSONSerialization.jsonObject(with: data) as! [String: Any]
let entries = contents["images"] as! [[String: Any]]
let appearances = ["default", "dark", "tinted"]
require(entries.count == appearances.count, "iOS catalog must contain all three appearances")
for appearance in appearances {
    let filename = "Sotto-\(appearance)-1024.png"
    require(entries.contains { $0["filename"] as? String == filename }, "iOS catalog missing \(filename)")
    let im = load("\(catalog)/\(filename)", size: 1024)
    require([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(im.alphaInfo), "iOS PNG must omit alpha channel")
    let p = pixels(im)
    require(stride(from: 3, to: p.count, by: 4).allSatisfy { p[$0] == 255 }, "iOS opacity")
    if appearance == "tinted" {
        let grayscale = stride(from: 0, to: p.count, by: 4).allSatisfy { (i: Int) in
            p[i] == p[i + 1] && p[i] == p[i + 2]
        }
        require(grayscale, "tinted source must be grayscale")
    }
}

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let side = points * scale
        let mac = load("Sotto.iconset/\(name)", size: side)
        let p = pixels(mac)
        require(p[3] == 0 && p[(side * (side / 2) + side / 2) * 4 + 3] == 255, "classic macOS transparent corners, opaque center: \(name)")
    }
}

let glyph = try SottoStatusArtwork.load(from: root.appendingPathComponent("exports/Resources/SottoStatus"))
require(glyph.isTemplate && glyph.size == NSSize(width: 18, height: 18), "AppKit status template")
require(glyph.representations.map(\.pixelsWide).sorted() == [18, 36], "AppKit status scales")
for scale in [1, 2] {
    let suffix = scale == 1 ? "" : "@2x"
    let im = load("exports/Resources/SottoStatus/SottoGlyphTemplate\(suffix).png", size: 18 * scale)
    let p = pixels(im)
    require(stride(from: 0, to: p.count, by: 4).allSatisfy { p[$0] == 0 && p[$0+1] == 0 && p[$0+2] == 0 }, "template RGB must be black")
    require(stride(from: 3, to: p.count, by: 4).contains { p[$0] == 255 }, "template must have solid foreground")
    var xs: [Int] = [], ys: [Int] = []
    for y in 0..<im.height {
        for x in 0..<im.width where p[(y * im.width + x) * 4 + 3] > 16 {
            xs.append(x); ys.append(y)
        }
    }
    require(!xs.isEmpty, "glyph is empty")
    require(xs.min()! > 0 && xs.max()! < im.width - 1 && ys.min()! > 0 && ys.max()! < im.height - 1, "glyph must have unclipped transparent margins")
    require(abs(xs.min()! - (im.width - 1 - xs.max()!)) <= 1, "glyph horizontal margins differ by more than one raster pixel")
    require(abs(ys.min()! - (im.height - 1 - ys.max()!)) <= 1, "glyph vertical margins differ by more than one raster pixel")
}

let icns = try Data(contentsOf: root.appendingPathComponent("exports/Resources/Sotto.icns"))
require(String(data: icns.prefix(4), encoding: .ascii) == "icns", "ICNS header")
require(NSImage(data: icns) != nil, "AppKit ICNS decoding")
print("PASS: \(checks) artwork checks")
