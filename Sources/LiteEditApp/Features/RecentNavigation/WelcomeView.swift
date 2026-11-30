import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore

final class WelcomeView: NSScrollView {
    enum Action {
        case openFolder, openFile, newFile, back
        case project(URL)
    }

    var onAction: ((Action) -> Void)?
    let openFolderButton = WelcomeButton("Open Folder…", symbol: "folder")
    private let actions = NSStackView()
    private var minimumHorizontalWidth: CGFloat = 260
    private let recent = NSStackView()
    private let card = GlassSurfaceView(material: .sidebar, cornerRadius: 16)
    private let closeButton = WelcomeButton("Back to Workspace", symbol: "arrow.uturn.backward")
    private var displayedProjects: [URL]?

    var surfaceMode: GlassSurfaceMode {
        get { card.surfaceMode }
        set { card.surfaceMode = newValue }
    }

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        contentView.clipsToBounds = true
        automaticallyAdjustsContentInsets = false
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        let canvas = FlippedWelcomeCanvas()
        canvas.translatesAutoresizingMaskIntoConstraints = false
        documentView = canvas

        let icon = NSImageView(image: NSApp.applicationIconImage
            ?? NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
            ?? NSImage())
        icon.imageScaling = .scaleProportionallyDown
        icon.setAccessibilityElement(false)
        let title = NSTextField(labelWithString: "LiteEdit")
        title.font = .systemFont(ofSize: 28, weight: .semibold)

        let openFile = WelcomeButton("Open File…", symbol: "doc")
        let newFile = WelcomeButton("New File", symbol: "doc.badge.plus")
        for button in [openFolderButton, openFile, newFile] { actions.addArrangedSubview(button) }
        actions.spacing = 8
        minimumHorizontalWidth = max(260, actions.arrangedSubviews.reduce(24 + 2 * actions.spacing) {
            $0 + $1.intrinsicContentSize.width
        })
        actions.setHuggingPriority(.required, for: .vertical)
        openFolderButton.onClick = { [weak self] in self?.onAction?(.openFolder) }
        openFile.onClick = { [weak self] in self?.onAction?(.openFile) }
        newFile.onClick = { [weak self] in self?.onAction?(.newFile) }
        closeButton.onClick = { [weak self] in self?.onAction?(.back) }

        recent.orientation = .vertical
        recent.alignment = .leading
        recent.spacing = 2
        card.contentView.addSubview(recent)
        recent.translatesAutoresizingMaskIntoConstraints = false
        let body = NSStackView(views: [icon, title, actions, card, closeButton])
        body.orientation = .vertical
        body.alignment = .centerX
        body.spacing = 12
        body.detachesHiddenViews = true
        body.setCustomSpacing(20, after: actions)
        body.translatesAutoresizingMaskIntoConstraints = false
        canvas.addSubview(body)

        let center = body.centerYAnchor.constraint(equalTo: canvas.centerYAnchor)
        center.priority = .defaultLow
        let preferredCardWidth = card.widthAnchor.constraint(equalToConstant: 360)
        preferredCardWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            canvas.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            canvas.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            canvas.topAnchor.constraint(equalTo: contentView.topAnchor),
            canvas.heightAnchor.constraint(greaterThanOrEqualTo: contentView.heightAnchor),
            body.centerXAnchor.constraint(equalTo: canvas.centerXAnchor),
            body.leadingAnchor.constraint(greaterThanOrEqualTo: canvas.leadingAnchor, constant: 12),
            body.trailingAnchor.constraint(lessThanOrEqualTo: canvas.trailingAnchor, constant: -12),
            actions.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor),
            body.topAnchor.constraint(greaterThanOrEqualTo: canvas.topAnchor, constant: 22),
            body.bottomAnchor.constraint(lessThanOrEqualTo: canvas.bottomAnchor, constant: -22),
            icon.widthAnchor.constraint(equalToConstant: 64),
            icon.heightAnchor.constraint(equalToConstant: 64),
            preferredCardWidth,
            card.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor),
            recent.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 11),
            recent.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor, constant: -11),
            recent.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 12),
            recent.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -12),
            center,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        let compact = newSize.width < minimumHorizontalWidth
        let orientation: NSUserInterfaceLayoutOrientation = compact ? .vertical : .horizontal
        if actions.orientation != orientation {
            actions.orientation = orientation
            actions.alignment = compact ? .centerX : .centerY
        }
    }

    func update(projects: [URL], canReturn: Bool) {
        closeButton.isHidden = !canReturn
        guard displayedProjects != projects else { return }
        displayedProjects = projects
        card.isHidden = projects.isEmpty
        for item in recent.arrangedSubviews {
            recent.removeArrangedSubview(item)
            item.removeFromSuperview()
        }
        guard !projects.isEmpty else { return }
        let heading = NSTextField(labelWithString: L10n.text("Recent Projects"))
        heading.font = .systemFont(ofSize: 12, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        recent.addArrangedSubview(heading)
        recent.setCustomSpacing(7, after: heading)
        for url in projects {
            let path = (url.path as NSString).abbreviatingWithTildeInPath
            let button = WelcomeButton(url.lastPathComponent, symbol: "folder", localized: false)
            button.alignment = .left
            button.showsBorderOnlyWhileMouseInside = true
            button.toolTip = path
            button.onClick = { [weak self] in self?.onAction?(.project(url)) }
            let title = NSMutableAttributedString(string: url.lastPathComponent, attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: NSColor.labelColor,
            ])
            title.append(NSAttributedString(string: "\n" + path, attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            button.attributedTitle = title
            button.cell?.usesSingleLineMode = false
            button.lineBreakMode = .byTruncatingMiddle
            button.setAccessibilityLabel(L10n.format("%@, %@", url.lastPathComponent, path))
            recent.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: recent.widthAnchor).isActive = true
            button.heightAnchor.constraint(equalToConstant: 42).isActive = true
        }
    }
}

private final class FlippedWelcomeCanvas: NSView {
    override var isFlipped: Bool { true }
}

final class WelcomeButton: NSButton {
    var onClick: (() -> Void)?

    init(_ title: String, symbol: String, localized: Bool = true) {
        super.init(frame: .zero)
        self.title = localized ? L10n.text(title) : title
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        imagePosition = .imageLeading
        bezelStyle = .rounded
        font = .systemFont(ofSize: 12)
        target = self
        action = #selector(click)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func click() { onClick?() }
}
