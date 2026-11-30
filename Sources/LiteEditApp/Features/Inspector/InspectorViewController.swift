import AppKit
import LiteEditCore
import LiteEditEditor

final class InspectorViewController: NSViewController {
    enum Section: Int {
        case information, navigation
    }

    struct Symbol {
        let name: String
        let kind: String
        let signature: String
        let referenceCount: Int?
        let offset: Int
    }

    struct FileDetails: Sendable {
        let name: String
        let path: String
        let language: String
        let lines: Int
        let lineEndings: String
        let bytes: Int

        init(document: Document, relativePath: String?) {
            name = document.displayName
            path = relativePath ?? document.fileURL?.path ?? "Unsaved"
            language = document.language.displayName

            var lineFeeds = 0
            var pairs = 0
            var returns = 0
            var previousWasReturn = false
            for byte in document.content.utf8 {
                if byte == 0x0A {
                    lineFeeds += 1
                    if previousWasReturn { pairs += 1 }
                } else if byte == 0x0D {
                    returns += 1
                }
                previousWasReturn = byte == 0x0D
            }
            lines = 1 + lineFeeds + returns - pairs
            let savedSize = document.isModified ? nil : document.fileURL.flatMap {
                try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize
            }
            bytes = savedSize ?? document.content.utf8.count
            switch (lineFeeds > pairs, pairs > 0, returns > pairs) {
            case (false, true, false): lineEndings = "CRLF"
            case (false, false, true): lineEndings = "CR"
            case (true, false, false), (false, false, false): lineEndings = "LF"
            default: lineEndings = "Mixed"
            }
        }
    }

    var onSectionChange: ((Section) -> Void)?
    var onShowReferences: ((Int) -> Void)?
    private(set) var section: Section = .information
    private var outline: OutlineViewController?
    private var symbol: Symbol?
    private var file: FileDetails?

    private let switcher = NSSegmentedControl(
        images: [
            NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Symbol and File") ?? NSImage(),
            NSImage(systemSymbolName: "list.bullet.indent", accessibilityDescription: "Outline and Navigation") ?? NSImage(),
        ], trackingMode: .selectOne, target: nil, action: nil)
    private let info = NSScrollView()
    private let navigation = NSView()
    private let details = NSStackView()
    private let noOutline = NSTextField(wrappingLabelWithString: "Go language support provides outline and navigation.")

    override func loadView() {
        view = NSView()
        switcher.controlSize = .small
        switcher.setWidth(36, forSegment: 0)
        switcher.setWidth(36, forSegment: 1)
        switcher.setToolTip("Symbol and File", forSegment: 0)
        switcher.setToolTip("Outline and Navigation (⌘⇧O)", forSegment: 1)
        switcher.setAccessibilityLabel("Inspector section")
        switcher.target = self
        switcher.action = #selector(selectSection)

        let separator = NSBox()
        separator.boxType = .separator
        info.drawsBackground = false
        info.hasVerticalScroller = true
        info.autohidesScrollers = true
        let scrollContent = InspectorScrollContent()
        scrollContent.translatesAutoresizingMaskIntoConstraints = false
        info.documentView = scrollContent
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8
        details.translatesAutoresizingMaskIntoConstraints = false
        scrollContent.addSubview(details)

        noOutline.font = Theme.uiFont
        noOutline.textColor = .secondaryLabelColor
        noOutline.translatesAutoresizingMaskIntoConstraints = false
        navigation.addSubview(noOutline)
        for child in [switcher, separator, info, navigation] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            switcher.centerXAnchor.constraint(equalTo: guide.centerXAnchor),
            switcher.topAnchor.constraint(equalTo: guide.topAnchor, constant: 7),
            separator.topAnchor.constraint(equalTo: switcher.bottomAnchor, constant: 7),
            separator.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            info.topAnchor.constraint(equalTo: separator.bottomAnchor),
            info.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            info.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            info.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            navigation.topAnchor.constraint(equalTo: info.topAnchor),
            navigation.leadingAnchor.constraint(equalTo: info.leadingAnchor),
            navigation.trailingAnchor.constraint(equalTo: info.trailingAnchor),
            navigation.bottomAnchor.constraint(equalTo: info.bottomAnchor),
            noOutline.topAnchor.constraint(equalTo: navigation.topAnchor, constant: 12),
            noOutline.leadingAnchor.constraint(equalTo: navigation.leadingAnchor, constant: 12),
            noOutline.trailingAnchor.constraint(equalTo: navigation.trailingAnchor, constant: -12),
            scrollContent.topAnchor.constraint(equalTo: info.contentView.topAnchor),
            scrollContent.leadingAnchor.constraint(equalTo: info.contentView.leadingAnchor),
            scrollContent.widthAnchor.constraint(equalTo: info.contentView.widthAnchor),
            details.topAnchor.constraint(equalTo: scrollContent.topAnchor, constant: 12),
            details.bottomAnchor.constraint(equalTo: scrollContent.bottomAnchor, constant: -12),
            details.leadingAnchor.constraint(equalTo: scrollContent.leadingAnchor, constant: 12),
            details.trailingAnchor.constraint(equalTo: scrollContent.trailingAnchor, constant: -12),
        ])
        attachOutline()
        updateSection()
        renderDetails()
    }

    func show(_ section: Section) {
        guard self.section != section else { return }
        self.section = section
        if isViewLoaded { updateSection() }
        onSectionChange?(section)
    }

    func setOutline(_ controller: OutlineViewController?) {
        guard outline !== controller else { return }
        if let outline, outline.parent === self {
            outline.view.removeFromSuperview()
            outline.removeFromParent()
        }
        outline = controller
        if isViewLoaded { attachOutline() }
    }

    func setFile(_ file: FileDetails?) {
        self.file = file
        if isViewLoaded { renderDetails() }
    }

    func setSymbol(_ symbol: Symbol?) {
        if self.symbol == nil, symbol == nil { return }
        self.symbol = symbol
        if isViewLoaded { renderDetails() }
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
        switcher.selectedSegment = section.rawValue
        info.isHidden = section != .information
        navigation.isHidden = section != .navigation
    }

    private func renderDetails() {
        details.arrangedSubviews.forEach { $0.removeFromSuperview() }
        addHeading("Symbol", icon: "function")
        if let symbol {
            addField("Name", symbol.name)
            addField("Kind", symbol.kind)
            if !symbol.signature.isEmpty { addField("Signature", symbol.signature, code: true) }
            addField("References", symbol.referenceCount.map(String.init) ?? "Unavailable")
            let references = NSButton(title: "Show References", target: self, action: #selector(showReferences))
            references.controlSize = .small
            references.bezelStyle = .rounded
            let row = NSStackView(views: [references, NSView()])
            addDetail(row)
        } else {
            let label = NSTextField(wrappingLabelWithString: "Place the cursor on a Go symbol to see its details.")
            label.font = Theme.uiFont
            label.textColor = .secondaryLabelColor
            addDetail(label)
        }

        let separator = NSBox()
        separator.boxType = .separator
        addDetail(separator)
        addHeading("File", icon: "doc.text")
        if let file {
            addField("Name", file.name)
            addField("Path", file.path)
            addField("Language", file.language)
            addField("Lines", file.lines.formatted())
            addField("Encoding", "UTF-8")
            addField("Line endings", file.lineEndings)
            addField("Size", ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .file))
        } else {
            let label = NSTextField(labelWithString: "No active document.")
            label.font = Theme.uiFont
            label.textColor = .secondaryLabelColor
            addDetail(label)
        }
    }

    private func addDetail(_ view: NSView) {
        details.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true
    }

    private func addHeading(_ title: String, icon: String) {
        let label = NSTextField(labelWithString: title)
        label.font = Theme.uiTitleFont
        let image = NSImageView(image: NSImage(systemSymbolName: icon, accessibilityDescription: nil) ?? NSImage())
        image.contentTintColor = .secondaryLabelColor
        image.setAccessibilityElement(false)
        let heading = NSStackView(views: [image, label, NSView()])
        heading.spacing = 6
        addDetail(heading)
    }

    private func addField(_ title: String, _ value: String, code: Bool = false) {
        let label = NSTextField(labelWithString: title)
        label.font = Theme.uiFontSmall
        label.textColor = .secondaryLabelColor
        let text = NSTextField(wrappingLabelWithString: value)
        text.font = code ? Theme.lineNumFont : Theme.uiFont
        text.isSelectable = true
        let field = NSStackView(views: [label, text])
        field.orientation = .vertical
        field.alignment = .leading
        field.spacing = 2
        addDetail(field)
        text.widthAnchor.constraint(equalTo: field.widthAnchor).isActive = true
    }

    @objc private func selectSection() {
        if let selected = Section(rawValue: switcher.selectedSegment) { show(selected) }
    }

    @objc private func showReferences() {
        if let symbol { onShowReferences?(symbol.offset) }
    }
}

private final class InspectorScrollContent: NSView {
    override var isFlipped: Bool { true }
}
