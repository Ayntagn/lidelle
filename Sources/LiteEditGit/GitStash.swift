import Foundation

public struct GitStashEntry: Equatable, Sendable {
    public let ref: String
    public let branch: String?
    public let message: String
    public let date: Date
    public let oid: String

    static func parse(_ data: Data) throws -> [GitStashEntry] {
        guard !data.isEmpty else { return [] }
        let fields = data.dropLast().split(separator: 0, omittingEmptySubsequences: false)
        guard data.last == 0, fields.count.isMultiple(of: 4) else {
            throw GitError.malformedOutput("Invalid stash record.")
        }
        return try stride(from: 0, to: fields.count, by: 4).map { index in
            let ref = String(decoding: fields[index], as: UTF8.self)
            let oid = String(decoding: fields[index + 1], as: UTF8.self)
            let subject = String(decoding: fields[index + 3], as: UTF8.self)
            guard isOID(oid), let timestamp = Int64(String(decoding: fields[index + 2], as: UTF8.self)) else {
                throw GitError.malformedOutput("Invalid stash record.")
            }
            try validate(ref: ref)
            let (branch, message) = unpack(subject)
            return GitStashEntry(ref: ref, branch: branch, message: message,
                                 date: Date(timeIntervalSince1970: Double(timestamp)), oid: oid)
        }
    }

    static func validate(ref: String, allowOID: Bool = false) throws {
        if ref == "stash" || (allowOID && isOID(ref)) { return }
        if ref.hasPrefix("stash@{"), ref.hasSuffix("}") {
            let index = ref.utf8.dropFirst(7).dropLast()
            if !index.isEmpty, index.allSatisfy({ (48...57).contains($0) }) { return }
        }
        throw GitError.malformedOutput("Invalid stash reference.")
    }

    private static func unpack(_ subject: String) -> (String?, String) {
        let prefix: String
        if subject.hasPrefix("On ") { prefix = "On " }
        else if subject.hasPrefix("WIP on ") { prefix = "WIP on " }
        else { return (nil, subject) }

        let detail = subject.dropFirst(prefix.count)
        guard let separator = detail.range(of: ": ") else { return (nil, subject) }
        let branch = detail[..<separator.lowerBound]
        return (branch == "(no branch)" ? nil : String(branch), String(detail[separator.upperBound...]))
    }

    private static func isOID(_ value: String) -> Bool {
        (value.utf8.count == 40 || value.utf8.count == 64) && GitHistory.isHex(value)
    }
}
