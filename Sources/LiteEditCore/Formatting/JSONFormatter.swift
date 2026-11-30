import Foundation

package enum JSONFormatter {
    package enum Style: Sendable {
        case prettyPrint(indent: String, lineEnding: String = "\n")
        case minify
    }

    package struct SyntaxError: LocalizedError, Equatable, Sendable {
        package enum Reason: String, Sendable {
            case value = "Expected a JSON value."
            case key = "Expected a quoted JSON object key."
            case colon = "Expected a colon after the JSON object key."
            case arraySeparator = "Expected a comma or closing bracket."
            case objectSeparator = "Expected a comma or closing brace."
            case extraInput = "Unexpected content after the JSON value."
            case literal = "Invalid JSON literal."
            case number = "Unexpected character in JSON number."
            case controlCharacter = "Unescaped control character in JSON string."
            case escape = "Invalid JSON string escape."
            case unterminatedString = "Unterminated JSON string."
        }

        package let reason: Reason
        package let line: Int
        package let column: Int

        package var errorDescription: String? {
            "Invalid JSON at line \(line), column \(column). \(reason.rawValue)"
        }
    }

    package enum OutputError: LocalizedError {
        case tooLarge

        package var errorDescription: String? { "The formatted JSON exceeds the output limit." }
    }

    package static func format(_ source: String, style: Style) throws -> String {
        var formatter = Formatter(source, style: style)
        return try formatter.run()
    }

    private enum State {
        case rootValue, rootEnd
        case arrayStart, arrayValue, arrayEnd
        case objectStart, objectKey, objectColon, objectValue, objectEnd
    }

    private struct Formatter {
        private static let prettyOutputLimit = 64 * 1024 * 1024
        private let input: [UInt8]
        private let indent: [UInt8]?
        private let lineEnding: [UInt8]
        private var output: [UInt8] = []
        private var index = 0
        private var nextCancellationCheck = 0

        init(_ source: String, style: Style) {
            input = Array(source.utf8)
            switch style {
            case let .prettyPrint(indent, lineEnding):
                self.indent = indent.utf8.filter { $0 == 32 || $0 == 9 }
                self.lineEnding = lineEnding == "\r\n" ? [13, 10] : lineEnding == "\r" ? [13] : [10]
            case .minify:
                indent = nil
                lineEnding = []
            }
            output.reserveCapacity(indent == nil ? input.count : min(input.count, Self.prettyOutputLimit))
        }

        mutating func run() throws -> String {
            // Each frame represents the next valid grammar state of a container.
            // Keep nesting on the heap so valid deep input cannot overflow the stack.
            var states: [State] = [.rootValue]
            while let state = states.last {
                try skipWhitespace()
                let top = states.count - 1
                switch state {
                case .rootValue, .arrayValue, .objectValue:
                    switch state {
                    case .rootValue: states[top] = .rootEnd
                    case .arrayValue:
                        try lineBreak(depth: top)
                        states[top] = .arrayEnd
                    default: states[top] = .objectEnd
                    }
                    if let container = try value() { states.append(container) }
                case .rootEnd:
                    guard byte == nil else { throw error(.extraInput) }
                    return String(decoding: output, as: UTF8.self)
                case .arrayStart:
                    if take(93) {
                        try append(93)
                        states.removeLast()
                    } else {
                        states[top] = .arrayValue
                    }
                case .arrayEnd:
                    if take(44) {
                        try append(44)
                        states[top] = .arrayValue
                    } else if take(93) {
                        try lineBreak(depth: top - 1)
                        try append(93)
                        states.removeLast()
                    } else {
                        throw error(.arraySeparator)
                    }
                case .objectStart, .objectKey:
                    if state == .objectStart, take(125) {
                        try append(125)
                        states.removeLast()
                    } else {
                        guard byte == 34 else { throw error(.key) }
                        try lineBreak(depth: top)
                        let start = index
                        try string()
                        try appendInput(start)
                        states[top] = .objectColon
                    }
                case .objectColon:
                    guard take(58) else { throw error(.colon) }
                    try append(58)
                    if indent != nil { try append(32) }
                    states[top] = .objectValue
                case .objectEnd:
                    if take(44) {
                        try append(44)
                        states[top] = .objectKey
                    } else if take(125) {
                        try lineBreak(depth: top - 1)
                        try append(125)
                        states.removeLast()
                    } else {
                        throw error(.objectSeparator)
                    }
                }
            }
            throw error(.value)
        }

        private var byte: UInt8? { index < input.count ? input[index] : nil }

        private mutating func take(_ expected: UInt8) -> Bool {
            guard byte == expected else { return false }
            index += 1
            return true
        }

        private mutating func skipWhitespace() throws {
            try checkCancellation()
            while let byte, byte == 32 || byte == 9 || byte == 10 || byte == 13 {
                index += 1
                try checkCancellation()
            }
        }

        private mutating func value() throws -> State? {
            let start = index
            switch byte {
            case 123?:
                index += 1
                try append(123)
                return .objectStart
            case 91?:
                index += 1
                try append(91)
                return .arrayStart
            case 34?: try string()
            case 116?: try literal("true")
            case 102?: try literal("false")
            case 110?: try literal("null")
            case 45?, (48...57)?: try number()
            default: throw error(.value)
            }
            try appendInput(start)
            return nil
        }

        private mutating func literal(_ literal: String) throws {
            for expected in literal.utf8 {
                guard take(expected) else { throw error(.literal) }
            }
        }

        private mutating func string() throws {
            index += 1
            while let byte {
                try checkCancellation()
                if take(34) { return }
                if byte < 32 { throw error(.controlCharacter) }
                if take(92) {
                    switch self.byte {
                    case 34?, 47?, 92?, 98?, 102?, 110?, 114?, 116?:
                        index += 1
                    case 117?:
                        index += 1
                        for _ in 0..<4 {
                            guard let digit = self.byte, (48...57).contains(digit) ||
                                  (65...70).contains(digit) || (97...102).contains(digit) else {
                                throw error(.escape)
                            }
                            index += 1
                        }
                    default: throw error(.escape)
                    }
                } else {
                    index += 1
                }
            }
            throw error(.unterminatedString)
        }

        private var digit: Bool { byte.map { (48...57).contains($0) } ?? false }

        private mutating func number() throws {
            _ = take(45)
            if take(48) {
                if digit { throw error(.number) }
            } else {
                try digits()
            }
            if take(46) { try digits() }
            if take(101) || take(69) {
                _ = take(43) || take(45)
                try digits()
            }
        }

        private mutating func digits() throws {
            guard digit else { throw error(.number) }
            repeat {
                index += 1
                try checkCancellation()
            } while digit
        }

        private mutating func checkCancellation() throws {
            if index >= nextCancellationCheck {
                try Task.checkCancellation()
                nextCancellationCheck = index + 65_536
            }
        }

        private mutating func lineBreak(depth: Int) throws {
            guard let indent else { return }
            let count = depth * indent.count + lineEnding.count
            try checkOutput(additional: count)
            output.append(contentsOf: lineEnding)
            if !indent.isEmpty {
                for _ in 0..<depth { output.append(contentsOf: indent) }
            }
        }

        private mutating func append(_ byte: UInt8) throws {
            try checkOutput(additional: 1)
            output.append(byte)
        }

        private mutating func appendInput(_ start: Int) throws {
            try checkOutput(additional: index - start)
            output.append(contentsOf: input[start..<index])
        }

        private func checkOutput(additional: Int) throws {
            if indent != nil, additional > Self.prettyOutputLimit - output.count {
                throw OutputError.tooLarge
            }
        }

        private func error(_ reason: SyntaxError.Reason) -> SyntaxError {
            var line = 1
            var column = 1
            var previousCR = false
            for byte in input[..<index] {
                switch byte {
                case 13:
                    line += 1
                    column = 1
                case 10:
                    if !previousCR { line += 1 }
                    column = 1
                case 128...191: break // A UTF-8 continuation byte adds no UTF-16 column.
                case 240...255: column += 2
                default: column += 1
                }
                previousCR = byte == 13
            }
            return SyntaxError(reason: reason, line: line, column: column)
        }
    }
}
