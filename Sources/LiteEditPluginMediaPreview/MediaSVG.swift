import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Validate the bytes that will actually be rendered. External references,
/// DTDs and foreign content are rejected before either system decoder sees them.
package final class MediaSVG: NSObject, XMLParserDelegate {
    package struct Source: Sendable {
        package let data: Data
        package let size: CGSize?
        package let metadata: String?
    }

    private var rootSeen = false
    private var unsafe = false
    private var size: CGSize?
    private var metadata: String?
    private var styleDepth = 0
    private var styleText = ""

    package static let sourceByteLimit = 4 * 1024 * 1024

    package static func inspect(_ url: URL) throws -> Source {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: sourceByteLimit + 1) else { throw MediaError.svg }
        return try inspect(data)
    }

    package static func inspect(_ data: Data) throws -> Source {
        guard data.count <= sourceByteLimit,
              let text = String(data: data, encoding: .utf8), !text.utf8.contains(0),
              text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else { throw MediaError.svg }

        let parser = XMLParser(data: data)
        let inspector = MediaSVG()
        parser.delegate = inspector
        parser.shouldResolveExternalEntities = false
        let valid = parser.parse()
        guard !inspector.unsafe else { throw MediaError.externalSVG }
        guard valid, inspector.rootSeen else { throw MediaError.svg }
        return Source(data: data, size: inspector.size, metadata: inspector.metadata)
    }

    package func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        let name = elementName.split(separator: ":").last?.lowercased() ?? ""
        if !rootSeen {
            guard name == "svg" else { parser.abortParsing(); return }
            rootSeen = true
            let box = attributes["viewBox"]?.split { $0.isWhitespace || $0 == "," }.compactMap { Double($0) }
            if let box, box.count == 4, box.allSatisfy(\.isFinite), box[2] > 0, box[3] > 0 {
                metadata = attributes["viewBox"]
                size = CGSize(width: box[2], height: box[3])
            }
            if let width = Self.dimension(attributes["width"]), let height = Self.dimension(attributes["height"]) {
                size = CGSize(width: width, height: height)
                if metadata == nil { metadata = "\(width.formatted()) × \(height.formatted())" }
            }
        }
        if name == "style" { styleDepth += 1 }
        if ["script", "foreignobject", "iframe", "animate", "set", "animatemotion", "animatetransform"].contains(name) {
            reject(parser)
        }
        for (attribute, value) in attributes {
            let key = attribute.split(separator: ":").last?.lowercased() ?? ""
            if (["href", "src"].contains(key) && !value.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#")) ||
                attribute.lowercased() == "xml:base" || key.hasPrefix("on") ||
                !Self.isLocalCSS(value) {
                reject(parser)
                break
            }
        }
    }

    package func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if elementName.split(separator: ":").last?.lowercased() == "style", styleDepth > 0 {
            styleDepth -= 1
            if styleDepth == 0 {
                if !Self.isLocalCSS(styleText) { reject(parser) }
                styleText = ""
            }
        }
    }

    package func parser(_ parser: XMLParser, foundCharacters string: String) {
        if styleDepth > 0 { styleText.append(string) }
    }

    package func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if styleDepth > 0 { styleText.append(String(decoding: CDATABlock, as: UTF8.self)) }
    }

    package func parser(_ parser: XMLParser, foundProcessingInstructionWithTarget target: String, data: String?) {
        reject(parser)
    }

    private func reject(_ parser: XMLParser) {
        unsafe = true
        parser.abortParsing()
    }

    private static func dimension(_ value: String?) -> Double? {
        guard let value else { return nil }
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let number = text.hasSuffix("px") ? String(text.dropLast(2)) : text
        guard let result = Double(number), result.isFinite, result > 0 else { return nil }
        return result
    }

    private static func isLocalCSS(_ value: String) -> Bool {
        // No CSS escapes or comments that can obscure a URL token.
        guard !value.contains("\\"), !value.contains("/*") else { return false }
        let compact = value.lowercased().filter { !$0.isWhitespace && $0 != "'" && $0 != "\"" }
        guard !compact.contains("@import"), !compact.contains("image-set("), !compact.contains("image("), !compact.contains("src(") else { return false }
        return compact.components(separatedBy: "url(").dropFirst().allSatisfy { $0.hasPrefix("#") }
    }

    @MainActor
    package static func image(from source: Source) async throws -> NSImage {
        let canDecodeDirectly = source.size.map { size in
            max(size.width, size.height) <= 8192 && size.width * size.height <= 8_000_000
        } ?? true
        if canDecodeDirectly, let image = NSImage(data: source.data), image.isValid,
           image.representations.contains(where: { $0.size.width > 0 && $0.size.height > 0 }) {
            return image
        }
        // Use the inspected bytes, so a racing file change cannot substitute
        // different markup in the fallback renderer.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("preview.svg")
        try source.data.write(to: url)
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 1600, height: 1600),
                                                   scale: 1, representationTypes: .thumbnail)
        let generator = QLThumbnailGenerator.shared
        let thumbnail = try await withTaskCancellationHandler {
            try await generator.generateBestRepresentation(for: request)
        } onCancel: {
            generator.cancel(request)
        }
        try Task.checkCancellation()
        guard thumbnail.type == .thumbnail, thumbnail.cgImage.width > 0, thumbnail.cgImage.height > 0 else {
            throw MediaError.svg
        }
        return thumbnail.nsImage
    }
}
