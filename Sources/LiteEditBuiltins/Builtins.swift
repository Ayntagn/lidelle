import AppKit
import LiteEditCore
import LiteEditPluginAPI
import LiteEditWorkspaceUI

#if LiteEditPluginProjectSearch
import LiteEditPluginProjectSearch
#endif
#if LiteEditPluginExplorer
import LiteEditPluginExplorer
#endif
#if LiteEditPluginMediaPreview
import LiteEditPluginMediaPreview
#endif
#if LiteEditPluginShell
import LiteEditPluginShell
#endif
#if LiteEditPluginSourceControl
import LiteEditPluginSourceControl
#endif
#if LiteEditPluginLanguageSupport
import LiteEditPluginLanguageSupport
#endif

@MainActor
package enum Builtins {
    package static func descriptors(for window: any WorkspacePluginHost) -> [PluginDescriptor] {
        var result: [PluginDescriptor] = []
        #if LiteEditPluginProjectSearch
        result.append(SearchModule.descriptor(for: window))
        #endif
        #if LiteEditPluginExplorer
        result.append(WorkspaceExplorerPlugin.descriptor(for: window))
        #endif
        #if LiteEditPluginMediaPreview
        result.append(WorkspaceMediaPlugin.descriptor(for: window))
        #endif
        #if LiteEditPluginShell
        result.append(WorkspaceShellPlugin.descriptor(for: window))
        #endif
        #if LiteEditPluginSourceControl
        result.append(SourceControlModule.descriptor(for: window))
        #endif
        #if LiteEditPluginLanguageSupport
        result.append(LanguageSupportWindowPlugin.descriptor(for: window))
        #endif
        return result
    }

    package static func previewRoute(for url: URL) -> PreviewFileRoute? {
        #if LiteEditPluginMediaPreview
        return WorkspaceMediaPlugin.route(url)
        #else
        return nil
        #endif
    }

    package static func supportsLanguageAutomation(_ document: Document, settings: ModuleSettingsStore) -> Bool {
        #if LiteEditPluginLanguageSupport
        return LanguageSupportWindowPlugin.shouldActivate(for: document, settings: settings)
        #else
        return false
        #endif
    }

    package static func canRunLanguageCommand(_ command: CommandID, in window: any WorkspacePluginHost) -> Bool {
        #if LiteEditPluginLanguageSupport
        return LanguageSupportWindowPlugin.canRun(command, in: window)
        #else
        return false
        #endif
    }

    package static func formatCurrentDocument(in window: any WorkspacePluginHost) -> Task<Void, Never>? {
        #if LiteEditPluginLanguageSupport
        return LanguageSupportWindowPlugin.formatCurrentDocument(in: window)
        #else
        return nil
        #endif
    }

    package struct MenuAction {
        package let descriptor: CommandDescriptor
        package let modifiers: NSEvent.ModifierFlags
    }

    package enum LanguageMenu {
        case main, callHierarchy, typeHierarchy
    }

    package static func languageActions(_ group: LanguageMenu) -> [MenuAction] {
        #if LiteEditPluginLanguageSupport
        let actions: [LanguageSupportModule.Action]
        switch group {
        case .main: actions = LanguageSupportModule.actions
        case .callHierarchy: actions = LanguageSupportModule.callHierarchyActions
        case .typeHierarchy: actions = LanguageSupportModule.typeHierarchyActions
        }
        return actions.map { MenuAction(descriptor: $0.descriptor, modifiers: $0.modifiers) }
        #else
        return []
        #endif
    }

    package static var gitActions: [CommandDescriptor] {
        #if LiteEditPluginSourceControl
        return SourceControlModule.actions + [.inlineBlameToggle, .inlineBlameInspect]
        #else
        return []
        #endif
    }

    package static var structuredDataActions: [CommandDescriptor] {
        #if LiteEditPluginMediaPreview
        return [StructuredDataCommands.pretty, StructuredDataCommands.minify, StructuredDataCommands.table]
        #else
        return []
        #endif
    }
}
