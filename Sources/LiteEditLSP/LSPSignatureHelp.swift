import Foundation

package struct LSPSignatureHelp: Codable, Equatable, Sendable {
    package let signatures: [LSPSignatureInformation]
    package let activeSignature: Int?
    package let activeParameter: Int?

    package var selectedSignature: LSPSignatureInformation? {
        let index = activeSignature ?? 0
        return signatures.indices.contains(index) ? signatures[index] : signatures.first
    }

    package var activeParameterRange: NSRange? {
        guard let signature = selectedSignature else { return nil }
        let parameters = signature.parameters ?? []
        guard !parameters.isEmpty else { return nil }
        let requested = signature.activeParameter ?? activeParameter ?? 0
        let index = parameters.indices.contains(requested) ? requested : 0
        let label = signature.label as NSString
        let opener = label.range(of: "(")
        var start = opener.location == NSNotFound ? 0 : NSMaxRange(opener)
        for previous in parameters[..<index] {
            if let range = previous.label.range(in: label, after: start) { start = NSMaxRange(range) }
        }
        return parameters[index].label.range(in: label, after: start)
    }
}

package struct LSPSignatureInformation: Codable, Equatable, Sendable {
    package let label: String
    package let documentation: JSONValue?
    package let parameters: [LSPParameterInformation]?
    package let activeParameter: Int?

    package var documentationText: String? { documentation?.string ?? documentation?["value"]?.string }
}

package struct LSPParameterInformation: Codable, Equatable, Sendable {
    package let label: LSPParameterLabel
    package let documentation: JSONValue?
}

package enum LSPParameterLabel: Codable, Equatable, Sendable {
    case text(String)
    case offsets(start: Int, end: Int)

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(String.self) {
            self = .text(value)
        } else {
            let values = try container.decode([Int].self)
            guard values.count == 2 else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected two label offsets.")
            }
            self = .offsets(start: values[0], end: values[1])
        }
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let value): try container.encode(value)
        case .offsets(let start, let end): try container.encode([start, end])
        }
    }

    func range(in text: NSString, after offset: Int) -> NSRange? {
        switch self {
        case .text(let value):
            guard !value.isEmpty else { return nil }
            let suffix = NSRange(location: offset, length: text.length - offset)
            let local = text.range(of: value, options: [], range: suffix)
            let range = local.location == NSNotFound ? text.range(of: value) : local
            return range.location == NSNotFound ? nil : range
        case .offsets(let start, let end):
            guard start >= 0, end > start, end <= text.length else { return nil }
            let lowSurrogates: ClosedRange<UInt16> = 0xDC00...0xDFFF
            guard !lowSurrogates.contains(text.character(at: start)),
                  end == text.length || !lowSurrogates.contains(text.character(at: end)) else { return nil }
            return NSRange(location: start, length: end - start)
        }
    }
}
