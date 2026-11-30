import CTreeSitter
import Foundation

enum TreeSitterPredicate {
    case equals(UInt32, String)
    case matches(UInt32, NSRegularExpression)

    static func compile(_ query: OpaquePointer, pattern: UInt32) throws -> [Self] {
        var count: UInt32 = 0
        let steps = ts_query_predicates_for_pattern(query, pattern, &count)
        guard let steps, count > 0 else { return [] }
        var predicates: [Self] = []
        var start = 0
        for end in 0..<Int(count) where steps[end].type == TSQueryPredicateStepTypeDone {
            defer { start = end + 1 }
            let name = string(query, id: steps[start].value_id)
            // The bundled JavaScript query uses this to exclude shadowed
            // built-ins. With no locals query, captures are eligible as nonlocal.
            if name == "is-not?", end - start == 2,
               string(query, id: steps[start + 1].value_id) == "local" { continue }
            guard end - start == 3, steps[start + 1].type == TSQueryPredicateStepTypeCapture,
                  steps[start + 2].type == TSQueryPredicateStepTypeString else {
                throw TreeSitterError.unsupportedPredicate(name)
            }
            let capture = steps[start + 1].value_id
            let value = string(query, id: steps[start + 2].value_id)
            switch name {
            case "eq?": predicates.append(.equals(capture, value))
            case "match?": predicates.append(.matches(capture, try NSRegularExpression(pattern: value)))
            default: throw TreeSitterError.unsupportedPredicate(name)
            }
        }
        return predicates
    }

    private static func string(_ query: OpaquePointer, id: UInt32) -> String {
        var length: UInt32 = 0
        guard let pointer = ts_query_string_value_for_id(query, id, &length) else { return "" }
        let bytes = UnsafeRawBufferPointer(start: pointer, count: Int(length))
        return String(decoding: bytes, as: UTF8.self)
    }

    func matches(_ captures: UnsafeBufferPointer<TSQueryCapture>, in text: NSString) -> Bool {
        let id: UInt32
        switch self {
        case let .equals(capture, _), let .matches(capture, _): id = capture
        }
        return captures.lazy.filter { $0.index == id }.allSatisfy { capture in
            let range = utf16Range(of: capture.node)
            switch self {
            case let .equals(_, expected):
                return text.compare(expected, options: .literal, range: range) == .orderedSame
            case let .matches(_, regex):
                let value = text.substring(with: range)
                return regex.firstMatch(in: value, range: NSRange(location: 0, length: range.length)) != nil
            }
        }
    }
}
