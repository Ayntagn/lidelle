import LiteEditPluginAPI
import AppKit
import LiteEditCore

package enum LocalizedIssue {
    package static func message(_ error: Error) -> String {
        switch error {
        case let error as WorkspaceFileError:
            switch error {
            case .invalidName: return L10n.text("Enter a valid file or folder name.")
            case .outsideWorkspace: return L10n.text("Choose a location in the open workspace.")
            case let .alreadyExists(name): return L10n.format("An item named %@ already exists.", name)
            }
        case let error as DocumentDiskConflict:
            return L10n.format("%@ changed on disk.", error.fileName)
        case let error as JSONFormatter.SyntaxError:
            return L10n.format("Invalid JSON at line %ld, column %ld. %@", error.line, error.column,
                               L10n.text(error.reason.rawValue))
        case is JSONFormatter.OutputError:
            return L10n.text("The formatted JSON exceeds the output limit.")
        case let error as DelimitedTableParser.ParseError:
            return L10n.format("Invalid table data at row %ld, column %ld.", error.row, error.column)
        case let error as ExternalFormatterService.Failure:
            switch error {
            case let .unavailable(tools): return L10n.format("Formatter unavailable. Install or configure %@.", tools)
            case .timedOut: return L10n.text("The formatter exceeded its time limit.")
            case .outputLimit: return L10n.text("The formatter exceeded its output limit.")
            case .invalidUTF8: return L10n.text("The formatter returned invalid UTF-8.")
            case let .unsuccessful(status, output):
                return append(output, to: L10n.format("Formatter exited with status %d.", status))
            }
        default: return error.localizedDescription
        }
    }

    @MainActor
    package static func alert(_ error: Error, message presentedMessage: String? = nil) -> NSAlert {
        let message = presentedMessage ?? message(error)
        guard message != error.localizedDescription else { return NSAlert(error: error) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if let suggestion = (error as NSError).localizedRecoverySuggestion { alert.informativeText = suggestion }
        alert.addButton(withTitle: L10n.text("OK"))
        return alert
    }

    package static func append(_ output: String, to message: String) -> String {
        output.isEmpty ? message : message + " " + output
    }
}
