import AppKit

@MainActor
enum SottoStatusArtwork {
    struct MissingArtwork: LocalizedError {
        let path: String
        var errorDescription: String? { "Required Sotto status artwork is missing or invalid: \(path)" }
    }

    static func load(from resourceDirectory: URL) throws -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18))
        for scale in 1...2 {
            let suffix = scale == 1 ? "" : "@2x"
            let url = resourceDirectory.appendingPathComponent("SottoGlyphTemplate\(suffix).png")
            guard let data = try? Data(contentsOf: url), let rep = NSBitmapImageRep(data: data),
                  rep.pixelsWide == 18 * scale, rep.pixelsHigh == 18 * scale else {
                throw MissingArtwork(path: url.path)
            }
            rep.size = image.size
            image.addRepresentation(rep)
        }
        image.isTemplate = true
        return image
    }
}
