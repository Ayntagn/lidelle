import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditGit

@MainActor
package enum GitBranchPicker {
    package enum Selection: Sendable {
        case existing(GitBranch)
        case create(String)
    }

    package static func source(branches: [GitBranch], select: @escaping (Selection) -> Void) -> QuickOpenPanel.Source {
        let entries = branches.map { branch in
            let detail = branch.isCurrent ? L10n.text("Current Branch")
                : branch.isRemote ? L10n.text("Switch to a local tracking branch") : ""
            return QuickOpenPanel.Result(title: branch.name, detail: detail,
                icon: .init(symbol: branch.isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch"),
                open: { select(.existing(branch)) })
        }
        return .local(placeholder: L10n.text("Search branches…"), emptyMessage: L10n.text("No matching branches.")) { query in
            let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
            var results = QuickOpenPanel.filteredResults(entries, query: name)
            if GitBranch.canCreate(named: name), !branches.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) {
                results.append(.init(title: L10n.format("Create branch '%@'", name),
                                     detail: L10n.text("Create and switch to this branch"),
                                     icon: .init(symbol: "plus.circle"), open: { select(.create(name)) }))
            }
            return results
        }
    }
}
