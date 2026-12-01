import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditEditor

@MainActor
package final class MarkdownPreviewViewController: NSViewController {
    // TextKit 1 lays out NSTextTableBlock paragraphs in native tables.
    private let textView = PreviewTextView(usingTextLayoutManager: false)
    private let scroll = NSScrollView()
    private let onHide: () -> Void
    private let themeManager: ThemeManager?
    private var palette: ThemePalette?
    private var markdown = AttributedString()

    package init(themeManager: ThemeManager? = nil, onHide: @escaping () -> Void) {
        self.themeManager = themeManager
        self.onHide = onHide
        super.init(nibName: nil, bundle: nil)
        if let themeManager {
            NotificationCenter.default.addObserver(self, selector: #selector(refreshTheme),
                                                   name: ThemeManager.didChangeNotification, object: themeManager)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshFontSize),
                                               name: ThemeManager.editorFontDidChangeNotification, object: themeManager)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override func loadView() {
        view = AppearanceBackgroundView(fillColor: Theme.background)

        let title = NSTextField(labelWithString: L10n.text("Markdown Preview"))
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.textColor = Theme.sidebarText
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let hide = NSButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: L10n.text("Hide Preview")) ?? NSImage(),
                            target: self, action: #selector(closePreview))
        hide.bezelStyle = .inline
        hide.controlSize = .small
        hide.setAccessibilityLabel(L10n.text("Hide Preview"))
        hide.toolTip = L10n.text("Hide Preview and return to the Markdown source")
        hide.setContentCompressionResistancePriority(.required, for: .horizontal)

        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.documentView = textView

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.allowsUndo = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainerInset = NSSize(width: 22, height: 18)
        textView.linkTextAttributes = [
            .foregroundColor: Theme.type, .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        textView.setAccessibilityLabel(L10n.text("Rendered Markdown"))

        let separator = NSBox()
        separator.boxType = .separator
        for subview in [title, hide, separator, scroll] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            title.centerYAnchor.constraint(equalTo: hide.centerYAnchor),
            title.trailingAnchor.constraint(lessThanOrEqualTo: hide.leadingAnchor, constant: -8),
            hide.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            hide.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
            separator.topAnchor.constraint(equalTo: hide.bottomAnchor, constant: 5),
            separator.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        textView.onAppearanceChange = { [weak self] in self?.refreshTheme() }
        refreshTheme()
    }

    @objc private func refreshTheme() {
        guard isViewLoaded, let palette = themeManager?.palette(for: view.effectiveAppearance), self.palette !== palette else { return }
        self.palette = palette
        (view as? AppearanceBackgroundView)?.fillColor = palette.background
        textView.linkTextAttributes = [
            .foregroundColor: palette.color(for: .type), .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        textView.selectedTextAttributes = [.backgroundColor: palette.selection, .foregroundColor: palette.foreground]
        updatePreview(resetViewport: false)
    }

    package func display(_ markdown: AttributedString, resetViewport: Bool) {
        self.markdown = markdown
        updatePreview(resetViewport: resetViewport)
    }

    @objc private func refreshFontSize() {
        guard isViewLoaded else { return }
        let viewport = EditorViewportState(textView: textView, scrollView: scroll)
        updatePreview(resetViewport: false)
        viewport.restore(textView: textView, scrollView: scroll, restoreSelection: false)
    }

    private func updatePreview(resetViewport: Bool) {
        let preview = MarkdownPreviewRenderer.render(markdown, palette: palette)
        let clip = scroll.contentView
        var previous = clip.bounds
        let selected = textView.selectedRange()
        if resetViewport { previous.origin = .zero }
        textView.textStorage?.setAttributedString(preview)
        if resetViewport { textView.setSelectedRange(NSRange(location: 0, length: 0)) }
        else if NSMaxRange(selected) <= preview.length { textView.setSelectedRange(selected) }
        clip.scroll(to: clip.constrainBoundsRect(previous).origin)
        scroll.reflectScrolledClipView(clip)
    }

    @objc private func closePreview() {
        onHide()
    }
}

private final class PreviewTextView: NSTextView {
    var onAppearanceChange: (() -> Void)?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
        setNeedsDisplay(visibleRect)
    }
}
