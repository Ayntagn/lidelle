import Foundation
import LiteEditCore
import LiteEditEditor

struct DocumentFormatter {
    typealias ServerProvider = @MainActor () async throws -> [EditorTextEdit]?

    @MainActor
    func edits(
        for document: Document, workspace: URL?, overrides: [ExternalFormatterService.Tool: String],
        serverProvider: ServerProvider? = nil
    ) async throws -> [EditorTextEdit] {
        guard document.allowsLanguageAutomation else { throw ExternalFormatterService.Failure.unavailable(document.language.displayName) }
        if let serverProvider, let edits = try await serverProvider() { return edits }
        let formatted = try await ExternalFormatterService().format(document, workspace: workspace, overrides: overrides)
        return await Task.detached(priority: .userInitiated) {
            EditorTextEdit.difference(from: document.content as NSString, to: formatted as NSString).map { [$0] } ?? []
        }.value
    }
}
