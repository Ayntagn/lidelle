import Foundation

package enum LSPPositionEncoding: String, Sendable {
    case utf16 = "utf-16"
    case utf8 = "utf-8"
}

package enum LSPFeature: String, Sendable {
    case hover = "hoverProvider"
    case definition = "definitionProvider"
    case references = "referencesProvider"
    case rename = "renameProvider"
    case completion = "completionProvider"
    case signatureHelp = "signatureHelpProvider"
    case codeAction = "codeActionProvider"
    case documentSymbol = "documentSymbolProvider"
    case workspaceSymbol = "workspaceSymbolProvider"
    case documentFormatting = "documentFormattingProvider"
    case inlayHint = "inlayHintProvider"
    case callHierarchy = "callHierarchyProvider"
    case typeHierarchy = "typeHierarchyProvider"
    case executeCommand = "executeCommandProvider"
}

package struct LSPServerCapabilities: Sendable {
    package let positionEncoding: LSPPositionEncoding
    package let signatureTriggerCharacters: [String]
    package let signatureRetriggerCharacters: [String]
    package let completionTriggerCharacters: [String]
    let sync: LSPDocumentSync.Options
    let semanticLegend: LSPSemanticTokensLegend?
    let resolvesCodeActions: Bool
    private let providers: JSONValue

    init(_ providers: JSONValue) throws {
        self.providers = providers
        let encoding = providers["positionEncoding"]?.string ?? "utf-16"
        guard let positionEncoding = LSPPositionEncoding(rawValue: encoding.lowercased()) else {
            throw LSPConnectionError.positionEncoding(encoding)
        }
        self.positionEncoding = positionEncoding
        sync = .init(providers["textDocumentSync"])
        signatureTriggerCharacters = providers["signatureHelpProvider"]?["triggerCharacters"]?.array?.compactMap(\.string) ?? []
        signatureRetriggerCharacters = providers["signatureHelpProvider"]?["retriggerCharacters"]?.array?.compactMap(\.string) ?? []
        completionTriggerCharacters = providers["completionProvider"]?["triggerCharacters"]?.array?.compactMap(\.string) ?? []
        let semantic = providers["semanticTokensProvider"]
        if Self.enabled(semantic?["full"]) {
            semanticLegend = try semantic?["legend"]?.decode(LSPSemanticTokensLegend.self)
        } else {
            semanticLegend = nil
        }
        resolvesCodeActions = providers["codeActionProvider"]?["resolveProvider"] == .bool(true)
    }

    package func supports(_ feature: LSPFeature) -> Bool { Self.enabled(providers[feature.rawValue]) }

    private static func enabled(_ provider: JSONValue?) -> Bool {
        switch provider {
        case .bool(true), .object: return true
        default: return false
        }
    }
}
