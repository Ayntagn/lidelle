import AppKit
import LiteEditPluginAPI
import LiteEditWorkspaceUI
import LiteEditGit

package enum GitIssue {
    package static func message(_ error: Error) -> String {
        switch error {
        case let error as GitError:
            switch error {
            case .executableNotFound: return L10n.text("Git could not be found.")
            case let .launchFailed(executable, output): return LocalizedIssue.append(output, to: L10n.format("Could not run %@.", executable))
            case let .ioFailed(output): return LocalizedIssue.append(output, to: L10n.text("Could not read or write Git command data."))
            case let .commandFailed(arguments, status, stderr):
                if arguments.prefix(2).elementsEqual(["stash", "pop"]), stderr.contains("No stash entries found.") {
                    return L10n.text("No stashes to pop.")
                }
                return stderr.isEmpty ? L10n.format("Git %@ exited with status %d.", arguments.first ?? "", status) : stderr
            case let .malformedOutput(output): return LocalizedIssue.append(L10n.text(output), to: L10n.text("Could not read Git output."))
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
        default: return LocalizedIssue.message(error)
        }
    }

    @MainActor
    package static func alert(_ error: Error) -> NSAlert {
        LocalizedIssue.alert(error, message: message(error))
    }
}
