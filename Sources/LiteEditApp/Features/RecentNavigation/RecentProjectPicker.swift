import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore

enum RecentProjectPicker {
    @MainActor
    static func make(for window: NSWindow, projects: @escaping () -> [URL],
                     open: @escaping (URL) -> Void) -> QuickOpenPanel {
        QuickOpenPanel(relativeTo: window, source: .local(
            placeholder: L10n.text("Search recent projects…"),
            emptyMessage: L10n.text("No matching recent projects."),
            search: { query in
                let entries = projects().map { url in
                    QuickOpenPanel.Result(title: url.lastPathComponent,
                                          detail: (url.path as NSString).abbreviatingWithTildeInPath,
                                          icon: .folder, open: { open(url) })
                }
                return QuickOpenPanel.filteredResults(entries, query: query, includeDetail: true)
            }))
    }
}
