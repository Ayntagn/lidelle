import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var windowController: WindowCoordinator?
    private let commands = CommandRegistry()
    private var recentMenu: NSMenu!
    private var waitingForTermination = false

    @discardableResult
    private func ensureWindowControllerReady() -> WindowCoordinator {
        if let wc = windowController { return wc }
        let wc = WindowCoordinator(commands: commands)
        windowController = wc
        wc.showWindow(nil)
        wc.restoreSession()
        return wc
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        EditorShortcuts.install(commands: commands)
        buildMenu()
        _ = ensureWindowControllerReady()
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let windowController else { return .terminateNow }
        if !waitingForTermination {
            waitingForTermination = true
            Task {
                await windowController.prepareForTermination()
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.saveSession()
        windowController?.deactivateSidebarModules()
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        ensureWindowControllerReady().openFile(URL(fileURLWithPath: filename))
        return true
    }

    // MARK: - Menu bar

    private func buildMenu() {
        let main = NSMenu()

        // App menu
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About LiteEdit", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(commandItem(.settings, "Settings…", ",") { $0.showSettings() })
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit LiteEdit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // File menu
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(commandItem(.newFile, "New File", "n") { $0.newDocument() })
        fileMenu.addItem(commandItem(.openFile, "Open...", "o") { $0.openDocument() })
        let openFolder = commandItem(.openFolder, "Open Folder...", "o") { $0.openFolder() }
        openFolder.keyEquivalentModifierMask = [.command, .option]
        fileMenu.addItem(openFolder)

        recentMenu = NSMenu(title: "Open Recent")
        recentMenu.delegate = self
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recentMenu
        fileMenu.addItem(recentItem)

        fileMenu.addItem(.separator())
        fileMenu.addItem(commandItem(.save, "Save", "s") { $0.saveDocument() })
        fileMenu.addItem(commandItem(.saveAs, "Save As...", "S") { $0.saveDocumentAs() })
        fileMenu.addItem(.separator())
        fileMenu.addItem(commandItem(.closeTab, "Close Tab", "w") { $0.closeCurrentTab() })
        fileItem.submenu = fileMenu
        main.addItem(fileItem)

        // Edit menu
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        // Find menu
        let findItem = NSMenuItem()
        let findMenu = NSMenu(title: "Find")
        findMenu.addItem(commandItem(.find, "Find...", "f") { $0.showFind() })
        findMenu.addItem(commandItem(.goToLine, "Go to Line...", "g") { $0.showGoToLine() })
        findMenu.addItem(.separator())
        findMenu.addItem(commandItem(.quickOpen, "Quick Open...", "p") { $0.showQuickOpen() })
        findItem.submenu = findMenu
        main.addItem(findItem)

        // View menu
        let viewItem = NSMenuItem()
        let viewMenu = NSMenu(title: "View")
        viewMenu.addItem(commandItem(.toggleSidebar, "Toggle Sidebar", "b") { $0.toggleSidebar() })
        let inspector = commandItem(.toggleInspector, "Toggle Inspector", "i") { $0.toggleInspector() }
        inspector.keyEquivalentModifierMask = [.command, .option]
        viewMenu.addItem(inspector)
        let drawer = commandItem(.toggleUtilityDrawer, "Toggle Utility Drawer", "y") { $0.toggleUtilityDrawer() }
        drawer.keyEquivalentModifierMask = [.command, .shift]
        viewMenu.addItem(drawer)
        viewMenu.addItem(commandItem(.showDiagnostics, "Show Diagnostics", "") { $0.showDiagnostics() })
        viewMenu.addItem(commandItem(.toggleMarkdownPreview, "Toggle Markdown Preview", "V") {
            $0.toggleMarkdownPreview()
        })
        viewMenu.addItem(commandItem(.toggleGitBlame, "Git Blame", "B") { $0.toggleGitBlame() })
        viewMenu.addItem(.separator())
        for command in PaneCommand.allCases {
            let item = menuItem(command.descriptor)
            if command.usesOption { item.keyEquivalentModifierMask = [.command, .option] }
            viewMenu.addItem(item)
        }
        viewMenu.addItem(.separator())
        for panel in SidebarPanel.allCases {
            viewMenu.addItem(menuItem(CommandDescriptor(id: panel.command, title: panel.title, shortcut: panel.shortcut)))
        }
        viewItem.submenu = viewMenu
        main.addItem(viewItem)

        let gitItem = NSMenuItem()
        let gitMenu = NSMenu(title: "Git")
        for command in SourceControlModule.actions {
            gitMenu.addItem(menuItem(command, action: #selector(runGitCommand(_:))))
        }
        gitMenu.addItem(menuItem(CommandDescriptor(id: .toggleGitBlame, title: "Git Blame")))
        gitItem.submenu = gitMenu
        main.addItem(gitItem)

        let languageItem = NSMenuItem()
        let languageMenu = NSMenu(title: "Language")
        addLanguageActions(LanguageSupportModule.actions, to: languageMenu)
        for (title, actions) in [
            ("Show Call Hierarchy", LanguageSupportModule.callHierarchyActions),
            ("Show Type Hierarchy", LanguageSupportModule.typeHierarchyActions),
        ] {
            let submenu = NSMenu(title: title)
            addLanguageActions(actions, to: submenu)
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.submenu = submenu
            languageMenu.addItem(item)
        }
        languageItem.submenu = languageMenu
        main.addItem(languageItem)

        // Window menu
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: "Window")
        winMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.miniaturize(_:)), keyEquivalent: "m")
        winMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.zoom(_:)), keyEquivalent: "")
        winItem.submenu = winMenu
        main.addItem(winItem)

        NSApp.mainMenu = main
        NSApp.windowsMenu = winMenu
    }

    private func addLanguageActions(_ actions: [LanguageSupportModule.Action], to menu: NSMenu) {
        for action in actions {
            let item = menuItem(action.descriptor, action: #selector(runLanguageCommand(_:)))
            item.keyEquivalentModifierMask = action.modifiers
            menu.addItem(item)
        }
    }

    private func commandItem(_ id: CommandID, _ title: String, _ key: String,
                             action: @escaping (WindowCoordinator) -> Void) -> NSMenuItem {
        let descriptor = CommandDescriptor(id: id, title: title, shortcut: key)
        commands.register(descriptor) { [weak self] in
            guard let self else { return }
            action(self.ensureWindowControllerReady())
        }
        return menuItem(descriptor)
    }

    private func menuItem(_ descriptor: CommandDescriptor, action: Selector = #selector(runCommand(_:))) -> NSMenuItem {
        let item = NSMenuItem(title: descriptor.title, action: action,
                              keyEquivalent: descriptor.shortcut ?? "")
        item.target = self
        item.representedObject = descriptor.id
        return item
    }

    @objc private func runCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? CommandID else { return }
        commands.execute(id)
    }

    @objc private func runGitCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? CommandID else { return }
        ensureWindowControllerReady().runGitCommand(id)
    }

    @objc private func runLanguageCommand(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? CommandID else { return }
        ensureWindowControllerReady().runLanguageCommand(id)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let id = menuItem.representedObject as? CommandID,
              let controller = windowController else { return true }
        if let command = PaneCommand.allCases.first(where: { $0.descriptor.id == id }) {
            return controller.canExecutePaneCommand(command)
        }
        switch id {
        case .toggleSidebar:
            menuItem.state = controller.isSidebarVisible ? .on : .off
            return true
        case .toggleInspector:
            menuItem.state = controller.isInspectorVisible ? .on : .off
            return true
        case .toggleUtilityDrawer:
            menuItem.state = controller.isDrawerVisible ? .on : .off
            return true
        case .toggleMarkdownPreview:
            menuItem.state = controller.showsMarkdownPreview ? .on : .off
            return controller.canToggleMarkdownPreview
        case .toggleGitBlame:
            menuItem.state = controller.showsGitBlame ? .on : .off
            return controller.canToggleGitBlame || controller.showsGitBlame
        case .showSearch:
            return controller.settings.isEnabled(.search)
        case .showSourceControl:
            return controller.settings.isEnabled(.sourceControl)
        default:
            break
        }
        if menuItem.action == #selector(runGitCommand(_:)) {
            return controller.settings.isEnabled(.sourceControl)
        }
        guard menuItem.action == #selector(runLanguageCommand(_:)) else { return true }
        if id == .toggleInlayHints {
            menuItem.state = controller.settings.inlayHintsEnabled ? .on : .off
        }
        guard controller.settings.isEnabled(.languageSupport) else { return false }
        if id == .hoverDocumentation, NSApp.currentEvent?.type == .keyDown,
           !controller.editorHasFocus { return false }
        return !id.requiresGoSource || controller.canUseGoSourceEditor
    }

    // MARK: - NSMenuDelegate (Open Recent)

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === recentMenu else { return }
        menu.removeAllItems()

        let recentFiles = RecentItems.files
        let recentFolders = RecentItems.folders

        if recentFolders.isEmpty && recentFiles.isEmpty {
            let empty = NSMenuItem(title: "No Recent Items", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }

        if !recentFolders.isEmpty {
            let header = NSMenuItem(title: "Folders", action: nil, keyEquivalent: "")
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
            let header = NSMenuItem(title: "Files", action: nil, keyEquivalent: "")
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
        let clear = NSMenuItem(title: "Clear Recent", action: #selector(doClearRecent), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)
    }

    @objc private func openRecentFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureWindowControllerReady().openFile(url)
    }

    @objc private func openRecentFolder(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        ensureWindowControllerReady().openFolderDirect(url)
    }

    @objc private func doClearRecent() {
        RecentItems.clearAll()
    }
}

extension CommandID {
    static let settings = CommandID("settings")
    static let toggleMarkdownPreview = CommandID("toggleMarkdownPreview")
    static let toggleGitBlame = CommandID("toggleGitBlame")
    static let newFile = CommandID("newFile")
    static let openFile = CommandID("openFile")
    static let openFolder = CommandID("openFolder")
    static let save = CommandID("save")
    static let saveAs = CommandID("saveAs")
    static let closeTab = CommandID("closeTab")
    static let find = CommandID("find")
    static let goToLine = CommandID("goToLine")
    static let quickOpen = CommandID("quickOpen")
    static let toggleSidebar = CommandID("toggleSidebar")
    static let toggleInspector = CommandID("toggleInspector")
    static let toggleUtilityDrawer = CommandID("toggleUtilityDrawer")
}

enum PaneCommand: String, CaseIterable {
    case splitRight, splitDown, focusNextPane, focusPreviousPane, closePane, mergeAllPanes
    case moveTabToNextPane, copyTabToNextPane

    var descriptor: CommandDescriptor {
        let title: String
        let shortcut: String?
        switch self {
        case .splitRight: (title, shortcut) = ("Split Right", "\\")
        case .splitDown: (title, shortcut) = ("Split Down", "\\")
        case .focusNextPane: (title, shortcut) = ("Focus Next Pane", "\u{F703}")
        case .focusPreviousPane: (title, shortcut) = ("Focus Previous Pane", "\u{F702}")
        case .closePane: (title, shortcut) = ("Close Pane", nil)
        case .moveTabToNextPane: (title, shortcut) = ("Move Tab to Next Pane", nil)
        case .copyTabToNextPane: (title, shortcut) = ("Copy Tab to Next Pane", nil)
        case .mergeAllPanes: (title, shortcut) = ("Merge All Panes", nil)
        }
        return CommandDescriptor(id: CommandID(rawValue), title: title, shortcut: shortcut)
    }

    var usesOption: Bool {
        switch self {
        case .splitDown, .focusNextPane, .focusPreviousPane: true
        default: false
        }
    }
}
