import LiteEditPluginAPI
import AppKit

package struct WorkspaceIconBadge: Equatable {
    private struct CacheKey: Hashable {
        let symbol: String
        let size: CGFloat
        let color: NSColor?
    }

    private struct CachedImage {
        let image: NSImage
        var lastUsed: UInt64
    }

    private static let imageLimit = 128
    @MainActor private static var images: [CacheKey: CachedImage] = [:]
    @MainActor private static var clock: UInt64 = 0

    package let symbol: String
    package var color: NSColor

    package init(symbol: String, color: NSColor = .secondaryLabelColor) {
        self.symbol = symbol
        self.color = color
    }

    package static let document = Self(symbol: "doc.text")
    package static let folder = Self(symbol: "folder.fill", color: .systemBlue)

    @MainActor
    package func image(size: CGFloat = 12, colored: Bool = false) -> NSImage? {
        let key = CacheKey(symbol: symbol, size: size, color: colored ? color : nil)
        Self.clock &+= 1
        if let cached = Self.images[key] {
            Self.images[key]?.lastUsed = Self.clock
            return cached.image
        }

        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
        guard var image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) else { return nil }
        if colored {
            guard let coloredImage = image.withSymbolConfiguration(.init(paletteColors: [color])) else { return nil }
            coloredImage.isTemplate = false
            image = coloredImage
        }
        if Self.images.count >= Self.imageLimit,
           let oldest = Self.images.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            Self.images.removeValue(forKey: oldest)
        }
        Self.images[key] = CachedImage(image: image, lastUsed: Self.clock)
        return image
    }

    @MainActor
    package static func clearCache() { images.removeAll() }

    @MainActor
    package func apply(to view: NSImageView, size: CGFloat = 12) {
        view.image = image(size: size)
        view.contentTintColor = color
    }
}

package func workspaceFileIcon(_ url: URL) -> WorkspaceIconBadge {
    let code = "chevron.left.forwardslash.chevron.right"
    let name = url.lastPathComponent.lowercased()
    if [".gitconfig", ".editorconfig", ".gitignore", ".npmrc", ".env", "makefile", "dockerfile"].contains(name)
        || name.hasSuffix(".config.js") || name.hasSuffix(".config.ts") {
        return .init(symbol: "slider.horizontal.3", color: .systemPurple)
    }
    if name.hasSuffix("-lock.json") || name.hasSuffix(".lock") || ["go.sum", "package.resolved"].contains(name) {
        return .init(symbol: "checkmark.seal", color: .systemYellow)
    }
    switch url.pathExtension.lowercased() {
    case "swift": return .init(symbol: "swift", color: .systemOrange)
    case "go": return .init(symbol: code, color: .systemCyan)
    case "rs": return .init(symbol: "gearshape.2", color: .systemOrange)
    case "ts", "tsx", "mts", "cts": return .init(symbol: code, color: .systemBlue)
    case "js", "jsx", "mjs", "cjs": return .init(symbol: code, color: .systemYellow)
    case "py", "pyw": return .init(symbol: code, color: .systemTeal)
    case "json": return .init(symbol: "curlybraces", color: .systemBlue)
    case "plist", "xml": return .init(symbol: "list.bullet.rectangle", color: .systemBlue)
    case "md", "markdown": return .init(symbol: "doc.richtext", color: .systemBlue)
    case "yaml", "yml", "toml", "ini", "conf", "cfg", "config", "xcconfig":
        return .init(symbol: "slider.horizontal.3", color: .systemPurple)
    case "entitlements", "lock", "pem", "cer", "crt", "der", "p12", "pfx":
        return .init(symbol: "checkmark.seal", color: .systemYellow)
    default: return .document
    }
}
