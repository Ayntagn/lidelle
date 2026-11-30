import Foundation
import LiteEditCore
import LiteEditSyntax

package enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case integer(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    package init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let integer = try? value.decode(Int.self) { self = .integer(integer) }
        else if let double = try? value.decode(Double.self) { self = .double(double) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSONValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSONValue].self)) }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let bool): try container.encode(bool)
        case .integer(let integer): try container.encode(integer)
        case .double(let double): try container.encode(double)
        case .string(let string): try container.encode(string)
        case .array(let array): try container.encode(array)
        case .object(let object): try container.encode(object)
        }
    }

    package subscript(_ key: String) -> JSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var string: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    var array: [JSONValue]? {
        guard case .array(let values) = self else { return nil }
        return values
    }

    static func from<T: Encodable>(_ value: T) throws -> Self {
        try JSONDecoder().decode(Self.self, from: JSONEncoder().encode(value))
    }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try JSONDecoder().decode(type, from: JSONEncoder().encode(self))
    }
}

package struct LSPPosition: Codable, Hashable, Comparable, Sendable {
    package let line: Int
    package let character: Int

    package init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }

    init(_ position: TextPosition) {
        self.init(line: position.line, character: position.utf16Column)
    }

    fileprivate var coordinate: TextPosition { TextPosition(line: line, utf16Column: character) }

    package func utf16Offset(using map: TextCoordinateMap) -> Int? {
        map.exactUTF16Offset(for: coordinate)
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.line, lhs.character) < (rhs.line, rhs.character)
    }
}

package struct LSPRange: Codable, Equatable, Sendable {
    package let start: LSPPosition
    package let end: LSPPosition

    package init(start: LSPPosition, end: LSPPosition) {
        self.start = start
        self.end = end
    }

    package init?(utf16Range: NSRange, in text: String) {
        guard utf16Range.length >= 0 else { return nil }
        let (end, overflow) = utf16Range.location.addingReportingOverflow(utf16Range.length)
        guard !overflow else { return nil }
        let map = TextCoordinateMap(lspText: text)
        guard let start = map.exactPosition(atUTF16Offset: utf16Range.location),
              let end = map.exactPosition(atUTF16Offset: end) else { return nil }
        self.init(start: LSPPosition(start), end: LSPPosition(end))
    }

    package func utf16Range(in text: String) -> NSRange? {
        utf16Range(using: TextCoordinateMap(lspText: text))
    }

    package func utf16Range(using map: TextCoordinateMap) -> NSRange? {
        guard let first = map.exactUTF16Offset(for: start.coordinate),
              let last = map.exactUTF16Offset(for: end.coordinate),
              first <= last else { return nil }
        return NSRange(location: first, length: last - first)
    }
}

package enum LSPFileURI {
    package static func canonicalURL(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath().standardizedFileURL
    }

    package static func encode(_ url: URL) -> String { canonicalURL(url).absoluteString }

    package static func decode(_ uri: String) -> URL? {
        guard let url = URL(string: uri), url.isFileURL, url.path.hasPrefix("/"),
              url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil else { return nil }
        return canonicalURL(URL(fileURLWithPath: url.path))
    }
}

package struct LSPLocation: Codable, Equatable, Sendable {
    package let uri: String
    package let range: LSPRange

    package init(uri: String, range: LSPRange) {
        self.uri = uri
        self.range = range
    }
}

struct LSPLocationLink: Decodable, Sendable {
    let targetUri: String
    let targetSelectionRange: LSPRange
    var location: LSPLocation { LSPLocation(uri: targetUri, range: targetSelectionRange) }
}

package struct LSPTextEdit: Codable, Equatable, Sendable {
    package let range: LSPRange
    package let newText: String

    package init(range: LSPRange, newText: String) {
        self.range = range
        self.newText = newText
    }
}

package struct LSPVersionedDocument: Codable, Equatable, Sendable {
    package let uri: String
    package let version: Int?
}

package struct LSPTextDocumentEdit: Codable, Equatable, Sendable {
    package let textDocument: LSPVersionedDocument
    package let edits: [LSPTextEdit]
}

package enum LSPDocumentChange: Codable, Equatable, Sendable {
    case text(LSPTextDocumentEdit)
    case resourceOperation(JSONValue)

    package init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        if value["kind"] != nil {
            self = .resourceOperation(value)
        } else {
            self = .text(try value.decode(LSPTextDocumentEdit.self))
        }
    }

    package func encode(to encoder: Encoder) throws {
        switch self {
        case .text(let edit): try edit.encode(to: encoder)
        case .resourceOperation(let operation): try operation.encode(to: encoder)
        }
    }
}

package struct LSPWorkspaceEdit: Codable, Equatable, Sendable {
    package let changes: [String: [LSPTextEdit]]?
    package let documentChanges: [LSPDocumentChange]?

    package func textDocumentEdits() throws -> [LSPTextDocumentEdit] {
        if let documentChanges {
            return try documentChanges.map {
                guard case .text(let edit) = $0 else { throw LSPModelError.unsupportedResourceOperation }
                return edit
            }
        }
        return (changes ?? [:]).sorted { $0.key < $1.key }.map { uri, edits in
            LSPTextDocumentEdit(textDocument: LSPVersionedDocument(uri: uri, version: nil), edits: edits)
        }
    }
}

package struct LSPApplyEditResult: Codable, Sendable {
    package let applied: Bool
    package let failureReason: String?

    package init(applied: Bool, failureReason: String? = nil) {
        self.applied = applied
        self.failureReason = failureReason
    }
}

package enum LSPDiagnosticSeverity: Int, Codable, Sendable {
    case error = 1, warning, information, hint
}

package struct LSPDiagnostic: Codable, Equatable, Sendable {
    package let range: LSPRange
    package let severity: LSPDiagnosticSeverity?
    package let message: String
    package let source: String?
    package let code: JSONValue?
    package let data: JSONValue?
}

package struct LSPPublishDiagnosticsParams: Codable, Equatable, Sendable {
    package let uri: String
    package let version: Int?
    package let diagnostics: [LSPDiagnostic]
}

package struct LSPHover: Codable, Sendable {
    package let contents: JSONValue
    package let range: LSPRange?

    package var text: String { Self.markedText(contents) }

    private static func markedText(_ contents: JSONValue) -> String {
        switch contents {
        case .string(let text): return text
        case .object(let object): return object["value"]?.string ?? ""
        case .array(let items): return items.map(markedText).joined(separator: "\n\n")
        default: return ""
        }
    }
}

package struct LSPDocumentSymbol: Codable, Sendable {
    package let name: String
    package let detail: String?
    package let kind: Int
    package let range: LSPRange
    package let selectionRange: LSPRange
    package let children: [LSPDocumentSymbol]?
}

package struct LSPSymbolInformation: Codable, Sendable {
    package let name: String
    package let kind: Int
    package let location: LSPLocation
    package let containerName: String?
}

package struct LSPCommand: Codable, Sendable {
    package let title: String
    package let command: String
    package let arguments: [JSONValue]?
}

package struct LSPCodeAction: Codable, Sendable {
    package struct Disabled: Codable, Sendable {
        package let reason: String
    }

    package let title: String
    package let kind: String?
    package let diagnostics: [LSPDiagnostic]?
    package let isPreferred: Bool?
    package let disabled: Disabled?
    package let edit: LSPWorkspaceEdit?
    package let command: LSPCommand?
    package let data: JSONValue?

    package init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        kind = try values.decodeIfPresent(String.self, forKey: .kind)
        diagnostics = try values.decodeIfPresent([LSPDiagnostic].self, forKey: .diagnostics)
        isPreferred = try values.decodeIfPresent(Bool.self, forKey: .isPreferred)
        disabled = try values.decodeIfPresent(Disabled.self, forKey: .disabled)
        edit = try values.decodeIfPresent(LSPWorkspaceEdit.self, forKey: .edit)
        data = try values.decodeIfPresent(JSONValue.self, forKey: .data)
        if let identifier = try? values.decode(String.self, forKey: .command) {
            command = LSPCommand(title: title, command: identifier,
                                 arguments: try values.decodeIfPresent([JSONValue].self, forKey: .arguments))
        } else {
            command = try values.decodeIfPresent(LSPCommand.self, forKey: .command)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case title, kind, diagnostics, isPreferred, disabled, edit, command, arguments, data
    }

    package func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(title, forKey: .title)
        try values.encodeIfPresent(kind, forKey: .kind)
        try values.encodeIfPresent(diagnostics, forKey: .diagnostics)
        try values.encodeIfPresent(isPreferred, forKey: .isPreferred)
        try values.encodeIfPresent(disabled, forKey: .disabled)
        try values.encodeIfPresent(edit, forKey: .edit)
        try values.encodeIfPresent(command, forKey: .command)
        try values.encodeIfPresent(data, forKey: .data)
    }
}

package struct LSPInlayHint: Codable, Sendable {
    package let position: LSPPosition
    package let rawLabel: JSONValue
    package let kind: Int?
    package let paddingLeft: Bool?
    package let paddingRight: Bool?

    package var label: String {
        rawLabel.string ?? rawLabel.array?.compactMap { $0["value"]?.string }.joined() ?? ""
    }

    private enum CodingKeys: String, CodingKey {
        case position, rawLabel = "label", kind, paddingLeft, paddingRight
    }
}

package struct LSPSemanticTokensLegend: Codable, Sendable {
    package let tokenTypes: [String]
    package let tokenModifiers: [String]

    package init(tokenTypes: [String], tokenModifiers: [String] = []) {
        self.tokenTypes = tokenTypes
        self.tokenModifiers = tokenModifiers
    }
}

package struct LSPSemanticTokens: Codable, Sendable {
    package let data: [Int]
    package let resultId: String?

    package init(data: [Int], resultId: String? = nil) {
        self.data = data
        self.resultId = resultId
    }

    package func spans(in text: String, legend: LSPSemanticTokensLegend,
                       encoding: LSPPositionEncoding = .utf16) throws -> [SemanticTokenSpan] {
        guard data.count.isMultiple(of: 5) else { throw LSPModelError.invalidSemanticTokens }
        let map = TextCoordinateMap(lspText: text)
        let utf8 = encoding == .utf8 ? LSPUTF8Coordinates(text) : nil
        let roles = legend.tokenTypes.map(Self.role)
        var line = 0
        var column = 0
        var spans: [SemanticTokenSpan] = []
        spans.reserveCapacity(data.count / 5)
        for index in stride(from: 0, to: data.count, by: 5) {
            let deltaLine = data[index]
            let deltaColumn = data[index + 1]
            let length = data[index + 2]
            let type = data[index + 3]
            let (nextLine, lineOverflow) = line.addingReportingOverflow(deltaLine)
            let (nextColumn, columnOverflow) = (deltaLine == 0 ? column : 0).addingReportingOverflow(deltaColumn)
            let (end, endOverflow) = nextColumn.addingReportingOverflow(length)
            guard deltaLine >= 0, deltaColumn >= 0, length > 0, roles.indices.contains(type),
                  data[index + 4] >= 0, !lineOverflow, !columnOverflow, !endOverflow else {
                throw LSPModelError.invalidSemanticTokens
            }
            line = nextLine
            column = nextColumn
            let native = LSPRange(start: LSPPosition(line: line, character: column),
                                  end: LSPPosition(line: line, character: end))
            let range = try utf8?.convert(native, direction: .fromWire) ?? native
            guard let offsets = range.utf16Range(using: map) else {
                throw LSPModelError.invalidSemanticTokens
            }
            if let role = roles[type] { spans.append(SemanticTokenSpan(range: offsets, role: role)) }
        }
        return spans
    }

    private static func role(_ type: String) -> SyntaxTokenRole? {
        switch type {
        case "namespace", "type", "class", "enum", "struct", "interface", "typeParameter": return .type
        case "parameter": return .parameter
        case "variable": return .variable
        case "property": return .property
        case "enumMember": return .constant
        case "function", "method", "macro": return .function
        case "keyword", "modifier": return .keyword
        case "comment": return .comment
        case "string", "regexp": return .string
        case "number": return .number
        case "operator": return .operatorToken
        case "decorator": return .attribute
        default: return nil
        }
    }
}

package struct ResolvedLSPTextEdit: Equatable, Sendable {
    package let range: NSRange
    package let newText: String
}

package enum LSPTextEditApplier {
    package static func resolve(textEdits: [LSPTextEdit], in text: String) throws -> [ResolvedLSPTextEdit] {
        guard !textEdits.isEmpty else { return [] }
        let map = TextCoordinateMap(lspText: text)
        let sorted = textEdits.enumerated().sorted { lhs, rhs in
            (lhs.element.range.start, lhs.offset) < (rhs.element.range.start, rhs.offset)
        }
        var previousEnd = 0
        return try sorted.map { _, edit in
            guard let range = edit.range.utf16Range(using: map) else { throw LSPModelError.invalidTextEdit }
            guard range.location >= previousEnd else { throw LSPModelError.overlappingTextEdits }
            previousEnd = NSMaxRange(range)
            return ResolvedLSPTextEdit(range: range, newText: edit.newText)
        }
    }

    package static func apply(textEdits: [LSPTextEdit], to text: String) throws -> String {
        apply(resolvedEdits: try resolve(textEdits: textEdits, in: text), to: text)
    }

    package static func apply(resolvedEdits: [ResolvedLSPTextEdit], to text: String) -> String {
        guard !resolvedEdits.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for edit in resolvedEdits.reversed() {
            result.replaceCharacters(in: edit.range, with: edit.newText)
        }
        return result as String
    }
}

enum LSPModelError: LocalizedError {
    case invalidTextEdit, overlappingTextEdits, invalidSemanticTokens, unsupportedResourceOperation

    var errorDescription: String? {
        switch self {
        case .invalidTextEdit: return "The language server returned an invalid UTF-16 edit range."
        case .overlappingTextEdits: return "The language server returned overlapping text edits."
        case .invalidSemanticTokens: return "The language server returned invalid semantic tokens."
        case .unsupportedResourceOperation: return "The workspace edit contains a file operation LiteEdit cannot apply."
        }
    }
}
