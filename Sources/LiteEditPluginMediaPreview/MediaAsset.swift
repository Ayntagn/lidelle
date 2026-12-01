import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import ImageIO
import LiteEditCore
import UniformTypeIdentifiers

package enum MediaKind: Sendable {
    case raster, svg, pdf, csv, tsv

    package var hasEditableSource: Bool { self == .svg || tableDelimiter != nil }

    package var tableDelimiter: DelimitedTableParser.Delimiter? {
        switch self {
        case .csv: return .csv
        case .tsv: return .tsv
        default: return nil
        }
    }

    package static func classifyTable(_ url: URL) -> Self? {
        switch url.pathExtension.lowercased() {
        case "csv": return .csv
        case "tsv": return .tsv
        default: return nil
        }
    }

    package static func classify(_ url: URL) -> Self? {
        // Use suffix-derived UTIs first, including for corrupt files that still
        // need to open in a media tab and report a useful decoding error.
        let suffix = url.pathExtension.lowercased()
        if let kind = classifyTable(url) { return kind }
        if let kind = classify(UTType(filenameExtension: suffix)) { return kind }
        // LaunchServices can return an undeclared dynamic UTI when its
        // database is unavailable, including in isolated test processes.
        switch suffix {
        case "svg": return .svg
        case "pdf": return .pdf
        case "png", "jpg", "jpeg", "webp", "gif", "tif", "tiff", "heic", "heif",
             "bmp", "ico", "avif", "jp2", "j2k", "icns": return .raster
        default: return classify((try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType)
        }
    }

    private static func classify(_ type: UTType?) -> Self? {
        guard let type else { return nil }
        if type == .svg || type.conforms(to: .svg) { return .svg }
        if type == .pdf || type.conforms(to: .pdf) { return .pdf }
        return type.conforms(to: .image) ? .raster : nil
    }
}

package struct MediaAsset: Hashable, Sendable {
    package let url: URL
    package let kind: MediaKind
    package let sourceRevision: Int?
    private let modified: Date?
    private let changed: Date?
    private let size: Int?
    private let inode: UInt64?

    package init(url: URL, kind: MediaKind, sourceRevision: Int? = nil) {
        self.url = url.standardizedFileURL
        self.kind = kind
        self.sourceRevision = sourceRevision
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)
        modified = attributes?[.modificationDate] as? Date
        changed = attributes?[.creationDate] as? Date
        size = (attributes?[.size] as? NSNumber)?.intValue
        inode = (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }
}

package enum MediaError: LocalizedError {
    case image, svg, externalSVG, pdf, pdfGraphicsUnavailable

    package var errorDescription: String? {
        switch self {
        case .image: return L10n.text("This image could not be decoded.")
        case .svg: return L10n.text("This SVG could not be previewed. Open its source to inspect it.")
        case .externalSVG: return L10n.text("SVG preview requires a self-contained file.")
        case .pdf: return L10n.text("This PDF could not be opened.")
        case .pdfGraphicsUnavailable: return L10n.text("PDF rendering is unavailable in this graphics session.")
        }
    }
}

package struct MediaRaster: @unchecked Sendable {
    package let image: CGImage // immutable
    package let pixelSize: CGSize

    package static func decode(_ url: URL, maxPixels: Int) throws -> Self {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              width.isFinite, height.isFinite, width >= 1, height >= 1 else { throw MediaError.image }
        let swapAxes = (5...8).contains((props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1)
        let scale = min(1, Double(maxPixels) / max(width, height), sqrt(8_000_000 / width / height))
        try Task.checkCancellation()
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int((max(width, height) * scale).rounded(.down))),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              image.width <= 8_000_000 / max(1, image.height) else { throw MediaError.image }
        try Task.checkCancellation()
        return Self(image: image, pixelSize: CGSize(width: swapAxes ? height : width, height: swapAxes ? width : height))
    }
}

package final class MediaRasterCache: @unchecked Sendable {
    private struct Key: Hashable {
        let asset: MediaAsset
        let resolution: Int
    }
    private struct Entry {
        let value: MediaRaster
        let bytes: Int
        var access: UInt64
    }
    private let lock = NSLock()
    private let budget = 32 * 1024 * 1024
    private var entries: [Key: Entry] = [:]
    private var totalBytes = 0
    private var access: UInt64 = 0
    private var generation: UInt64 = 0

    package init() {}

    func clear() {
        lock.withLock {
            generation &+= 1
            entries.removeAll()
            totalBytes = 0
        }
    }

    func discard(_ asset: MediaAsset) {
        lock.withLock {
            generation &+= 1
            for key in entries.keys.filter({ $0.asset == asset }) {
                if let entry = entries.removeValue(forKey: key) { totalBytes -= entry.bytes }
            }
        }
    }

    package func decode(_ asset: MediaAsset, at resolution: Int) throws -> MediaRaster {
        let key = Key(asset: asset, resolution: resolution)
        try Task.checkCancellation()
        let (cached, revision) = lock.withLock { () -> (MediaRaster?, UInt64) in
            access &+= 1
            entries[key]?.access = access
            return (entries[key]?.value, generation)
        }
        if let cached { return cached }
        let value = try MediaRaster.decode(asset.url, maxPixels: resolution)
        let bytes = value.image.bytesPerRow * value.image.height
        if bytes <= budget {
            lock.withLock {
                guard revision == generation, !Task.isCancelled else { return }
                if let replaced = entries.removeValue(forKey: key) { totalBytes -= replaced.bytes }
                while totalBytes + bytes > budget,
                      let oldest = entries.min(by: { $0.value.access < $1.value.access }) {
                    entries.removeValue(forKey: oldest.key)
                    totalBytes -= oldest.value.bytes
                }
                access &+= 1
                entries[key] = Entry(value: value, bytes: bytes, access: access)
                totalBytes += bytes
            }
        }
        return value
    }
}
