import LiteEditCore
import LiteEditPluginAPI

@MainActor
package protocol LanguageSupportPlugin: EditorPlugin {
    func run(_ command: CommandID, offset: Int?)
    func formatCurrentDocument() -> Task<Void, Never>?
    func configureDefinitionClick(for pane: EditorPaneViewController)
    func refreshInspector()
    func documentSymbols(for document: Document) -> [DocumentSymbol]?
    func cursorMoved()
    func dismissPicker()
    func updatePickerSurface()
}
