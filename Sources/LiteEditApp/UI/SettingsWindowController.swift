import AppKit
import LiteEditCore
import LiteEditEditor
import UniformTypeIdentifiers

@MainActor
final class SettingsWindowController: NSWindowController, NSTextFieldDelegate {
    private let settings: ModuleSettingsStore
    private let themeManager: ThemeManager
    private let themeCatalog: ThemeCatalog
    private weak var workspaceWindow: NSWindow?
    private var viewportButtons: [ViewportAid: NSButton] = [:]
    private let formatterTool = NSPopUpButton()
    private let formatterPath = NSTextField()
    private var formatterIndex = 0
    private var moduleButtons: [ModuleID: NSButton] = [:]
    private let inlayHints = NSButton(checkboxWithTitle: "Show Inlay Hints", target: nil, action: nil)
    private let goplsPath = NSTextField()
    private let appearance = NSSegmentedControl(labels: AppAppearanceMode.allCases.map { $0.rawValue.capitalized },
                                                trackingMode: .selectOne, target: nil, action: nil)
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
         workspaceWindow: NSWindow? = nil) {
        self.settings = settings
        self.themeManager = themeManager
        self.themeCatalog = themeCatalog
        self.workspaceWindow = workspaceWindow
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 750),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "LiteEdit Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent(in: window)
        refresh()
        window.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func showWindow(_ sender: Any?) {
        refresh()
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(sender)
    }

    func refresh() {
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
                ? "\(effective)% · \(floor)% minimum"
                : "\(requested)%"
            opacityValue.stringValue = value
            backdropOpacity.setAccessibilityValue(value)
            opacityValue.toolTip = backdropOpacity.isEnabled ? "Requested opacity: \(requested)%" : nil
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
        if formatterPath.currentEditor() == nil { populateFormatterPath() }
        inlayHints.state = settings.inlayHintsEnabled ? .on : .off
        if goplsPath.currentEditor() == nil {
            goplsPath.stringValue = settings.goplsPath ?? ""
        }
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
            button.addItem(withTitle: "\(id) (Unavailable)")
            button.select(button.lastItem)
        }
    }

    private func buildContent(in window: NSWindow) {
        guard let content = window.contentView else { return }
        appearance.target = self
        appearance.action = #selector(changeAppearance)
        appearance.setAccessibilityLabel("Appearance")
        surfaceMode.addItems(withTitles: ["Opaque Editor", "Chrome Glass", "Translucent Glass"])
        surfaceMode.target = self
        surfaceMode.action = #selector(changeSurfaceMode)
        surfaceMode.setAccessibilityLabel("Surface Mode")
        backdropOpacity.target = self
        backdropOpacity.action = #selector(changeBackdropOpacity)
        backdropOpacity.isContinuous = true
        backdropOpacity.setAccessibilityLabel("Editor Backdrop Opacity")
        backdropOpacity.widthAnchor.constraint(equalToConstant: 144).isActive = true
        opacityValue.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        opacityValue.alignment = .right
        opacityValue.textColor = .secondaryLabelColor
        opacityValue.widthAnchor.constraint(equalToConstant: 134).isActive = true
        for (popup, title) in [(lightTheme, "Light Theme"), (darkTheme, "Dark Theme")] {
            popup.target = self
            popup.action = #selector(changeTheme(_:))
            popup.setAccessibilityLabel(title)
        }
        importButton.title = "Import Theme…"
        importButton.target = self
        importButton.action = #selector(chooseTheme)
        reloadButton.title = "Reload Themes"
        reloadButton.target = self
        reloadButton.action = #selector(reloadThemes)
        themeStatus.font = Theme.uiFontSmall
        themeStatus.maximumNumberOfLines = 2
        themeStatus.lineBreakMode = .byTruncatingTail
        themeStatus.heightAnchor.constraint(equalToConstant: 30).isActive = true

        let appearanceRows = [
            row("Appearance", controls: [appearance]),
            row("Surface Mode", controls: [surfaceMode]),
            row("Editor Backdrop Opacity", controls: [backdropOpacity, opacityValue]),
            row("Light Theme", controls: [lightTheme]),
            row("Dark Theme", controls: [darkTheme]),
            NSStackView(views: [NSView(), importButton, reloadButton]),
            themeStatus,
        ]

        let modules: [(ModuleID, String)] = [
            (.sourceControl, "Source Control"), (.search, "Project Search"),
            (.languageSupport, "Go Language Support"), (.markdownPreview, "Markdown Preview"),
        ]
        let optionalModules = modules.map { module, title in
            let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggleModule(_:)))
            moduleButtons[module] = button
            return button
        }

        inlayHints.target = self
        inlayHints.action = #selector(toggleHints)

        let pathLabel = NSTextField(labelWithString: "gopls Path")
        goplsPath.placeholderString = "Automatic discovery"
        goplsPath.setAccessibilityLabel("gopls executable path")
        goplsPath.delegate = self
        goplsPath.target = self
        goplsPath.action = #selector(savePath)
        goplsPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let choose = NSButton(title: "Choose…", target: self, action: #selector(chooseExecutable))
        let pathRow = NSStackView(views: [pathLabel, goplsPath, choose])
        pathRow.spacing = 8
        let general = section("Appearance & Themes", views: appearanceRows)
        for row in appearanceRows { row.widthAnchor.constraint(equalTo: general.widthAnchor).isActive = true }
        let optional = section("Optional Modules", views: optionalModules)
        let go = section("Go Language Server", views: [inlayHints, pathRow])
        let aids = ViewportAid.allCases.map { aid in
            let button = NSButton(checkboxWithTitle: aid.title, target: self, action: #selector(toggleViewportAid(_:)))
            viewportButtons[aid] = button
            return button
        }
        let aidRows = stride(from: 0, to: aids.count, by: 2).map { index in
            NSStackView(views: Array(aids[index..<min(aids.count, index + 2)]))
        }
        let editor = section("Editor", views: aidRows)
        formatterTool.addItems(withTitles: ExternalFormatterService.Tool.allCases.map(\.rawValue))
        formatterTool.target = self
        formatterTool.action = #selector(changeFormatterTool)
        formatterTool.setAccessibilityLabel("Formatter Tool")
        formatterPath.placeholderString = "Automatic discovery"
        formatterPath.setAccessibilityLabel("Formatter executable path")
        formatterPath.toolTip = "An explicit executable can use the project’s formatter configuration."
        formatterPath.delegate = self
        formatterPath.target = self
        formatterPath.action = #selector(saveFormatterPath)
        formatterPath.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let formatRow = NSStackView(views: [formatterTool, formatterPath])
        formatRow.spacing = 8
        let formatters = section("External Formatters", views: [formatRow])
        formatRow.widthAnchor.constraint(equalTo: formatters.widthAnchor).isActive = true
        let stack = NSStackView(views: [general, separator(), editor, separator(), optional, separator(), go, separator(), formatters])
        stack.orientation = .vertical
        stack.alignment = .leading
        for child in stack.arrangedSubviews {
            child.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        stack.spacing = 13
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        window.initialFirstResponder = moduleButtons[.sourceControl]

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            pathRow.widthAnchor.constraint(equalTo: go.widthAnchor),
        ])
    }

    private func row(_ title: String, controls: [NSView]) -> NSStackView {
        let row = NSStackView(views: [NSTextField(labelWithString: title), NSView()] + controls)
        row.spacing = 8
        row.alignment = .centerY
        return row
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
        picker.prompt = "Import"
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            self?.importTheme(from: url)
        }
    }

    func importTheme(from url: URL) {
        guard !catalogBusy else { return }
        setCatalogBusy(true)
        showThemeStatus("Importing theme…")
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
                self.showThemeStatus("Imported \(theme.name).")
            case let .failure(error):
                self.showThemeStatus("", errors: [error.localizedDescription])
            }
        }
    }

    @objc private func reloadThemes() {
        guard !catalogBusy else { return }
        setCatalogBusy(true)
        showThemeStatus("Reloading themes…")
        let catalog = themeCatalog
        Task { [weak self] in
            let errors = await Task.detached(priority: .utility) { catalog.reload() }.value
            guard let self else { return }
            self.setCatalogBusy(false)
            self.themeManager.refresh()
            self.refresh()
            self.showThemeStatus("Themes reloaded.", errors: errors.map(\.localizedDescription))
        }
    }

    @objc private func toggleViewportAid(_ sender: NSButton) {
        guard let aid = viewportButtons.first(where: { $0.value === sender })?.key else { return }
        settings.setViewportAid(aid, enabled: sender.state == .on)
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

    @objc private func savePath() {
        settings.goplsPath = goplsPath.stringValue
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if obj.object as? NSTextField === goplsPath { savePath() }
        if obj.object as? NSTextField === formatterPath { saveFormatterPath() }
    }

    @objc private func chooseExecutable() {
        guard let window else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = false
        picker.prompt = "Choose"
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            self?.goplsPath.stringValue = url.path
            self?.savePath()
        }
    }
}
