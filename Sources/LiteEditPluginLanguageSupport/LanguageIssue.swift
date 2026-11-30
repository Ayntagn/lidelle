import AppKit
import LiteEditPluginAPI
import LiteEditWorkspaceUI
import LiteEditLSP

package enum LanguageIssue {
    package static func message(_ error: Error) -> String {
        switch error {
        case let error as LSPConnectionError:
            switch error {
            case .invalidFrame: return L10n.text("The language server sent an invalid JSON-RPC frame.")
            case let .disconnected(output):
                guard let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return L10n.text("The language server disconnected.")
                }
                return output
            case let .timedOut(method): return L10n.format("The language server timed out waiting for %@.", method)
            case .invalidPosition: return L10n.text("This position is outside a valid UTF-16 line range.")
            case .executableNotFound: return L10n.text("Language server unavailable. Set its executable path in Settings.")
            case .unsupportedDocument: return L10n.text("Open a saved source file with an enabled language server.")
            case .staleDocument: return L10n.text("The document changed while the request was running.")
            case .unsupportedCapability: return L10n.text("The language server does not support this request.")
            case let .positionEncoding(value):
                return L10n.format("The language server selected unsupported position encoding %@.", value)
            case let .response(_, output): return output
            }
        default: return LocalizedIssue.message(error)
        }
    }

    @MainActor
    package static func alert(_ error: Error) -> NSAlert {
        LocalizedIssue.alert(error, message: message(error))
    }
}
