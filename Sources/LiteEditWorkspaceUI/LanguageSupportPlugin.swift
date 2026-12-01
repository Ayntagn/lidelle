import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI

@MainActor
package protocol LanguageSupportPlugin: EditorPlugin {
    var canStopLanguageServer: Bool { get }
    var hasRunningLanguageServers: Bool { get }
    var activeLanguageServerStatus: String? { get }
    func shutdownIdleServers()
    func run(_ command: CommandID, offset: Int?, pickerIntent: FloatingPickerCoordinator.Intent?)
    func formatCurrentDocument() -> Task<Void, Never>?
    func formatReviewDocument(in editor: EditorViewController)
    func configureDefinitionClick(for pane: EditorPaneViewController)
    func peekDefinition(in editor: EditorViewController, offset: Int)
    func refreshInspector()
    func documentSymbols(for document: Document) -> [DocumentSymbol]?
    func hoverIfReady(_ request: EditorHoverRequest) async -> EditorHoverInfo?
    func cursorMoved()
    func dismissPicker()
    func updatePickerSurface()
}
