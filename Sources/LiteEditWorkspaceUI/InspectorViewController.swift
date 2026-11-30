import LiteEditPluginAPI
import AppKit
import LiteEditCore
import LiteEditEditor

package final class InspectorViewController: NSViewController {
    package enum Section: Int {
        case information, navigation, quickHelp
    }

    package struct Symbol {
        package let name: String
        package let kind: String
        package let signature: String
        package let referenceCount: Int?
        package let offset: Int

        package init(name: String, kind: String, signature: String, referenceCount: Int?, offset: Int) {
            self.name = name
            self.kind = kind
            self.signature = signature
            self.referenceCount = referenceCount
            self.offset = offset
        }
    }

    package var onSectionChange: ((Section) -> Void)?
    package var onShowReferences: ((Int) -> Void)?
    package var onLanguageChange: ((DocumentLanguage?) -> Void)?
    package var onTextSettingsChange: ((EditorTextSettings) -> Void)?
    package private(set) var section: Section = .information
    private var outline: NSViewController?
    private var symbol: Symbol?
    private var documentID: DocumentID?
    private var fileURL: URL?

    package let languagePopup = NSPopUpButton()
    package let indentPopup = NSPopUpButton()
    package let wrapSwitch = NSSwitch()
    package let tabWidthStepper = NSStepper()
    package let indentWidthStepper = NSStepper()
    private let tabWidth = NSTextField()
    private let indentWidth = NSTextField()
    private let name = NSTextField(labelWithString: "")
    private let path = NSTextField(wrappingLabelWithString: "")
    private let endings = NSTextField(labelWithString: "")
    private let languageSource = NSTextField(labelWithString: "")
    private let configHeading = NSTextField(labelWithString: L10n.text(".editorconfig"))
    private let configDetails = NSTextField(wrappingLabelWithString: "")
    private let reveal = NSButton(title: L10n.text("Reveal…"), target: nil, action: nil)
    private let revealIcon = ChromeIconButton("arrow.up.right", label: L10n.text("Reveal in Finder"), size: 10)

    private let switcher = IconSwitcher(items: [
        .init(title: L10n.text("File & Text Settings"), symbol: "doc", selectedSymbol: "doc.fill"),
        .init(title: L10n.text("Outline & Hierarchy (⌘⇧O)"), symbol: "list.bullet.indent"),
        .init(title: L10n.text("Quick Help"), symbol: "questionmark.circle", selectedSymbol: "questionmark.circle.fill"),
    ], label: L10n.text("Inspector"))
    private let info = NSScrollView()
    private let navigation = NSView()
    private let help = NSScrollView()
    private let details = NSStackView()
    private let helpDetails = NSStackView()
    private let noOutline = NSTextField(wrappingLabelWithString: L10n.text("Open a Go file to see its outline and hierarchy."))

    package override func loadView() {
        view = AppearanceBackgroundView(fillColor: .clear)
        switcher.onSelect = { [weak self] index in
            guard let section = Section(rawValue: index) else { return }
            self?.show(section)
        }

        let separator = NSBox()
        separator.boxType = .separator
        configureScroll(info, content: details)
        configureScroll(help, content: helpDetails)
        buildForm()

        noOutline.font = Theme.uiFont
        noOutline.textColor = .secondaryLabelColor
        noOutline.translatesAutoresizingMaskIntoConstraints = false
        navigation.addSubview(noOutline)
        for child in [switcher, separator, info, navigation, help] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            switcher.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            switcher.topAnchor.constraint(equalTo: guide.topAnchor, constant: 1),
            separator.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 1),
            separator.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            noOutline.topAnchor.constraint(equalTo: navigation.topAnchor, constant: 12),
            noOutline.leadingAnchor.constraint(equalTo: navigation.leadingAnchor, constant: 12),
            noOutline.trailingAnchor.constraint(equalTo: navigation.trailingAnchor, constant: -12),
        ])
        for child in [info, navigation, help] {
            NSLayoutConstraint.activate([
                child.topAnchor.constraint(equalTo: separator.bottomAnchor),
                child.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                child.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            ])
        }
        attachOutline()
        updateSection()
        renderHelp()
    }

    package func show(_ section: Section) {
        guard self.section != section else { return }
        self.section = section
        if isViewLoaded { updateSection() }
        onSectionChange?(section)
    }

    package func setOutline(_ controller: NSViewController?) {
        guard outline !== controller else { return }
        if let outline, outline.parent === self {
            outline.view.removeFromSuperview()
            outline.removeFromParent()
        }
        outline = controller
        if isViewLoaded { attachOutline() }
    }

    package func setDocument(_ document: Document?, settings: EditorTextSettings) {
        guard isViewLoaded else { return }
        if documentID != document?.id { endings.stringValue = "" }
        documentID = document?.id
        fileURL = document?.fileURL
        name.stringValue = document?.displayName ?? "—"
        name.toolTip = document?.displayName
        path.stringValue = fileURL?.path ?? (document == nil ? "" : "Unsaved")
        path.toolTip = fileURL?.path
        reveal.isEnabled = fileURL != nil
        revealIcon.isEnabled = reveal.isEnabled
        if let language = document?.language, let index = DocumentLanguage.allCases.firstIndex(of: language) {
            languagePopup.selectItem(at: index)
        } else {
            languagePopup.select(nil)
        }
        languageSource.stringValue = document.map { sourceDescription($0.languageSource) } ?? ""
        languageSource.isHidden = document == nil
        indentPopup.selectItem(at: settings.usesTabs ? 1 : 0)
        wrapSwitch.state = settings.wrapsLines ? .on : .off
        tabWidth.integerValue = settings.tabWidth
        tabWidthStepper.integerValue = settings.tabWidth
        indentWidth.integerValue = settings.indentWidth
        indentWidthStepper.integerValue = settings.indentWidth
        for control in [languagePopup, indentPopup, wrapSwitch, tabWidth, tabWidthStepper,
                        indentWidth, indentWidthStepper] as [NSControl] {
            control.isEnabled = document != nil
        }
        showEditorConfig(document?.editorConfig, effectiveSettings: settings)
    }

    private func sourceDescription(_ source: LanguageDetectionSource) -> String {
        switch source {
        case .manual: return L10n.text("Manual language selection")
        case .filename: return L10n.text("Detected from filename")
        case .extension: return L10n.text("Detected from file extension")
        case .modeline: return L10n.text("Detected from modeline")
        case .shebang: return L10n.text("Detected from shebang")
        case .content: return L10n.text("Detected from content")
        case .fallback: return L10n.text("Default language")
        }
    }

    private func showEditorConfig(_ config: EditorConfigSettings?, effectiveSettings: EditorTextSettings) {
        guard let config, !config.sourceFiles.isEmpty else {
            configHeading.isHidden = true
            configDetails.isHidden = true
            return
        }
        var lines: [String] = []
        if config.indentStyle != nil {
            lines.append(L10n.format("Indent Using: %@", L10n.text(effectiveSettings.usesTabs ? "Tabs" : "Spaces")))
            indentPopup.isEnabled = false
        }
        if config.indentSize != nil || config.indentSizeUsesTabWidth {
            lines.append(L10n.format("Indent Width: %ld", effectiveSettings.indentWidth))
            indentWidth.isEnabled = false
            indentWidthStepper.isEnabled = false
        }
        if config.tabWidth != nil {
            lines.append(L10n.format("Tab Width: %ld", effectiveSettings.tabWidth))
            tabWidth.isEnabled = false
            tabWidthStepper.isEnabled = false
        }
        if let endOfLine = config.endOfLine {
            lines.append(L10n.format("Line Endings: %@", endOfLine.rawValue.uppercased()))
        }
        if let trim = config.trimTrailingWhitespace {
            lines.append(L10n.format("Trim Trailing Whitespace: %@", L10n.text(trim ? "On" : "Off")))
        }
        if let newline = config.insertFinalNewline {
            lines.append(L10n.format("Insert Final Newline: %@", L10n.text(newline ? "On" : "Off")))
        }
        configHeading.isHidden = lines.isEmpty
        configDetails.isHidden = lines.isEmpty
        configDetails.stringValue = lines.joined(separator: "\n")
        configDetails.toolTip = config.sourceFiles.map(\.path).joined(separator: "\n")
    }

    package func setLineEndings(_ description: String, for id: DocumentID) {
        guard documentID == id else { return }
        endings.stringValue = description
    }

    package nonisolated static func lineEndings(in content: String) -> String {
        var hasLF = false
        var hasCRLF = false
        var hasCR = false
        var previousWasCR = false
        for byte in content.utf8 {
            if byte == 0x0A {
                if previousWasCR { hasCRLF = true } else { hasLF = true }
            } else if previousWasCR {
                hasCR = true
            }
            previousWasCR = byte == 0x0D
        }
        switch (hasLF, hasCRLF, hasCR || previousWasCR) {
        case (_, false, false): return "macOS / Unix (LF)"
        case (false, true, false): return "Windows (CRLF)"
        case (false, false, true): return "Classic Mac (CR)"
        default: return L10n.text("Mixed")
        }
    }

    package func setSymbol(_ symbol: Symbol?) {
        if self.symbol == nil, symbol == nil { return }
        self.symbol = symbol
        if isViewLoaded { renderHelp() }
    }

    private func attachOutline() {
        noOutline.isHidden = outline != nil
        guard let outline else { return }
        addChild(outline)
        let child = outline.view
        child.translatesAutoresizingMaskIntoConstraints = false
        navigation.addSubview(child)
        NSLayoutConstraint.activate([
            child.topAnchor.constraint(equalTo: navigation.topAnchor),
            child.leadingAnchor.constraint(equalTo: navigation.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: navigation.trailingAnchor),
            child.bottomAnchor.constraint(equalTo: navigation.bottomAnchor),
        ])
    }

    private func updateSection() {
        switcher.select(section.rawValue)
        info.isHidden = section != .information
        navigation.isHidden = section != .navigation
        help.isHidden = section != .quickHelp
    }

    private func buildForm() {
        add(heading(L10n.text("Identity and Type")), to: details)
        name.font = Theme.uiFontSmall
        name.alignment = .right
        name.lineBreakMode = .byTruncatingMiddle
        add(row(L10n.text("Name"), name), to: details)

        let languages = DocumentLanguage.allCases.map { language in
            switch language {
            case .swift, .go, .rust, .c, .cpp, .java: return L10n.format("%@ Source", language.displayName)
            default: return L10n.text(language.displayName)
            }
        }
        languagePopup.addItems(withTitles: languages + [L10n.text("Automatic Language")])
        configure(languagePopup, label: L10n.text("Type"), action: #selector(changeLanguage))
        languagePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 136).isActive = true
        add(row(L10n.text("Type"), languagePopup), to: details)
        languageSource.font = Theme.uiFontSmall
        languageSource.textColor = .secondaryLabelColor
        add(languageSource, to: details)

        reveal.bezelStyle = .rounded
        reveal.controlSize = .small
        reveal.lineBreakMode = .byTruncatingTail
        reveal.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for button in [reveal, revealIcon] {
            button.target = self
            button.action = #selector(revealFile)
        }
        revealIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        let revealRow = NSStackView(views: [reveal, revealIcon])
        revealRow.spacing = 3
        add(row(L10n.text("Location"), revealRow), to: details)
        path.font = Theme.uiFontSmall
        path.textColor = .secondaryLabelColor
        path.lineBreakMode = .byCharWrapping
        path.isSelectable = true
        add(path, to: details)

        let divider = NSBox()
        divider.boxType = .separator
        add(divider, to: details)
        add(heading(L10n.text("Text Settings")), to: details)
        add(row(L10n.text("Text Encoding"), value("Unicode (UTF-8)")), to: details)
        endings.font = Theme.uiFontSmall
        add(row(L10n.text("Line Endings"), endings), to: details)

        indentPopup.addItems(withTitles: [L10n.text("Spaces"), L10n.text("Tabs")])
        configure(indentPopup, label: L10n.text("Indent Using"), action: #selector(changeTextSettings))
        add(row(L10n.text("Indent Using"), indentPopup), to: details)
        let widths = NSStackView(views: [
            widthControl(L10n.text("Tab"), field: tabWidth, stepper: tabWidthStepper),
            widthControl(L10n.text("Indent"), field: indentWidth, stepper: indentWidthStepper),
        ])
        widths.spacing = 8
        add(row(L10n.text("Widths"), widths, alignment: .top), to: details)

        configure(wrapSwitch, label: L10n.text("Wrap lines"), action: #selector(changeTextSettings))
        add(row(L10n.text("Wrap lines"), wrapSwitch), to: details)
        configHeading.font = .systemFont(ofSize: 12, weight: .semibold)
        configDetails.font = Theme.uiFontSmall
        configDetails.textColor = .secondaryLabelColor
        add(configHeading, to: details)
        add(configDetails, to: details)
        setDocument(nil, settings: EditorTextSettings())
    }

    private func configure(_ control: NSControl, label: String, action: Selector) {
        control.controlSize = .small
        control.setAccessibilityLabel(label)
        control.target = self
        control.action = action
    }

    private func widthControl(_ title: String, field: NSTextField, stepper: NSStepper) -> NSView {
        configure(field, label: "\(title) width", action: #selector(changeTextSettings))
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .right
        field.widthAnchor.constraint(equalToConstant: 26).isActive = true
        field.cell?.sendsActionOnEndEditing = true
        configure(stepper, label: L10n.format("Adjust %@ width", title.lowercased()), action: #selector(changeTextSettings))
        stepper.minValue = 1
        stepper.maxValue = 16
        stepper.increment = 1
        stepper.valueWraps = false
        let pair = NSStackView(views: [field, stepper])
        pair.spacing = 2
        let caption = value(title)
        caption.textColor = .secondaryLabelColor
        let stack = NSStackView(views: [pair, caption])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 2
        return stack
    }

    private func configureScroll(_ scroll: NSScrollView, content: NSStackView) {
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let container = InspectorScrollContent()
        container.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = container
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 7
        content.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(content)
        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            container.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            container.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
        ])
    }

    private func add(_ item: NSView, to stack: NSStackView) {
        stack.addArrangedSubview(item)
        item.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func row(_ title: String, _ control: NSView, alignment: NSLayoutConstraint.Attribute = .centerY) -> NSView {
        let label = value(title)
        label.textColor = .secondaryLabelColor
        control.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return AdaptiveFormRow(label: label, controls: [control], compactBelow: 216,
                               spacing: 4, wideAlignment: alignment)
    }

    private func value(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = Theme.uiFontSmall
        return label
    }

    private func heading(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        return label
    }

    private func renderHelp() {
        helpDetails.arrangedSubviews.forEach { $0.removeFromSuperview() }
        guard let symbol else {
            let message = NSTextField(wrappingLabelWithString: L10n.text("Place the cursor on a Go symbol to see its details."))
            message.font = Theme.uiFont
            message.textColor = .secondaryLabelColor
            add(message, to: helpDetails)
            return
        }
        add(heading(L10n.text("Symbol")), to: helpDetails)
        let symbolName = value(symbol.name)
        symbolName.lineBreakMode = .byTruncatingMiddle
        symbolName.toolTip = symbol.name
        add(row(L10n.text("Name"), symbolName), to: helpDetails)
        add(row(L10n.text("Kind"), value(symbol.kind)), to: helpDetails)
        if !symbol.signature.isEmpty {
            let signature = NSTextField(wrappingLabelWithString: symbol.signature)
            signature.font = Theme.lineNumFont
            signature.isSelectable = true
            add(signature, to: helpDetails)
        }
        add(row(L10n.text("References"), value(symbol.referenceCount.map(String.init) ?? L10n.text("Unavailable"))), to: helpDetails)
        let references = NSButton(title: L10n.text("Show References"), target: self, action: #selector(showReferences))
        references.controlSize = .small
        references.bezelStyle = .rounded
        add(NSStackView(views: [references, NSView()]), to: helpDetails)
    }

    @objc private func changeLanguage() {
        let index = languagePopup.indexOfSelectedItem
        if index == DocumentLanguage.allCases.count { onLanguageChange?(nil) }
        else if DocumentLanguage.allCases.indices.contains(index) { onLanguageChange?(DocumentLanguage.allCases[index]) }
    }

    @objc private func changeTextSettings(_ sender: NSControl) {
        if sender === tabWidthStepper { tabWidth.integerValue = sender.integerValue }
        if sender === indentWidthStepper { indentWidth.integerValue = sender.integerValue }
        let settings = EditorTextSettings(wrapsLines: wrapSwitch.state == .on,
                                          usesTabs: indentPopup.indexOfSelectedItem == 1,
                                          tabWidth: tabWidth.integerValue, indentWidth: indentWidth.integerValue)
        tabWidth.integerValue = settings.tabWidth
        tabWidthStepper.integerValue = settings.tabWidth
        indentWidth.integerValue = settings.indentWidth
        indentWidthStepper.integerValue = settings.indentWidth
        onTextSettingsChange?(settings)
    }

    @objc private func revealFile() {
        guard let fileURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([fileURL])
    }

    @objc private func showReferences() {
        if let symbol { onShowReferences?(symbol.offset) }
    }
}

private final class InspectorScrollContent: NSView {
    override var isFlipped: Bool { true }
}
