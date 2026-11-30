import LiteEditCore
import LiteEditPluginAPI

@MainActor
package protocol SourceControlPlugin: EditorPlugin {
    var canToggleGitBlame: Bool { get }
    var showsGitBlame: Bool { get }
    var canInspectInlineBlame: Bool { get }
    var gitBranchPicker: QuickOpenPanel? { get }

    func dismissPicker()
    func run(_ command: CommandID, pickerIntent: FloatingPickerCoordinator.Intent?)
    func openGutterDiff(in paneID: PaneID, line: Int)
    func refreshInlineBlame(line: Int?, force: Bool)
    func updateContext(force: Bool)
}

extension CommandID {
    package static let toggleInlineBlame = CommandID("git.inlineBlame.toggle")
    package static let inspectInlineBlame = CommandID("git.inlineBlame.inspect")
}
