import Foundation

package struct NavigationPosition: Codable, Hashable, Comparable, Sendable {
    package let line: Int
    package let character: Int

    package init(line: Int, character: Int) {
        self.line = line
        self.character = character
    }

    package init(_ position: TextPosition) {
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

package struct NavigationRange: Codable, Equatable, Sendable {
    package let start: NavigationPosition
    package let end: NavigationPosition

    package init(start: NavigationPosition, end: NavigationPosition) {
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
        self.init(start: NavigationPosition(start), end: NavigationPosition(end))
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

package enum FileDocumentURI {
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

package struct DocumentLocation: Codable, Equatable, Sendable {
    package let uri: String
    package let range: NavigationRange

    package init(uri: String, range: NavigationRange) {
        self.uri = uri
        self.range = range
    }
}

package enum DiagnosticSeverity: Int, Codable, Sendable {
    case error = 1, warning, information, hint
}

package struct DocumentSymbol: Codable, Sendable {
    package let name: String
    package let detail: String?
    package let kind: Int
    package let range: NavigationRange
    package let selectionRange: NavigationRange
    package let children: [DocumentSymbol]?

    package init(name: String, detail: String?, kind: Int, range: NavigationRange,
                 selectionRange: NavigationRange, children: [DocumentSymbol]?) {
        self.name = name
        self.detail = detail
        self.kind = kind
        self.range = range
        self.selectionRange = selectionRange
        self.children = children
    }
}
