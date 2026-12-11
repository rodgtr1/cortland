import AppKit

/// A picture shown in place of text: by the Changes pane for a changed image,
/// and by the editor for an image file it is asked to open.
enum ImagePreview {
    /// Extensions AppKit's image loaders (ImageIO) decode from disk. SVG is
    /// included, but NSImage rasterizes it inconsistently, so callers fall
    /// back to text whenever it won't load.
    nonisolated static let extensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "heic", "heif", "webp",
        "tiff", "tif", "bmp", "ico", "icns", "svg"
    ]

    /// The picture at `path`, when its extension is in `extensions`, it is a
    /// file, and AppKit can decode it.
    static func load(path: String) -> NSImage? {
        let ext = (path as NSString).pathExtension.lowercased()
        var isDirectory: ObjCBool = false
        guard extensions.contains(ext),
              FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let image = NSImage(contentsOfFile: path),
              image.size.width > 0, image.size.height > 0 else { return nil }
        return image
    }

    /// The image's size in pixels, or in points when it has no bitmap.
    static func pixelSize(of image: NSImage) -> (width: Int, height: Int) {
        image.representations
            .map { (width: $0.pixelsWide, height: $0.pixelsHigh) }
            .first { $0.width > 0 && $0.height > 0 }
            ?? (Int(image.size.width), Int(image.size.height))
    }

    /// A one-line summary under the picture: type, pixel size, on-disk bytes.
    static func caption(path: String, image: NSImage) -> String {
        let pixels = pixelSize(of: image)
        var parts = [(path as NSString).pathExtension.uppercased(), "\(pixels.width)×\(pixels.height)"]
        if let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }
}
