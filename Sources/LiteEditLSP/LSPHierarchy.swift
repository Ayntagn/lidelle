import Foundation
import LiteEditCore

// LSP 3.17 hierarchy items keep server-owned data for follow-up requests.
package struct LSPCallHierarchyItem: Codable, Equatable, Sendable {
    package let name: String
    package let kind: Int
    package let tags: [Int]?
    package let detail: String?
    package let uri: String
    package let range: LSPRange
    package let selectionRange: LSPRange
    package let data: JSONValue?
}

package struct LSPCallHierarchyIncomingCall: Codable, Equatable, Sendable {
    package let from: LSPCallHierarchyItem
    package let fromRanges: [LSPRange]
}

package struct LSPCallHierarchyOutgoingCall: Codable, Equatable, Sendable {
    package let to: LSPCallHierarchyItem
    package let fromRanges: [LSPRange]
}

package struct LSPTypeHierarchyItem: Codable, Equatable, Sendable {
    package let name: String
    package let kind: Int
    package let tags: [Int]?
    package let detail: String?
    package let uri: String
    package let range: LSPRange
    package let selectionRange: LSPRange
    package let data: JSONValue?
}

extension LSPConnection {
    func prepareCallHierarchy(document: Document, offset: Int) async throws -> [LSPCallHierarchyItem] {
        try await request("textDocument/prepareCallHierarchy", document: document, offset: offset) ?? []
    }

    func incomingCalls(item: LSPCallHierarchyItem) async throws -> [LSPCallHierarchyIncomingCall] {
        try await hierarchy("callHierarchy/incomingCalls", item: item, uri: item.uri)
    }

    func outgoingCalls(item: LSPCallHierarchyItem) async throws -> [LSPCallHierarchyOutgoingCall] {
        try await hierarchy("callHierarchy/outgoingCalls", item: item, uri: item.uri)
    }

    func prepareTypeHierarchy(document: Document, offset: Int) async throws -> [LSPTypeHierarchyItem] {
        try await request("textDocument/prepareTypeHierarchy", document: document, offset: offset) ?? []
    }

    func supertypes(item: LSPTypeHierarchyItem) async throws -> [LSPTypeHierarchyItem] {
        try await hierarchy("typeHierarchy/supertypes", item: item, uri: item.uri)
    }

    func subtypes(item: LSPTypeHierarchyItem) async throws -> [LSPTypeHierarchyItem] {
        try await hierarchy("typeHierarchy/subtypes", item: item, uri: item.uri)
    }

    private func hierarchy<T: Decodable & Sendable>(_ method: String, item: some Encodable, uri: String) async throws -> [T] {
        try await request(method, params: .object(["item": try .from(item)]), uri: uri) ?? []
    }
}
