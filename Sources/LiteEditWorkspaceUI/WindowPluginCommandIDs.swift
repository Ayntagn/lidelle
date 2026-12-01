import LiteEditCore

extension CommandID {
    package static let closeTab = CommandID("closeTab")
    package static let save = CommandID("save")
    package static let saveAs = CommandID("saveAs")
    package static let commandPalette = CommandID("commandPalette")
    package static let installCLI = CommandID("installCLI")
    package static let toggleMarkdownPreview = CommandID("toggleMarkdownPreview")
    package static let toggleGitBlame = CommandID("toggleGitBlame")
    package static let openSVGSource = CommandID("openSVGSource")
    package static let openSVGPreview = CommandID("openSVGPreview")
    package static let mediaZoomIn = CommandID("mediaZoomIn")
    package static let mediaZoomOut = CommandID("mediaZoomOut")
    package static let mediaZoomFit = CommandID("mediaZoomFit")
}

extension CommandID {
    package static let gitRefresh = CommandID("git.refresh")
    package static let gitAllChanges = CommandID("git.allChanges")
    package static let gitNextChangedFile = CommandID("git.nextChangedFile")
    package static let gitPreviousChangedFile = CommandID("git.previousChangedFile")
    package static let gitStageAll = CommandID("git.stageAll")
    package static let gitUnstageAll = CommandID("git.unstageAll")
    package static let gitCommit = CommandID("git.commit")
    package static let gitSwitchBranch = CommandID("git.switchBranch")
    package static let gitStashChanges = CommandID("git.stashChanges")
    package static let gitPopLatestStash = CommandID("git.popLatestStash")
    package static let gitViewStashes = CommandID("git.viewStashes")
}

extension CommandID {
    package static let goToDefinition = CommandID("language.definition")
    package static let findReferences = CommandID("language.references")
    package static let showIncomingCalls = CommandID("language.callHierarchy.incoming")
    package static let showOutgoingCalls = CommandID("language.callHierarchy.outgoing")
    package static let showSupertypes = CommandID("language.typeHierarchy.supertypes")
    package static let showSubtypes = CommandID("language.typeHierarchy.subtypes")
    package static let hoverDocumentation = CommandID("language.hover")
    package static let showOutline = CommandID("language.outline")
    package static let documentSymbolPicker = CommandID("language.documentSymbols")
    package static let signatureHelp = CommandID("language.signatureHelp")
    package static let completeCode = CommandID("language.complete")
    package static let showDiagnostics = CommandID("language.diagnostics")
    package static let workspaceSymbols = CommandID("language.workspaceSymbols")
    package static let renameSymbol = CommandID("language.rename")
    package static let formatDocument = CommandID("language.format")
    package static let codeActions = CommandID("language.codeActions")
    package static let toggleInlayHints = CommandID("language.toggleInlayHints")
    package static let configureGopls = CommandID("language.configureGopls")
    package static let startLanguageServer = CommandID("language.startServer")
    package static let stopLanguageServer = CommandID("language.stopServer")
    package static let restartLanguageServer = CommandID("language.restartServer")

    package var requiresLanguageServer: Bool {
        switch self {
        case .goToDefinition, .findReferences, .hoverDocumentation, .renameSymbol, .codeActions,
             .workspaceSymbols, .signatureHelp, .completeCode:
            return true
        case .showIncomingCalls, .showOutgoingCalls, .showSupertypes, .showSubtypes,
             .startLanguageServer, .stopLanguageServer, .restartLanguageServer:
            return true
        default:
            return false
        }
    }
}

extension CommandID {
    package static let prettyPrintJSON = CommandID("prettyPrintJSON")
    package static let minifyJSON = CommandID("minifyJSON")
    package static let previewTable = CommandID("previewTable")
}
