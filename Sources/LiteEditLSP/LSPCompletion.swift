import Foundation

package struct LSPCompletionItem: Codable, Sendable {
    package let label: String
    package let detail: String?
    package let insertText: String?
    package let insertTextFormat: Int?
    package let sortText: String?
    package let filterText: String?
    package let kind: Int?
    package let textEdit: LSPCompletionTextEdit?
    package let additionalTextEdits: [LSPTextEdit]?
}

package struct LSPCompletionTextEdit: Codable, Sendable {
    private let range: LSPRange?
    package let insert: LSPRange?
    package let replace: LSPRange?
    package let newText: String

    package var insertionRange: LSPRange? { insert ?? range }
    package var replacementRange: LSPRange? { replace ?? range }
}

struct LSPCompletionResult: Decodable, Sendable {
    let items: [LSPCompletionItem]

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let items = try? value.decode([LSPCompletionItem].self) {
            self.items = items
        } else {
            items = try value.decode(CompletionList.self).items
        }
    }

    private struct CompletionList: Decodable { let items: [LSPCompletionItem] }
}
