import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor
import UniformTypeIdentifiers

@MainActor
final class SettingsWindowController: NSWindowController, NSTextFieldDelegate, NSWindowDelegate {
    private final class SettingsContentView: NSView {
        override var isFlipped: Bool { true }
    }
    private let settings: ModuleSettingsStore
    private let themeManager: ThemeManager
    private let themeCatalog: ThemeCatalog
    private weak var workspaceWindow: NSWindow?
    private let invisibleCharacters = NSPopUpButton()
    private var viewportButtons: [ViewportAid: NSButton] = [:]
    private let inlineBlame = NSButton(checkboxWithTitle: L10n.text("Inline Git Blame"), target: nil, action: nil)
    private let inlinePrediction = NSButton(checkboxWithTitle: L10n.text("Inline Code Prediction"), target: nil, action: nil)
    private let formatterTool = NSPopUpButton()
    private let formatterPath = NSTextField()
    private var formatterIndex = 0
    private var pluginModules: Set<ModuleID>
    private var moduleButtons: [ModuleID: NSButton] = [:]
    private let inlayHints = NSButton(checkboxWithTitle: L10n.text("Show Inlay Hints"), target: nil, action: nil)
    private let lspStartupMode = NSPopUpButton()
    private let serverLanguage = NSPopUpButton()
    private let serverPreset = NSPopUpButton()
    private let serverPath = NSTextField()
    private let serverArguments = NSTextField()
    private let serverEnabled = NSButton(checkboxWithTitle: L10n.text("Enable Language Server"), target: nil, action: nil)
    private let serverError = NSTextField(wrappingLabelWithString: "")
    private let serverLanguages = DocumentLanguage.allCases.sorted {
        L10n.languageName($0).localizedStandardCompare(L10n.languageName($1)) == .orderedAscending
    }
    private let appearance = NSSegmentedControl(labels: AppAppearanceMode.allCases.map { L10n.text($0.rawValue.capitalized) },
                                                trackingMode: .selectOne, target: nil, action: nil)
    private let language = NSPopUpButton()
    private let surfaceMode = NSPopUpButton()
    private let backdropOpacity = NSSlider(value: 0.92, minValue: 0.60, maxValue: 1, target: nil, action: nil)
    private let opacityValue = NSTextField(labelWithString: "")
    private let lightTheme = NSPopUpButton()
    private let darkTheme = NSPopUpButton()
    private let importButton = NSButton()
    private let reloadButton = NSButton()
    private let themeStatus = NSTextField(wrappingLabelWithString: "")
    private var catalogBusy = false

    init(settings: ModuleSettingsStore, themeManager: ThemeManager, themeCatalog: ThemeCatalog,
         workspaceWindow: NSWindow? = nil, pluginModules: Set<ModuleID> = Set(ModuleID.allCases)) {
        self.pluginModules = pluginModules
        self.settings = settings
        self.themeManager = themeManager
        self.themeCatalog = themeCatalog
        self.workspaceWindow = workspaceWindow
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 790),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = L10n.text("LiteEdit Settings")
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent(in: window)
        populateServerSettings()
        refresh()
        window.center()
        if let workspaceWindow {
            window.setFrameOrigin(NSPoint(x: workspaceWindow.frame.midX - window.frame.width / 2,
                                          y: workspaceWindow.frame.midY - window.frame.height / 2))
        }
        clampToScreen(of: workspaceWindow ?? window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        refresh()
        populateServerSettings()
        if let window { clampToScreen(of: window) }
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    func windowDidChangeScreen(_ notification: Notification) {
        if let window { clampToScreen(of: window) }
    }

    private func clampToScreen(of anchor: NSWindow) {
        guard let window,
              let visible = FloatingPanelGeometry.visibleFrame(for: anchor.frame, fallback: anchor) else { return }
        window.minSize = NSSize(width: min(380, visible.width), height: min(300, visible.height))
        let frame = FloatingPanelGeometry.clamp(window.frame, to: visible)
        if frame != window.frame { window.setFrame(frame, display: window.isVisible) }
    }

    func refresh() {
        language.selectItem(at: AppLanguageMode.allCases.firstIndex(of: settings.languageMode) ?? 0)
        appearance.selectedSegment = AppAppearanceMode.allCases.firstIndex(of: settings.appearanceMode) ?? 0
        window?.appearance = settings.appearanceMode.appKitAppearance
        surfaceMode.selectItem(at: GlassSurfaceMode.allCases.firstIndex(of: settings.glassSurfaceMode) ?? 0)
        backdropOpacity.isEnabled = settings.glassSurfaceMode == .translucentGlass
        backdropOpacity.doubleValue = settings.editorBackdropOpacity
        if let appearance = workspaceWindow?.effectiveAppearance ?? window?.effectiveAppearance {
            let floor = percent(themeManager.minimumScrimOpacity(for: appearance), rounding: .up)
            let requested = percent(settings.editorBackdropOpacity)
            let effective = percent(themeManager.effectiveScrimOpacity(for: appearance), rounding: .up)
            let value = backdropOpacity.isEnabled
                ? L10n.format("%ld%% · %ld%% minimum", effective, floor)
                : "\(requested)%"
            opacityValue.stringValue = value
            backdropOpacity.setAccessibilityValue(value)
            opacityValue.toolTip = backdropOpacity.isEnabled ? L10n.format("Requested opacity: %ld%%", requested) : nil
        }
        let themes = themeCatalog.themes
        populate(lightTheme, with: themes.filter { $0.appearance == .light }, selected: settings.lightThemeID)
        populate(darkTheme, with: themes.filter { $0.appearance == .dark }, selected: settings.darkThemeID)
        for (module, button) in moduleButtons {
            button.state = settings.isEnabled(module) ? .on : .off
        }
        for (aid, button) in viewportButtons {
            button.state = settings.isViewportAidEnabled(aid) ? .on : .off
        }
        inlineBlame.state = settings.inlineBlameEnabled ? .on : .off
        inlinePrediction.state = settings.inlinePredictionEnabled ? .on : .off
        invisibleCharacters.selectItem(at: InvisibleCharactersMode.allCases.firstIndex(of: settings.invisibleCharactersMode) ?? 0)
        if formatterPath.currentEditor() == nil { populateFormatterPath() }
        inlayHints.state = settings.inlayHintsEnabled ? .on : .off
        lspStartupMode.selectItem(at: LSPStartupMode.allCases.firstIndex(of: settings.lspStartupMode) ?? 0)
    }

    private func percent(_ opacity: Double, rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> Int {
        Int((opacity * 100).rounded(rounding))
    }

    private func populate(_ button: NSPopUpButton, with themes: [ThemeSpec], selected id: String) {
        button.removeAllItems()
        for theme in themes {
            // IDs remain distinct even when user themes share a display name.
            let item = NSMenuItem(title: theme.name, action: nil, keyEquivalent: "")
            item.representedObject = theme.id
            button.menu?.addItem(item)
        }
        if let item = button.itemArray.first(where: { $0.representedObject as? String == id }) {
            button.select(item)
        } else {
            button.addItem(withTitle: L10n.format("%@ (Unavailable)", id))
            button.select(button.lastItem)
        }
        button.toolTip = button.titleOfSelectedItem
    }

    private func buildContent(in window: NSWindow) {
        guard let content = window.contentView else { return }
        language.addItems(withTitles: [L10n.text("System"), "English", "简体中文"])
        language.target = self
        language.action = #selector(changeLanguage)
        language.setAccessibilityLabel(L10n.text("Language"))
        let languageNote = NSTextField(wrappingLabelWithString:
            L10n.text("The language changes the next time you open LiteEdit."))
        languageNote.textColor = .secondaryLabelColor
        languageNote.font = Theme.uiFontSmall
        appearance.target = self
        appearance.action = #selector(changeAppearance)
        appearance.setAccessibilityLabel(L10n.text("Appearance"))
        surfaceMode.addItems(withTitles: [L10n.text("Opaque Editor"), L10n.text("Chrome Glass"), L10n.text("Translucent Glass")])
        surfaceMode.target = self
        surfaceMode.action = #selector(changeSurfaceMode)
        surfaceMode.setAccessibilityLabel(L10n.text("Surface Mode"))
        backdropOpacity.target = self
        backdropOpacity.action = #selector(changeBackdropOpacity)
        backdropOpacity.isContinuous = true
        backdropOpacity.setAccessibilityLabel(L10n.text("Editor Backdrop Opacity"))
        backdropOpacity.widthAnchor.constraint(equalToConstant: 144).isActive = true
        opacityValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        opacityValue.alignment = .right
        opacityValue.textColor = .secondaryLabelColor
        opacityValue.widthAnchor.constraint(equalToConstant: 134).isActive = true
        for (popup, title) in [(lightTheme, L10n.text("Light Theme")), (darkTheme, L10n.text("Dark Theme"))] {
            popup.target = self
            popup.action = #selector(changeTheme(_:))
            popup.setAccessibilityLabel(title)
            popup.cell?.lineBreakMode = .byTruncatingMiddle
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        importButton.title = L10n.text("Import Theme…")
        importButton.target = self
        importButton.action = #selector(chooseTheme)
        reloadButton.title = L10n.text("Reload Themes")
        reloadButton.target = self
        reloadButton.action = #selector(reloadThemes)
        themeStatus.font = Theme.uiFontSmall
        themeStatus.maximumNumberOfLines = 2
        themeStatus.lineBreakMode = .byTruncatingTail
        themeStatus.heightAnchor.constraint(equalToConstant: 30).isActive = true

        let appearanceRows = [
            row(L10n.text("Language"), controls: [language]),
            languageNote,
            row(L10n.text("Appearance"), controls: [appearance]),
            row(L10n.text("Surface Mode"), controls: [surfaceMode]),
            row(L10n.text("Editor Backdrop Opacity"), controls: [backdropOpacity, opacityValue]),
            row(L10n.text("Light Theme"), controls: [lightTheme]),
            row(L10n.text("Dark Theme"), controls: [darkTheme]),
            NSStackView(views: [NSView(), importButton, reloadButton]),
            themeStatus,
        ]

        let modules: [(ModuleID, String)] = [
            (.sourceControl, L10n.text("Source Control")), (.search, L10n.text("Project Search")),
            (.languageSupport, L10n.text("Language Support")), (.markdownPreview, L10n.text("Markdown Preview")),
            (.explorer, L10n.text("Explorer")), (.mediaPreview, L10n.text("Media Preview")), (.shell, L10n.text("Shell Integration")),
            (.reviewWindow, L10n.text("Review Window")),
        ]
        let optionalModules = modules.filter { pluginModules.contains($0.0) }.map { module, title in
            let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggleModule(_:)))
            moduleButtons[module] = button
            return button
        }

        inlayHints.target = self
        inlayHints.action = #selector(toggleHints)
        lspStartupMode.addItems(withTitles: LSPStartupMode.allCases.map { L10n.text($0.title) })
        lspStartupMode.target = self
        lspStartupMode.action = #selector(changeLSPStartupMode)
        lspStartupMode.setAccessibilityLabel(L10n.text("Language Server Startup Mode"))

        serverLanguage.addItems(withTitles: serverLanguages.map(L10n.languageName))
        serverLanguage.selectItem(at: serverLanguages.firstIndex(of: .go) ?? 0)
        serverLanguage.target = self
        serverLanguage.action = #selector(changeServerLanguage)
        serverLanguage.setAccessibilityLabel(L10n.text("Language Server Language"))
        serverPreset.setAccessibilityLabel(L10n.text("Language Server Preset"))
        serverPath.placeholderString = L10n.text("Automatic discovery")
        serverPath.setAccessibilityLabel(L10n.text("Language Server Executable Path"))
        serverPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        serverArguments.placeholderString = L10n.text("Preset arguments (JSON array to override)")
        serverArguments.setAccessibilityLabel(L10n.text("Language Server Arguments"))
        serverArguments.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        serverError.font = Theme.uiFontSmall
        serverError.textColor = .systemOrange
        serverError.isHidden = true
        let choose = NSButton(title: L10n.text("Choose…"), target: self, action: #selector(chooseExecutable))
        let apply = NSButton(title: L10n.text("Apply"), target: self, action: #selector(saveServerSettings))
        let serverRows = [
            row(L10n.text("Startup Mode"), controls: [lspStartupMode]),
            row(L10n.text("Language"), controls: [serverLanguage, serverEnabled]),
            row(L10n.text("Preset"), controls: [serverPreset]),
            row(L10n.text("Executable Path"), controls: [serverPath, choose]),
            row(L10n.text("Arguments"), controls: [serverArguments]),
            NSStackView(views: [serverError, NSView(), apply]),
        ]
        let general = section(L10n.text("Appearance & Themes"), views: appearanceRows)
        for row in appearanceRows { row.widthAnchor.constraint(equalTo: general.widthAnchor).isActive = true }
        let optional = section(L10n.text("Optional Modules"), views: optionalModules)
        let servers = section(L10n.text("Language Servers"), views: [inlayHints] + serverRows)
        for row in serverRows { row.widthAnchor.constraint(equalTo: servers.widthAnchor).isActive = true }
        let aids = ViewportAid.allCases.map { aid in
            let button = NSButton(checkboxWithTitle: L10n.text(aid.title), target: self, action: #selector(toggleViewportAid(_:)))
            viewportButtons[aid] = button
            return button
        }
        let aidRows = stride(from: 0, to: aids.count, by: 2).map { index in
            NSStackView(views: Array(aids[index..<min(aids.count, index + 2)]))
        }
        invisibleCharacters.addItems(withTitles: InvisibleCharactersMode.allCases.map { L10n.text($0.title) })
        invisibleCharacters.target = self
        invisibleCharacters.action = #selector(changeInvisibleCharacters)
        invisibleCharacters.setAccessibilityLabel(L10n.text("Invisible Characters"))
        let whitespaceRow = NSStackView(views: [NSTextField(labelWithString: L10n.text("Invisible Characters")),
                                               invisibleCharacters])
        whitespaceRow.spacing = 8
        inlineBlame.target = self
        inlineBlame.action = #selector(toggleInlineBlame)
        inlinePrediction.target = self
        inlinePrediction.action = #selector(toggleInlinePrediction)
        let editor = section(L10n.text("Editor"), views: aidRows + [inlineBlame, inlinePrediction, whitespaceRow])
        formatterTool.addItems(withTitles: ExternalFormatterService.Tool.allCases.map(\.rawValue))
        formatterTool.target = self
        formatterTool.action = #selector(changeFormatterTool)
        formatterTool.setAccessibilityLabel(L10n.text("Formatter Tool"))
        formatterPath.placeholderString = L10n.text("Automatic discovery")
        formatterPath.setAccessibilityLabel(L10n.text("Formatter executable path"))
        formatterPath.toolTip = L10n.text("An explicit executable can use the project’s formatter configuration.")
        formatterPath.delegate = self
        formatterPath.target = self
        formatterPath.action = #selector(saveFormatterPath)
        formatterPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let formatRow = NSStackView(views: [formatterTool, formatterPath])
        formatRow.spacing = 8
        let formatters = section(L10n.text("External Formatters"), views: [formatRow])
        formatRow.widthAnchor.constraint(equalTo: formatters.widthAnchor).isActive = true
        let stack = NSStackView(views: [general, separator(), editor, separator(), optional, separator(), servers, separator(), formatters])
        stack.orientation = .vertical
        stack.alignment = .leading
        for child in stack.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        stack.spacing = 13
        let scroll = NSScrollView()
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let document = SettingsContentView()
        scroll.documentView = document
        document.addSubview(stack)
        for view in [scroll, document, stack] { view.translatesAutoresizingMaskIntoConstraints = false }
        content.addSubview(scroll)
        window.initialFirstResponder = moduleButtons[.sourceControl]

        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -20),
        ])
    }

    private func row(_ title: String, controls: [NSView]) -> NSStackView {
        AdaptiveFormRow(label: NSTextField(labelWithString: title), controls: controls, compactBelow: 410, spacing: 8)
    }

    private func section(_ title: String, views: [NSView]) -> NSStackView {
        let heading = NSTextField(labelWithString: title)
        heading.font = Theme.uiTitleFont
        let section = NSStackView(views: [heading] + views)
        section.orientation = .vertical
        section.alignment = .leading
        section.spacing = 7
        section.setCustomSpacing(10, after: heading)
        return section
    }

    private func separator() -> NSBox {
        let separator = NSBox()
        separator.boxType = .separator
        return separator
    }

    @objc private func changeLanguage() {
        guard AppLanguageMode.allCases.indices.contains(language.indexOfSelectedItem) else { return }
        settings.languageMode = AppLanguageMode.allCases[language.indexOfSelectedItem]
    }

    @objc private func changeAppearance() {
        let index = appearance.selectedSegment
        guard AppAppearanceMode.allCases.indices.contains(index) else { return }
        settings.appearanceMode = AppAppearanceMode.allCases[index]
        refresh()
    }

    @objc private func changeSurfaceMode() {
        let index = surfaceMode.indexOfSelectedItem
        guard GlassSurfaceMode.allCases.indices.contains(index) else { return }
        settings.glassSurfaceMode = GlassSurfaceMode.allCases[index]
        refresh()
    }

    @objc private func changeBackdropOpacity() {
        settings.editorBackdropOpacity = backdropOpacity.doubleValue
        refresh()
    }

    @objc private func changeTheme(_ sender: NSPopUpButton) {
        guard let id = sender.selectedItem?.representedObject as? String else { return }
        if sender === lightTheme { settings.lightThemeID = id } else { settings.darkThemeID = id }
        refresh()
    }

    private func setCatalogBusy(_ busy: Bool) {
        catalogBusy = busy
        importButton.isEnabled = !busy
        reloadButton.isEnabled = !busy
    }

    private func showThemeStatus(_ message: String, errors: [String] = []) {
        let details = errors.joined(separator: "\n")
        themeStatus.textColor = errors.isEmpty ? .secondaryLabelColor : .systemRed
        themeStatus.stringValue = errors.isEmpty ? message : ([message] + errors).filter { !$0.isEmpty }
            .joined(separator: " ")
        themeStatus.toolTip = errors.isEmpty ? nil : details
    }

    func showStartupThemeErrors(_ errors: [ThemeFileError]) {
        guard !catalogBusy, !errors.isEmpty else { return }
        showThemeStatus("", errors: errors.map(\.localizedDescription))
    }

    @objc private func chooseTheme() {
        guard let window, !catalogBusy else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.json]
        picker.canChooseDirectories = false
        picker.prompt = L10n.text("Import")
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            self?.importTheme(from: url)
        }
    }

    func importTheme(from url: URL) {
        guard !catalogBusy else { return }
        setCatalogBusy(true)
        showThemeStatus(L10n.text("Importing theme…"))
        let catalog = themeCatalog
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result { try catalog.importTheme(from: url) }
            }.value
            guard let self else { return }
            self.setCatalogBusy(false)
            switch result {
            case let .success(theme):
                self.themeManager.refresh()
                self.refresh()
                self.showThemeStatus(L10n.format("Imported %@.", theme.name))
            case let .failure(error):
                self.showThemeStatus("", errors: [error.localizedDescription])
            }
        }
    }

    @objc private func reloadThemes() {
        guard !catalogBusy else { return }
        setCatalogBusy(true)
        showThemeStatus(L10n.text("Reloading themes…"))
        let catalog = themeCatalog
        Task { [weak self] in
            let errors = await Task.detached(priority: .utility) { catalog.reload() }.value
            guard let self else { return }
            self.setCatalogBusy(false)
            self.themeManager.refresh()
            self.refresh()
            self.showThemeStatus(L10n.text("Themes reloaded."), errors: errors.map(\.localizedDescription))
        }
    }

    @objc private func changeInvisibleCharacters() {
        let index = invisibleCharacters.indexOfSelectedItem
        let modes = InvisibleCharactersMode.allCases
        guard modes.indices.contains(index) else { return }
        settings.invisibleCharactersMode = modes[index]
    }

    @objc private func toggleViewportAid(_ sender: NSButton) {
        guard let aid = viewportButtons.first(where: { $0.value === sender })?.key else { return }
        settings.setViewportAid(aid, enabled: sender.state == .on)
    }

    @objc private func toggleInlineBlame(_ sender: NSButton) {
        settings.inlineBlameEnabled = sender.state == .on
    }

    @objc private func toggleInlinePrediction(_ sender: NSButton) {
        settings.inlinePredictionEnabled = sender.state == .on
    }

    private func populateFormatterPath() {
        let tool = ExternalFormatterService.Tool.allCases[formatterIndex]
        formatterPath.stringValue = settings.formatterOverrides[tool] ?? ""
    }

    @objc private func changeFormatterTool() {
        saveFormatterPath()
        let index = formatterTool.indexOfSelectedItem
        guard ExternalFormatterService.Tool.allCases.indices.contains(index) else { return }
        formatterIndex = index
        populateFormatterPath()
    }

    @objc private func saveFormatterPath() {
        let tool = ExternalFormatterService.Tool.allCases[formatterIndex]
        let path = formatterPath.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.formatterOverrides[tool] = path.isEmpty ? nil : path
    }

    @objc private func toggleModule(_ sender: NSButton) {
        guard let module = moduleButtons.first(where: { $0.value === sender })?.key else { return }
        settings.setEnabled(sender.state == .on, for: module)
    }

    @objc private func toggleHints() {
        settings.inlayHintsEnabled = inlayHints.state == .on
    }

    @objc private func changeLSPStartupMode() {
        let modes = LSPStartupMode.allCases
        guard modes.indices.contains(lspStartupMode.indexOfSelectedItem) else { return }
        settings.lspStartupMode = modes[lspStartupMode.indexOfSelectedItem]
    }

    private var selectedServerLanguage: DocumentLanguage? {
        let index = serverLanguage.indexOfSelectedItem
        return serverLanguages.indices.contains(index) ? serverLanguages[index] : nil
    }

    @objc private func changeServerLanguage() { populateServerSettings() }

    private func populateServerSettings() {
        guard let language = selectedServerLanguage else { return }
        let configuration = settings.languageServerConfigurations[language]
        let presets = LanguageServerPreset.presets(for: language)
        serverPreset.removeAllItems()
        serverPreset.addItems(withTitles: presets.map(\.rawValue))
        if presets.isEmpty { serverPreset.addItem(withTitle: L10n.text("Custom")) }
        serverPreset.isEnabled = presets.count > 1
        serverPreset.selectItem(at: presets.firstIndex { $0.rawValue == configuration?.presetID } ?? 0)
        serverEnabled.state = configuration?.enabled == false ? .off : .on
        serverPath.stringValue = configuration?.executablePath ?? (language == .go && configuration == nil ? settings.goplsPath : nil) ?? ""
        serverArguments.stringValue = configuration?.arguments
            .flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? ""
        serverError.isHidden = true
    }

    @objc private func saveServerSettings() {
        guard let language = selectedServerLanguage else { return }
        let path = serverPath.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArguments = serverArguments.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let arguments: [String]?
        if rawArguments.isEmpty {
            arguments = nil
        } else if let parsed = try? JSONDecoder().decode([String].self, from: Data(rawArguments.utf8)) {
            arguments = parsed
        } else {
            serverError.stringValue = L10n.text("Enter arguments as a JSON array of strings.")
            serverError.isHidden = false
            return
        }
        let selectedPreset = serverPreset.titleOfSelectedItem.flatMap(LanguageServerPreset.init(rawValue:))
        let presetID = selectedPreset == LanguageServerPreset.defaultPreset(for: language) ? nil : selectedPreset?.rawValue
        settings.languageServerConfigurations[language] = LanguageServerConfiguration(
            enabled: serverEnabled.state == .on, executablePath: path.isEmpty ? nil : path,
            arguments: arguments, presetID: presetID
        )
        populateServerSettings()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if obj.object as? NSTextField === formatterPath { saveFormatterPath() }
    }

    @objc private func chooseExecutable() {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.prompt = L10n.text("Choose")
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            self?.serverPath.stringValue = url.path
        }
    }
}
