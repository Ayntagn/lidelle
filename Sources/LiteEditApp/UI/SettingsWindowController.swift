import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
final class SettingsWindowController: NSWindowController, NSTextFieldDelegate {
    private let settings: ModuleSettingsStore
    private var moduleButtons: [ModuleID: NSButton] = [:]
    private let inlayHints = NSButton(checkboxWithTitle: "Show Inlay Hints", target: nil, action: nil)
    private let goplsPath = NSTextField()
    private let appearance = NSSegmentedControl(labels: AppAppearanceMode.allCases.map { $0.rawValue.capitalized },
                                                trackingMode: .selectOne, target: nil, action: nil)

    init(settings: ModuleSettingsStore) {
        self.settings = settings
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 378),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "LiteEdit Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent(in: window)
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
        for (module, button) in moduleButtons {
            button.state = settings.isEnabled(module) ? .on : .off
        }
        inlayHints.state = settings.inlayHintsEnabled ? .on : .off
        if goplsPath.currentEditor() == nil {
            goplsPath.stringValue = settings.goplsPath ?? ""
        }
    }

    private func buildContent(in window: NSWindow) {
        guard let content = window.contentView else { return }
        appearance.target = self
        appearance.action = #selector(changeAppearance)
        appearance.setAccessibilityLabel("Appearance")
        let appearanceRow = NSStackView(views: [NSTextField(labelWithString: "Appearance"), NSView(), appearance])
        appearanceRow.spacing = 12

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
        let general = section("General", views: [appearanceRow])
        let optional = section("Optional Modules", views: optionalModules)
        let go = section("Go Language Server", views: [inlayHints, pathRow])
        let stack = NSStackView(views: [general, separator(), optional, separator(), go])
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
            appearanceRow.widthAnchor.constraint(equalTo: general.widthAnchor),
            pathRow.widthAnchor.constraint(equalTo: go.widthAnchor),
        ])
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
        savePath()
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
