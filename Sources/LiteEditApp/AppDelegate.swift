import LiteEditBuiltins
import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var windowController: WindowCoordinator?
    private let commands = CommandRegistry(present: L10n.command, searchAliases: L10n.commandSearchAliases)
    private var recentMenu: NSMenu!
    private var waitingForTermination = false
    private var memoryPressureSource: DispatchSourceMemoryPressure?

    @discardableResult
    private func ensureWindowControllerReady() -> WindowCoordinator {
        if let wc = windowController { return wc }
        let wc = WindowCoordinator(commands: commands, startsWithWelcome: true)
        windowController = wc
        wc.showStartupWindow()
        return wc
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        EditorShortcuts.install(commands: commands, localize: { L10n.text($0) }, interceptKey: { [weak self] event in
            guard let controller = self?.windowController, let panel = event.window,
                  panel !== controller.window else { return false }
            return controller.reviewWindow?.handleKey(event, in: panel) == true
        }) { [weak self] in
            guard let controller = self?.windowController else { return nil }
            if let key = NSApp.keyWindow, key !== controller.window { return controller.reviewWindow?.editor(in: key) }
            return controller.commandEditor
        }
        buildMenu()
        _ = ensureWindowControllerReady()
        observeMemoryPressure()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func observeMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        memoryPressureSource = source
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let pressure = self.memoryPressureSource?.data else { return }
                self.windowController?.handleMemoryPressure(critical: pressure.contains(.critical))
            }
        }
        source.resume()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let windowController else { return .terminateNow }
        if !waitingForTermination {
            waitingForTermination = true
            Task { [weak self] in
                windowController.confirmWindowClose { approved in
                    if approved {
                        Task {
                            await windowController.prepareForTermination()
                            sender.reply(toApplicationShouldTerminate: true)
                        }
                    } else {
                        self?.waitingForTermination = false
                        sender.reply(toApplicationShouldTerminate: false)
                    }
                }
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
        windowController?.deactivateSidebarModules()
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        ensureWindowControllerReady().openExternalFile(URL(fileURLWithPath: filename))
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        var accepted = false
        for filename in filenames {
            if application(sender, openFile: filename) { accepted = true }
        }
        sender.reply(toOpenOrPrint: accepted ? .success : .failure)
    }

    // MARK: - Menu bar

    func buildMenu() {
        let main = NSMenu()

        // App menu
        let appItem = NSMenuItem(title: "Lidelle", action: nil, keyEquivalent: "")
        let appMenu = NSMenu(title: "Lidelle")
        appMenu.addItem(withTitle: L10n.text("About Lidelle"), action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(commandItem(.settings, "Lidelle Settings", ",", category: "App",
                                    keywords: ["preferences", "appearance", "themes"]) { $0.showSettings() })
        appMenu.addItem(commandItem(.installCLI, "Install 'lite' Command…", "", category: "App",
                                    keywords: ["shell", "terminal", "PATH"]) { $0.installCLI() })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.text("Quit Lidelle"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: L10n.text("File"))
        fileMenu.addItem(commandItem(.newFile, "New File", "n", category: "File") { $0.newDocument() })
        fileMenu.addItem(commandItem(.openFile, "Open…", "o", category: "File",
                                     keywords: ["open document"]) { $0.openDocument() })
        fileMenu.addItem(commandItem(.openFolder, "Open Folder…", "o", category: "File",
                                     keywords: ["project", "workspace"], modifiers: [.command, .option]) { $0.openFolder() })

        recentMenu = NSMenu(title: L10n.text("Open Recent"))
        recentMenu.delegate = self
        let recentItem = NSMenuItem(title: L10n.text("Open Recent"), action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        fileMenu.addItem(recentItem)
        fileMenu.addItem(menuItem(RecentNavigationCommand.openProject.descriptor, modifiers: [.command, .control]))
        fileMenu.addItem(menuItem(RecentNavigationCommand.welcome.descriptor))

        fileMenu.addItem(.separator())
        fileMenu.addItem(commandItem(.save, "Save", "s", category: "File") { $0.saveDocument() })
        fileMenu.addItem(commandItem(.saveAs, "Save As…", "s", category: "File",
                                     modifiers: [.command, .shift]) { $0.saveDocumentAs() })
        fileMenu.addItem(.separator())
        fileMenu.addItem(commandItem(.closeTab, "Close Tab", "w", category: "File") { $0.closeCurrentTab() })
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: L10n.text("Edit"))
        editMenu.addItem(withTitle: L10n.text("Undo"), action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: L10n.text("Redo"), action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: L10n.text("Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: L10n.text("Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: L10n.text("Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: L10n.text("Select All"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        for action in EditorShortcuts.editingMenuActions {
            editMenu.addItem(menuItem(action.descriptor, modifiers: action.modifiers))
        }
        editMenu.addItem(.separator())
        for command in Builtins.structuredDataActions where command.id != .previewTable { editMenu.addItem(menuItem(command)) }
        editItem.submenu = editMenu
        main.addItem(editItem)

        // Find menu
        let findItem = NSMenuItem()
        let findMenu = NSMenu(title: L10n.text("Find"))
        findMenu.addItem(commandItem(.find, "Find…", "f", category: "Find",
                                     keywords: ["search", "replace"]) { $0.showFind() })
        findMenu.addItem(commandItem(.replace, "Replace", "f", category: "Find",
                                     modifiers: [.command, .option]) { $0.showReplace() })
        findMenu.addItem(commandItem(.findNext, "Find Next", "g", category: "Find") { $0.findNext() })
        findMenu.addItem(commandItem(.findPrevious, "Find Previous", "g", category: "Find",
                                     modifiers: [.command, .shift]) { $0.findPrevious() })
        findMenu.addItem(commandItem(.toggleFindCase, "Toggle Case Sensitive", "c", category: "Find",
                                     modifiers: [.command, .option]) { $0.toggleFindCase() })
        findMenu.addItem(commandItem(.toggleFindRegex, "Toggle Regex", "r", category: "Find",
                                     keywords: ["regular expression"], modifiers: [.command, .option]) { $0.toggleFindRegex() })
        findMenu.addItem(.separator())
        findMenu.addItem(commandItem(.goToLine, "Go to Line…", "l", category: "Find",
                                     keywords: ["jump"]) { $0.showGoToLine() })
        findMenu.addItem(.separator())
        findMenu.addItem(commandItem(.quickOpen, "Quick Open…", "p", category: "Find",
                                     keywords: ["search files", "file picker"]) { $0.showQuickOpen() })
        findMenu.addItem(commandItem(.commandPalette, "Command Palette…", "p", category: "Find",
                                     modifiers: [.command, .shift], recordInHistory: false) { $0.showCommandPalette() })
        findItem.submenu = findMenu
        main.addItem(findItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: L10n.text("View"))
        if let action = Builtins.reviewAction { viewMenu.addItem(menuItem(action.descriptor, modifiers: action.modifiers)) }
        for action in Builtins.reviewPanelActions { viewMenu.addItem(menuItem(action.descriptor, modifiers: action.modifiers)) }
        for command in WorkspaceChromeCommand.allCases {
            viewMenu.addItem(menuItem(command.descriptor, modifiers: command.modifiers))
        }
        viewMenu.addItem(commandItem(.toggleMarkdownPreview, "Toggle Markdown Preview", "v", category: "View",
                                     modifiers: [.command, .shift]) {
            $0.toggleMarkdownPreview()
        })
        viewMenu.addItem(commandItem(.openSVGSource, "Open Source", "", category: "View",
                                     keywords: ["SVG", "XML", "CSV", "TSV"]) {
            if $0.canToggleTableSource { $0.toggleTableSource(showSource: true) }
            else { $0.toggleSVGSource(showSource: true) }
        })
        viewMenu.addItem(commandItem(.openSVGPreview, "Open SVG Preview", "", category: "View") {
            $0.toggleSVGSource(showSource: false)
        })
        if let table = Builtins.structuredDataActions.first(where: { $0.id == .previewTable }) { viewMenu.addItem(menuItem(table)) }
        viewMenu.addItem(commandItem(EditorZoom.inwards.command, "Zoom In", "=", category: "View") {
            $0.zoomView(.inwards)
        })
        viewMenu.addItem(commandItem(EditorZoom.outwards.command, "Zoom Out", "-", category: "View") {
            $0.zoomView(.outwards)
        })
        viewMenu.addItem(commandItem(EditorZoom.actualSize.command, "Actual Size", "0", category: "View",
                                     keywords: ["reset zoom", "zoom to fit"]) {
            $0.zoomView(.actualSize)
        })
        viewMenu.addItem(commandItem(.toggleGitBlame, "Git Blame", "b", category: "Git",
                                     modifiers: [.command, .shift]) { $0.toggleGitBlame() })
        viewMenu.addItem(.separator())
        for command in PaneCommand.allCases {
            viewMenu.addItem(menuItem(command.descriptor, modifiers: command.modifiers))
        }
        for command in [WorkspaceNavigationCommand.back, .forward] {
            viewMenu.addItem(menuItem(command.descriptor, modifiers: command.modifiers))
        }
        let tabsMenu = NSMenu(title: L10n.text("Editor Tabs"))
        tabsMenu.addItem(menuItem(RecentNavigationCommand.previousTab.descriptor, modifiers: .control))
        for command in WorkspaceNavigationCommand.all.dropFirst(2) {
            tabsMenu.addItem(menuItem(command.descriptor, modifiers: command.modifiers))
        }
        let tabsItem = NSMenuItem(title: tabsMenu.title, action: nil, keyEquivalent: "")
        tabsItem.submenu = tabsMenu
        viewMenu.addItem(tabsItem)
        viewMenu.addItem(.separator())
        for panel in SidebarPanel.allCases {
            viewMenu.addItem(menuItem(panel.commandDescriptor, modifiers: panel.shortcutModifiers))
        }
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let gitItem = NSMenuItem()
        let gitMenu = NSMenu(title: L10n.text("Git"))
        for command in Builtins.gitActions {
            gitMenu.addItem(menuItem(command))
        }
        gitMenu.addItem(menuItem(CommandDescriptor(id: .toggleGitBlame, title: "Git Blame")))
        gitItem.submenu = gitMenu
        if !Builtins.gitActions.isEmpty { main.addItem(gitItem) }

        let languageItem = NSMenuItem()
        let languageMenu = NSMenu(title: L10n.text("Language"))
        languageMenu.addItem(commandItem(.hoverDocumentation, "Hover Documentation", " ", category: "Language",
                                         keywords: ["signature", "definition", "documentation"], modifiers: .option) {
            $0.showHoverDocumentation()
        })
        addLanguageActions(Builtins.languageActions(.main), to: languageMenu)
        for (title, actions) in [
            (L10n.text("Show Call Hierarchy"), Builtins.languageActions(.callHierarchy)),
            (L10n.text("Show Type Hierarchy"), Builtins.languageActions(.typeHierarchy)),
        ] {
            guard !actions.isEmpty else { continue }
            let submenu = NSMenu(title: L10n.text(title))
            addLanguageActions(actions, to: submenu)
            let item = NSMenuItem(title: L10n.text(title), action: nil, keyEquivalent: "")
            item.submenu = submenu
            languageMenu.addItem(item)
        }
        languageItem.submenu = languageMenu
        main.addItem(languageItem)

        // Window menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: L10n.text("Window"))
        winMenu.addItem(withTitle: L10n.text("Minimize"), action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: L10n.text("Zoom"), action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        main.addItem(winItem)

        NSApp.mainMenu = main
        NSApp.windowsMenu = winMenu
    }

    private func addLanguageActions(_ actions: [Builtins.MenuAction], to menu: NSMenu) {
        for action in actions {
            menu.addItem(menuItem(action.descriptor, modifiers: action.modifiers))
        }
    }

    private func commandItem(_ id: CommandID, _ title: String, _ key: String,
                             category: String, keywords: [String] = [],
                             modifiers: NSEvent.ModifierFlags = .command, recordInHistory: Bool = true,
                             action: @escaping (WindowCoordinator) -> Void) -> NSMenuItem {
        let descriptor = CommandDescriptor(id: id, title: title, shortcut: key, category: category,
                                           keywords: keywords, shortcutDisplay: shortcutDisplay(key, modifiers: modifiers),
                                           isEnabled: { [weak self] in self?.isCoreCommandEnabled(id) ?? false })
        commands.register(descriptor, recordInHistory: recordInHistory) { [weak self] in
            guard let self else { return }
            self.ensureWindowControllerReady().performAfterStartup(action)
        }
        return menuItem(descriptor, modifiers: modifiers)
    }

    private func menuItem(_ descriptor: CommandDescriptor, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text(descriptor.title), action: #selector(runCommand(_:)),
                              keyEquivalent: descriptor.shortcut ?? "")
        item.keyEquivalentModifierMask = modifiers
        item.target = self
        item.representedObject = descriptor.id
        return item
    }

    @objc private func runCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? CommandID else { return }
        if id != .commandPalette, let key = windowController?.commandReviewWindow, let review = windowController?.reviewWindow,
           let allowed = review.validate(id, in: key) {
            guard allowed, !review.run(id, in: key) else { return }
        }
        if let controller = windowController {
            controller.performAfterStartup { [weak self] _ in self?.commands.execute(id) }
        } else {
            commands.execute(id)
        }
    }

    private func isCoreCommandEnabled(_ id: CommandID) -> Bool {
        guard let controller = windowController else { return true }
        switch id {
        case .toggleMarkdownPreview: return controller.canToggleMarkdownPreview
        case .toggleGitBlame: return controller.canToggleGitBlame || controller.showsGitBlame
        case .installCLI: return controller.modules.isEnabled(id: ModuleID.shell.rawValue) && controller.window?.attachedSheet == nil
        case .openSVGSource: return (controller.canToggleSVGSource || controller.canToggleTableSource) && controller.showsMediaPreview
        case .openSVGPreview: return controller.canToggleSVGSource && !controller.showsMediaPreview
        case EditorZoom.inwards.command, EditorZoom.outwards.command, EditorZoom.actualSize.command:
            return controller.canZoomView
        case .save, .saveAs: return controller.canSaveCurrentDocument
        case .find: return controller.canShowFind
        case .replace: return controller.canShowReplace
        case .findNext, .findPrevious: return controller.canNavigateFind
        case .toggleFindCase, .toggleFindRegex: return controller.canToggleFindOptions
        case .goToLine: return !controller.showsMediaPreview && controller.editorLayout.focusedDocumentID != nil
        case .hoverDocumentation: return controller.canShowHoverDocumentation
        case .closeTab: return controller.hasSelectedTab
        case .quickOpen: return controller.window?.attachedSheet == nil
        case .commandPalette: return (controller.commandReviewWindow ?? controller.window)?.attachedSheet == nil
        default: return true
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let id = menuItem.representedObject as? CommandID,
              let controller = windowController else { return true }
        let review = controller.commandReviewWindow
        if id == EditorZoom.actualSize.command {
            let fitsMedia = review == nil && controller.showsMediaPreview && controller.mediaPreview?.canZoom == true
            menuItem.title = L10n.text(fitsMedia ? "Zoom to Fit" : "Actual Size")
        }
        if id != .commandPalette, let key = review,
           let allowed = controller.reviewWindow?.validate(id, in: key) {
            return allowed && !(NSApp.currentEvent?.type == .keyDown && (key.firstResponder as? NSTextView)?.hasMarkedText() == true)
        }
        if NSApp.currentEvent?.type == .keyDown {
            if let command = PaneCommand(rawValue: id.rawValue),
               !controller.canExecutePaneCommand(command, fromKeyboardShortcut: true) { return false }
            if EditorShortcuts.hasEditorKeyboardBinding(id), !controller.editorHasFocus { return false }
            if id == .hoverDocumentation, !controller.editorHasFocus { return false }
        }
        switch id {
        case .toggleSidebar:
            menuItem.state = controller.isSidebarVisible ? .on : .off
        case .toggleInspector:
            menuItem.state = controller.isInspectorVisible ? .on : .off
        case .toggleUtilityDrawer:
            menuItem.state = controller.isDrawerVisible ? .on : .off
        case .toggleFindCase:
            menuItem.state = controller.findBar?.isCaseSensitive == true ? .on : .off
        case .toggleFindRegex:
            menuItem.state = controller.findBar?.usesRegularExpression == true ? .on : .off
        case .toggleMarkdownPreview:
            menuItem.state = controller.showsMarkdownPreview ? .on : .off
        case .toggleGitBlame:
            menuItem.state = controller.showsGitBlame ? .on : .off
        case .toggleInlineBlame:
            menuItem.state = controller.settings.inlineBlameEnabled ? .on : .off
        case .toggleInlayHints:
            menuItem.state = controller.settings.inlayHintsEnabled ? .on : .off
        default:
            break
        }
        return commands.isEnabled(id)
    }

    // MARK: - NSMenuDelegate (Open Recent)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()

        let recentFiles = RecentItems.files
        let recentFolders = RecentItems.folders

        if recentFolders.isEmpty && recentFiles.isEmpty {
            let empty = NSMenuItem(title: L10n.text("No Recent Items"), action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }

        if !recentFolders.isEmpty {
            let header = NSMenuItem(title: L10n.text("Folders"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for url in recentFolders {
                let mi = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecentFolder(_:)), keyEquivalent: "")
                mi.target = self
                mi.toolTip = url.path
                mi.representedObject = url
                mi.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
                mi.image?.size = NSSize(width: 14, height: 14)
                menu.addItem(mi)
            }
        }

        if !recentFiles.isEmpty {
            if !recentFolders.isEmpty { menu.addItem(.separator()) }
            let header = NSMenuItem(title: L10n.text("Files"), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for url in recentFiles {
                let mi = NSMenuItem(title: url.lastPathComponent, action: #selector(openRecentFile(_:)), keyEquivalent: "")
                mi.target = self
                mi.toolTip = url.path
                mi.representedObject = url
                mi.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
                mi.image?.size = NSSize(width: 14, height: 14)
                menu.addItem(mi)
            }
        }

        menu.addItem(.separator())
        let clear = NSMenuItem(title: L10n.text("Clear Recent"), action: #selector(doClearRecent), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc private func openRecentFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureWindowControllerReady().performAfterStartup { $0.openFile(url) }
    }

    @objc private func openRecentFolder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureWindowControllerReady().performAfterStartup { $0.openFolderDirect(url) }
    }

    @objc private func doClearRecent() {
        if let controller = windowController {
            controller.performAfterStartup {
                RecentItems.clearAll()
                $0.updateWelcome()
            }
        } else {
            RecentItems.clearAll()
        }
    }
}

extension CommandID {
    static let settings = CommandID("settings")
    static let newFile = CommandID("newFile")
    static let openFile = CommandID("openFile")
    static let openFolder = CommandID("openFolder")
    static let find = CommandID("find")
    static let replace = CommandID("replace")
    static let findNext = CommandID("findNext")
    static let findPrevious = CommandID("findPrevious")
    static let toggleFindCase = CommandID("toggleFindCase")
    static let toggleFindRegex = CommandID("toggleFindRegex")
    static let goToLine = CommandID("goToLine")
    static let quickOpen = CommandID("quickOpen")
    static let toggleSidebar = CommandID("toggleSidebar")
    static let toggleInspector = CommandID("toggleInspector")
    static let toggleUtilityDrawer = CommandID("toggleUtilityDrawer")
}

enum PaneCommand: String, CaseIterable {
    case toggleEditorSplit, splitRight, splitDown, toggleDiffLayout, focusNextPane, focusPreviousPane, closePane, mergeAllPanes
    case moveTabToNextPane, copyTabToNextPane

    var descriptor: CommandDescriptor {
        let title: String
        let shortcut: String?
        switch self {
        case .toggleEditorSplit: (title, shortcut) = ("Toggle Editor Split", "\\")
        case .splitRight: (title, shortcut) = ("Split Right", nil)
        case .splitDown: (title, shortcut) = ("Split Down", "\\")
        case .toggleDiffLayout: (title, shortcut) = ("Toggle Diff Layout", nil)
        case .focusNextPane: (title, shortcut) = ("Focus Next Pane", "\u{F703}")
        case .focusPreviousPane: (title, shortcut) = ("Focus Previous Pane", "\u{F702}")
        case .closePane: (title, shortcut) = ("Close Pane", nil)
        case .moveTabToNextPane: (title, shortcut) = ("Move Tab to Next Pane", nil)
        case .copyTabToNextPane: (title, shortcut) = ("Copy Tab to Next Pane", nil)
        case .mergeAllPanes: (title, shortcut) = ("Merge All Panes", nil)
        }
        let keywords: [String]
        switch self {
        case .toggleEditorSplit, .splitRight: keywords = ["side by side", "vertical split"]
        case .splitDown: keywords = ["stacked", "horizontal split"]
        default: keywords = []
        }
        return CommandDescriptor(id: CommandID(rawValue), title: title, shortcut: shortcut, category: "View",
                                 keywords: keywords, shortcutDisplay: shortcutDisplay(shortcut, modifiers: modifiers))
    }

    var modifiers: NSEvent.ModifierFlags {
        switch self {
        case .splitDown, .focusNextPane, .focusPreviousPane: [.command, .option]
        default: .command
        }
    }
}
