import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore

enum RecentNavigationCommand: CaseIterable {
    case openProject, welcome, previousTab

    var descriptor: CommandDescriptor {
        switch self {
        case .openProject:
            return .init(id: .openRecentProject, title: "Open Recent Project…", shortcut: "p", category: "File",
                         keywords: ["workspace", "folder"], shortcutDisplay: "⌃⌘P")
        case .welcome:
            return .init(id: .showWelcome, title: "Show Welcome / Recent Projects", category: "File",
                         keywords: ["launcher", "start"])
        case .previousTab:
            return .init(id: .previousRecentTab, title: "Switch to Previous Recent Tab", shortcut: "\t", category: "Window",
                         keywords: ["mru", "tab switcher"], shortcutDisplay: "⌃⇥")
        }
    }
}

extension CommandID {
    static let openRecentProject = Self("openRecentProject")
    static let showWelcome = Self("showWelcome")
    static let previousRecentTab = Self("previousRecentTab")
}

extension WindowCoordinator {
    var canSwitchRecentTab: Bool { editorLayout.recentTabIDs.count > 1 && window?.attachedSheet == nil }

    func installRecentNavigationCommands() {
        for command in RecentNavigationCommand.allCases {
            var descriptor = command.descriptor
            descriptor.isEnabled = { [weak self] in
                guard let self, self.window?.attachedSheet == nil else { return false }
                return command != .previousTab || self.canSwitchRecentTab
            }
            commands.register(descriptor, recordInHistory: command != .previousTab) { [weak self] in
                guard let self else { return }
                switch command {
                case .openProject: self.showRecentProjects()
                case .welcome: self.showWelcome()
                case .previousTab: self.switchToPreviousRecentTab()
                }
            }
        }
    }

    func updateWelcome() {
        let empty = workspace.rootURL == nil && editorLayout.recentTabIDs.isEmpty
        if empty, (restoringLayout || deferredRestore != nil), !welcomeRequested { return }
        guard welcomeRequested || empty else {
            workspaceVC.hideWelcome()
            refreshInlineBlame()
            return
        }
        workspaceVC.showWelcome(projects: RecentItems.folders(in: recentDefaults),
                                canReturn: !empty) { [weak self] action in
            guard let self else { return }
            switch action {
            case .openFolder: self.openFolder()
            case .openFile: self.openDocument()
            case .newFile: self.newDocument()
            case .project(let url): self.openRecentProject(url)
            case .back:
                self.welcomeRequested = false
                self.updateWelcome()
                self.focusEditorResponder()
            }
        }
        refreshInlineBlame()
    }

    func leaveWelcome() {
        guard workspaceVC.showsWelcome else { return }
        welcomeRequested = false
        updateWelcome()
    }

    func showWelcome() {
        guard window?.attachedSheet == nil else { return }
        dismissFloatingPickers()
        recentTabSwitcher?.dismiss()
        welcomeRequested = true
        updateWelcome()
        workspaceVC.focusWelcome()
    }

    func showRecentProjects() {
        guard !isClosing, let window, let intent = floatingPickers.begin(in: window) else { return }
        if let recentProjectsPicker, recentProjectsPicker.isVisible {
            recentProjectsPicker.dismiss()
            return
        }
        recentTabSwitcher?.dismiss()
        let picker = RecentProjectPicker.make(for: window, projects: { [weak self] in
            guard let self else { return [] }
            return RecentItems.folders(in: self.recentDefaults)
        }, open: { [weak self] in self?.openRecentProject($0) })
        picker.surfaceMode = themeManager.surfaceMode
        picker.onDismiss = { [weak self] _ in self?.recentProjectsPicker = nil }
        if floatingPickers.present(picker, in: window, intent: intent) { recentProjectsPicker = picker }
    }

    private func openRecentProject(_ url: URL) {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            updateWelcome()
            return
        }
        openFolderDirect(url)
        focusEditorResponder()
    }

    func switchToPreviousRecentTab() {
        guard canSwitchRecentTab else { return }
        let recent = editorLayout.recentTabIDs[1]
        selectRecentTab(recent)
    }

    private func selectRecentTab(_ tabID: EditorTabID) {
        guard let item = editorLayout.recentTabs().first(where: { $0.tab.id == tabID }) else { return }
        selectTab(.document(item.tab.documentID), in: item.paneID)
    }

    func handleRecentNavigation(_ event: NSEvent, in eventWindow: NSWindow?) -> Bool {
        guard let window else { return false }
        if let switcher = recentTabSwitcher {
            if event.type == .leftMouseDown && eventWindow !== switcher {
                switcher.dismiss()
            } else if event.type == .flagsChanged,
                      eventWindow == nil || eventWindow === window || eventWindow === switcher,
                      !event.modifierFlags.contains(.control) {
                if window.attachedSheet == nil { switcher.commit() } else { switcher.dismiss() }
                return true
            }
        }
        guard event.type == .keyDown, let eventWindow,
              eventWindow === window || eventWindow.parent === window,
              window.attachedSheet == nil,
              (eventWindow.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if flags == [.command, .control], event.charactersIgnoringModifiers?.lowercased() == "p" {
            return commands.execute(.openRecentProject)
        }
        if let switcher = recentTabSwitcher {
            switch event.keyCode {
            case 53: switcher.dismiss(); return true
            case 36, 76: switcher.commit(); return true
            default: break
            }
        }
        guard event.keyCode == 48, flags == .control || flags == [.control, .shift],
              canSwitchRecentTab, eventWindow === window || eventWindow === recentTabSwitcher else { return false }
        if recentTabSwitcher == nil {
            let entries = editorLayout.recentTabs().compactMap { item -> RecentTabSwitcher.Entry? in
                guard let document = documents.document(id: item.tab.documentID) else { return nil }
                let url = document.fileURL
                let path = url.map { workspace.relativePath(for: $0) ?? ($0.path as NSString).abbreviatingWithTildeInPath }
                let title = url == nil ? L10n.text("Untitled") : document.displayName
                return .init(tabID: item.tab.id, title: title, path: path ?? "",
                             icon: url.map(workspaceFileIcon) ?? .document, dirty: document.isModified)
            }
            let switcher = RecentTabSwitcher(parent: window, entries: entries, surfaceMode: themeManager.surfaceMode)
            switcher.onCommit = { [weak self] in self?.selectRecentTab($0) }
            switcher.onDismiss = { [weak self] in self?.recentTabSwitcher = nil }
            recentTabSwitcher = switcher
        }
        recentTabSwitcher?.cycle(backward: flags.contains(.shift))
        return true
    }
}
