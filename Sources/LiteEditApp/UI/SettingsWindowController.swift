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
        let heading = NSTextField(labelWithString: "Optional Modules")
        heading.font = Theme.uiTitleFont
        let appearanceLabel = NSTextField(labelWithString: "Appearance")
        appearanceLabel.font = Theme.uiTitleFont
        appearance.target = self
        appearance.action = #selector(changeAppearance)
        appearance.setAccessibilityLabel("Appearance")
        let appearanceRow = NSStackView(views: [appearanceLabel, appearance])
        appearanceRow.spacing = 12
        let stack = NSStackView(views: [appearanceRow, heading])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        let modules: [(ModuleID, String)] = [
            (.sourceControl, "Source Control"), (.search, "Project Search"),
            (.languageSupport, "Go Language Support"), (.markdownPreview, "Markdown Preview"),
        ]
        for (module, title) in modules {
            let button = NSButton(checkboxWithTitle: title, target: self, action: #selector(toggleModule(_:)))
            stack.addArrangedSubview(button)
            moduleButtons[module] = button
        }

        let separator = NSBox()
        separator.boxType = .separator
        stack.addArrangedSubview(separator)

        let goHeading = NSTextField(labelWithString: "Go")
        goHeading.font = Theme.uiTitleFont
        stack.addArrangedSubview(goHeading)
        inlayHints.target = self
        inlayHints.action = #selector(toggleHints)
        stack.addArrangedSubview(inlayHints)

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
        stack.addArrangedSubview(pathRow)
        window.initialFirstResponder = moduleButtons[.sourceControl]

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -22),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            separator.widthAnchor.constraint(equalTo: stack.widthAnchor),
            pathRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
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
