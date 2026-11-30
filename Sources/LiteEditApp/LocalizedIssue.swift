import AppKit
import LiteEditCore
import LiteEditGit
import LiteEditLSP

enum LocalizedIssue {
    static func message(_ error: Error) -> String {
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
        case let error as GitError:
            switch error {
            case .executableNotFound: return L10n.text("Git could not be found.")
            case let .launchFailed(executable, output): return append(output, to: L10n.format("Could not run %@.", executable))
            case let .ioFailed(output): return append(output, to: L10n.text("Could not read or write Git command data."))
            case let .commandFailed(arguments, status, stderr):
                if arguments.prefix(2).elementsEqual(["stash", "pop"]), stderr.contains("No stash entries found.") {
                    return L10n.text("No stashes to pop.")
                }
                return stderr.isEmpty ? L10n.format("Git %@ exited with status %d.", arguments.first ?? "", status) : stderr
            case let .malformedOutput(output): return append(L10n.text(output), to: L10n.text("Could not read Git output."))
            case .watcherFailed: return L10n.text("Could not watch the Git repository for changes.")
            case .cancelled: return L10n.text("The Git command was cancelled.")
            }
        case let error as GitDiffError:
            switch error {
            case let .malformedHunk(header): return L10n.format("Invalid Git diff hunk: %@", header)
            case .invalidHunk: return L10n.text("The selected Git diff hunk is unavailable.")
            case .invalidLineSelection: return L10n.text("Select one or more added or deleted lines from this hunk.")
            case .missingFilePath: return L10n.text("The Git diff is missing its file path.")
            case let .filePathMismatch(path): return L10n.format("The Git diff hunk does not belong to %@.", path)
            }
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
        default: return error.localizedDescription
        }
    }

    @MainActor
    static func alert(_ error: Error) -> NSAlert {
        let message = message(error)
        guard message != error.localizedDescription else { return NSAlert(error: error) }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        if let suggestion = (error as NSError).localizedRecoverySuggestion { alert.informativeText = suggestion }
        alert.addButton(withTitle: L10n.text("OK"))
        return alert
    }

    private static func append(_ output: String, to message: String) -> String {
        output.isEmpty ? message : message + " " + output
    }
}
