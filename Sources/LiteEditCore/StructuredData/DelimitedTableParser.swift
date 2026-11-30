import Foundation

package enum DelimitedTableParser {
    package enum Delimiter: UInt8, Sendable {
        case csv = 44
        case tsv = 9
    }

    package struct Limits: Sendable {
        fileprivate let rows: Int
        fileprivate let columns: Int
        fileprivate let cellBytes: Int
        fileprivate let inputBytes: Int
        fileprivate let totalCells: Int

        // Independent aggregate bounds also cover wide tables with very short
        // cells and large inputs whose first record extends for many megabytes.
        package init(rows: Int = 50_000, columns: Int = 256, cellBytes: Int = 16 * 1024,
                     inputBytes: Int = 16 * 1024 * 1024, totalCells: Int = 500_000) {
            self.rows = min(max(1, rows), 50_000)
            self.columns = min(max(1, columns), 256)
            self.cellBytes = min(max(1, cellBytes), 16 * 1024)
            self.inputBytes = min(max(1, inputBytes), 16 * 1024 * 1024)
            self.totalCells = min(max(1, totalCells), 500_000)
        }
    }

    package struct Table: Sendable {
        package let rows: [[String]]
        package let columnCount: Int
        package let isTruncated: Bool
    }

    package struct ParseError: LocalizedError, Sendable {
        package let row: Int
        package let column: Int

        package var errorDescription: String? { "Invalid table data at row \(row), column \(column)." }
    }

    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    package static func parse(_ source: String, delimiter: Delimiter, limits: Limits = .init()) throws -> Table {
        let bytes = source.utf8
        var parser = Parser(delimiter, limits: limits)
        try parser.read(bytes.dropFirst(bytes.starts(with: utf8BOM) ? utf8BOM.count : 0))
        return try parser.finish()
    }

    package static func parse(_ fileURL: URL, delimiter: Delimiter, limits: Limits = .init()) throws -> Table {
        let file = try FileHandle(forReadingFrom: fileURL)
        defer { try? file.close() }
        var parser = Parser(delimiter, limits: limits)
        let prefix = try file.read(upToCount: utf8BOM.count) ?? Data()
        if !prefix.elementsEqual(utf8BOM) { try parser.read(prefix) }
        while !parser.stopped {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in try parser.read(bytes) }
        }
        return try parser.finish()
    }

    private enum FieldState {
        case start, unquoted, quoted, afterQuote
    }

    private struct Parser {
        private let separator: UInt8
        private let limits: Limits
        private var rows: [[String]] = []
        private var row: [String] = []
        private var field: [UInt8] = []
        private var column = 1
        private var columnCount = 0
        private var state = FieldState.start
        private var fieldClipped = false
        private var nextMayBeLF = false
        private var processed = 0
        private var totalCells = 0
        private var truncated = false
        private(set) var stopped = false

        init(_ delimiter: Delimiter, limits: Limits) {
            separator = delimiter.rawValue
            self.limits = limits
        }

        mutating func read<Bytes: Sequence>(_ bytes: Bytes) throws where Bytes.Element == UInt8 {
            for byte in bytes {
                if stopped { return }
                if processed == limits.inputBytes { truncate(); return }
                if processed & 0xFFFF == 0 { try Task.checkCancellation() }
                processed += 1

                if nextMayBeLF {
                    nextMayBeLF = false
                    if byte == 10 { continue }
                }
                if rows.count == limits.rows { truncate(); return }

                if state == .quoted {
                    if byte == 34 { state = .afterQuote }
                    else { append(byte) }
                } else if byte == 34 {
                    switch state {
                    case .start: state = .quoted
                    case .afterQuote:
                        append(byte)
                        state = .quoted
                    default: throw error
                    }
                } else if byte == separator {
                    try finishField()
                } else if byte == 10 || byte == 13 {
                    try finishRow()
                    nextMayBeLF = byte == 13
                } else {
                    guard state != .afterQuote else { throw error }
                    state = .unquoted
                    append(byte)
                }
            }
        }

        mutating func finish() throws -> Table {
            if !stopped {
                guard state != .quoted else { throw error }
                if column > 1 || state != .start { try finishRow() }
            }
            return Table(rows: rows, columnCount: columnCount, isTruncated: truncated)
        }

        private mutating func append(_ byte: UInt8) {
            guard column <= limits.columns else { return }
            if field.count < limits.cellBytes {
                field.append(byte)
            } else {
                fieldClipped = true
                truncated = true
            }
        }

        private mutating func finishField() throws {
            if column <= limits.columns {
                guard totalCells < limits.totalCells else { truncate(); return }
                guard let text = decodedField() else { throw error }
                row.append(text)
                totalCells += 1
            } else {
                truncated = true
            }
            field.removeAll(keepingCapacity: true)
            fieldClipped = false
            state = .start
            column += 1
        }

        private func decodedField() -> String? {
            if let text = String(bytes: field, encoding: .utf8) { return text }
            if fieldClipped {
                // The byte budget can cut a Unicode scalar. Keep the longest
                // valid UTF-8 prefix, removing at most the incomplete scalar.
                for count in 1...3 where count <= field.count {
                    if let text = String(bytes: field.dropLast(count), encoding: .utf8) { return text }
                }
            }
            return nil
        }

        private mutating func finishRow() throws {
            try finishField()
            guard !stopped else { return }
            columnCount = max(columnCount, row.count)
            rows.append(row)
            row = []
            column = 1
        }

        private mutating func truncate() {
            truncated = true
            stopped = true
        }

        private var error: ParseError { ParseError(row: rows.count + 1, column: column) }
    }
}
