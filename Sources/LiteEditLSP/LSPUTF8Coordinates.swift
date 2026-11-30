import Foundation
import LiteEditCore

struct LSPUTF8Coordinates {
    enum Direction { case toWire, fromWire }

    private let text: NSString
    private let map: TextCoordinateMap

    init(_ source: String) {
        text = source as NSString
        map = TextCoordinateMap(lspText: source)
    }

    func convert(_ position: LSPPosition, direction: Direction) throws -> LSPPosition {
        guard (0..<map.lineCount).contains(position.line), position.character >= 0,
              let lineRange = map.lineRange(forOneBasedLine: position.line + 1) else {
            throw LSPConnectionError.invalidPosition
        }
        let character: Int
        switch direction {
        case .toWire:
            guard let end = position.utf16Offset(using: map) else { throw LSPConnectionError.invalidPosition }
            character = text.substring(with: NSRange(location: lineRange.location, length: end - lineRange.location)).utf8.count
        case .fromWire:
            var end = NSMaxRange(lineRange)
            while end > lineRange.location, [0x0A, 0x0D].contains(text.character(at: end - 1)) { end -= 1 }
            let line = text.substring(with: NSRange(location: lineRange.location, length: end - lineRange.location))
            let utf8 = line.utf8
            guard let index = utf8.index(utf8.startIndex, offsetBy: position.character, limitedBy: utf8.endIndex),
                  let utf16Index = index.samePosition(in: line.utf16) else {
                throw LSPConnectionError.invalidPosition
            }
            character = line.utf16.distance(from: line.utf16.startIndex, to: utf16Index)
        }
        return LSPPosition(line: position.line, character: character)
    }

    func convert(_ range: LSPRange, direction: Direction) throws -> LSPRange {
        try LSPRange(start: convert(range.start, direction: direction), end: convert(range.end, direction: direction))
    }
}

// The editor's protocol models always expose UTF-16 coordinates. Translate
// only protocol fields at the wire boundary, leaving server-owned data intact.
struct LSPCoordinatePayload {
    private let direction: LSPUTF8Coordinates.Direction
    private let openText: (String) -> String?
    private var maps: [String: LSPUTF8Coordinates] = [:]

    init(direction: LSPUTF8Coordinates.Direction, openText: @escaping (String) -> String?) {
        self.direction = direction
        self.openText = openText
    }

    mutating func convert(_ value: JSONValue, uri: String?) throws -> JSONValue {
        switch value {
        case .array(let array):
            return .array(try array.map { try convert($0, uri: uri) })
        case .object(let fields):
            let localURI = fields["uri"]?.string ?? fields["textDocument"]?["uri"]?.string ?? uri
            let targetURI = fields["targetUri"]?.string ?? localURI
            var result = fields
            for (key, field) in fields {
                switch key {
                case "range", "selectionRange", "insert", "replace", "originSelectionRange":
                    if field["start"] != nil, field["end"] != nil {
                        result[key] = try convertRange(field, uri: localURI)
                    }
                case "targetRange", "targetSelectionRange":
                    result[key] = try convertRange(field, uri: targetURI)
                case "fromRanges":
                    if let array = field.array {
                        let source = fields["from"]?["uri"]?.string ?? localURI
                        result[key] = .array(try array.map { try convertRange($0, uri: source) })
                    }
                case "position":
                    if field["line"] != nil, field["character"] != nil {
                        let codec = try coordinates(for: localURI)
                        result[key] = try .from(codec.convert(field.decode(LSPPosition.self), direction: direction))
                    }
                case "changes":
                    if case .object(let edits) = field {
                        var translated: [String: JSONValue] = [:]
                        for (file, edit) in edits { translated[file] = try convert(edit, uri: file) }
                        result[key] = .object(translated)
                    }
                case "children", "location", "locations", "items", "textEdit", "additionalTextEdits",
                     "edits", "documentChanges", "edit", "diagnostics", "relatedInformation", "context",
                     "item", "from", "to", "label":
                    result[key] = try convert(field, uri: localURI)
                default: break
                }
            }
            return .object(result)
        default:
            return value
        }
    }

    private mutating func convertRange(_ value: JSONValue, uri: String?) throws -> JSONValue {
        let codec = try coordinates(for: uri)
        return try .from(codec.convert(value.decode(LSPRange.self), direction: direction))
    }

    private mutating func coordinates(for uri: String?) throws -> LSPUTF8Coordinates {
        guard let uri else { throw LSPConnectionError.invalidPosition }
        let canonicalURI = LSPFileURI.decode(uri).map(LSPFileURI.encode) ?? uri
        if let map = maps[canonicalURI] { return map }
        let content: String
        if let text = openText(canonicalURI) {
            content = text
        } else if let url = LSPFileURI.decode(uri),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? Int.max) <= 64 * 1024 * 1024 {
            content = try String(contentsOf: url, encoding: .utf8)
        } else {
            throw LSPConnectionError.invalidPosition
        }
        let map = LSPUTF8Coordinates(content)
        maps[canonicalURI] = map
        return map
    }
}
