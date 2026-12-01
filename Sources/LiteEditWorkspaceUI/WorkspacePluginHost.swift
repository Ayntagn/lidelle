import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI

/// Window services available to shipped plugins. A plugin keeps the host weakly
/// and uses its activation's PluginHost for contributions with scoped lifetimes.
@MainActor
package protocol WorkspacePluginHost: AnyObject {
    var window: NSWindow? { get }
    var documents: DocumentStore { get }
    var workspace: WorkspaceService { get }
    var settings: ModuleSettingsStore { get }
    var commands: CommandRegistry { get }
    var themeManager: ThemeManager { get }
    var editorLayout: EditorPaneTree { get }
    var activeEditor: EditorViewController { get }
    var focusedPane: EditorPaneViewController { get }
    var panes: [PaneID: EditorPaneViewController] { get }
    var showingDiff: Bool { get }
    var showsMediaPreview: Bool { get }
    var showsWelcome: Bool { get }
    var isClosing: Bool { get }
    var canSaveCurrentDocument: Bool { get }
    var displayedLocation: NavigationHistory.Location? { get }
    var inspectorSection: InspectorViewController.Section { get }
    var isInspectorVisible: Bool { get }
    var drawerDiagnosticMenu: BottomDrawerViewController.DiagnosticMenu? { get set }
    var floatingPickers: FloatingPickerCoordinator { get }
    var canStopLanguageServer: Bool { get }
    var canInspectInlineBlame: Bool { get }

    var canShowReviewWindow: Bool { get }
    func showReview(_ request: ReviewRequest, from source: NSView?)
    func reviewActiveDocument()
    func peekReviewDefinition(in editor: EditorViewController, at offset: Int)
    func promoteReviewLocation(_ location: ReviewLocation) throws -> Bool
    func saveReviewDocument(in editor: EditorViewController, chooseLocation: Bool)
    func canFormatReviewDocument(in editor: EditorViewController) -> Bool
    func formatReviewDocument(in editor: EditorViewController)

    func openFileInPane(_ url: URL, inNewTab: Bool) throws -> Document
    func openLanguageLocation(_ location: DocumentLocation)
    func openFolderDirect(_ url: URL)
    func newDocument()
    func focusPane(_ id: PaneID, moveResponder: Bool)
    func focusEditorResponder()
    func setDiffVisible(_ visible: Bool)
    func presentDiff(_ title: String, viewer: DiffViewerViewController)
    func dismissDiff(_ viewer: DiffViewerViewController)
    func setInspectorVisible(_ visible: Bool)
    func showInspectorOutline()
    func updateInspectorSymbol(_ symbol: InspectorViewController.Symbol?)
    func logActivity(_ message: String)
    func recordJump(from origin: NavigationHistory.Location?)
    func showSidebarPanel(_ panel: SidebarPanel)
    func runGitCommand(_ command: CommandID)
    func runLanguageCommand(_ command: CommandID, offset: Int?)
    func runStructuredDataCommand(_ command: CommandID)
    func refreshCommands()
    func scheduleSessionSave()
    func hideFindBar()
    func updateActiveStatusLanguage()
    func refreshInlineBlame(line: Int?, force: Bool)
    func updateBranch(_ branch: String?)
    func updateLanguageServer(_ status: String?, rows: [BottomDrawerViewController.Diagnostic], errors: Int, warnings: Int)
    func applyWorkspaceChanges(_ changes: WorkspacePathChanges)
    func supportsTextLocation(at url: URL) -> Bool
    func openEditableSource(at url: URL, document: Document) throws
    func applyFormatting(to document: Document, in editor: EditorViewController, named action: String,
                         edits: @escaping @MainActor () async throws -> [EditorTextEdit]) -> Task<Void, Never>
}
