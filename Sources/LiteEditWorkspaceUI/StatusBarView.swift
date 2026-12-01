import LiteEditPluginAPI
import AppKit
import LiteEditCore

package final class StatusBarView: AppearanceBackgroundView, NSViewToolTipOwner {
    package let branchButton = StatusBarControl(.branch)
    package let diagnosticsButton = StatusBarControl(.diagnostics)
    package let languageServerButton = StatusBarControl(.title)
    package let drawerButton = StatusBarControl(.drawer)
    package var onSwitchGitBranch: (() -> Void)?
    package var onShowDiagnostics: (() -> Void)?
    package var onLanguageServerClick: ((NSView) -> Void)?
    package var onToggleDrawer: (() -> Void)?

    private let textFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private var language = L10n.text("Plain Text")
    private var encoding = ""
    private var lineColumn = L10n.format("Line: %ld  Col: %ld", 1, 1)
    private var showsLineColumn = true
    private var languageFrame = NSRect.zero
    private var encodingFrame = NSRect.zero
    private var cursorFrame = NSRect.zero
    private var dividerFrame = NSRect.zero
    private lazy var languageElement = ChromeAccessibilityElement(role: .staticText, host: self)
    private lazy var encodingElement = ChromeAccessibilityElement(role: .staticText, host: self)
    private lazy var cursorElement = ChromeAccessibilityElement(role: .staticText, host: self)

    package override init(frame: NSRect) {
        super.init(frame: frame)
        fillColor = .windowBackgroundColor
        clipsToBounds = true
        for control in [branchButton, diagnosticsButton, languageServerButton, drawerButton] { addSubview(control) }
        for control in [branchButton, diagnosticsButton, languageServerButton] { control.isHidden = true }
        branchButton.onClick = { [weak self] in self?.onSwitchGitBranch?() }
        diagnosticsButton.onClick = { [weak self] in self?.onShowDiagnostics?() }
        languageServerButton.onClick = { [weak self] in
            guard let self else { return }
            self.onLanguageServerClick?(self.languageServerButton)
        }
        drawerButton.onClick = { [weak self] in self?.onToggleDrawer?() }
        drawerButton.toolTip = L10n.text("Toggle Utility Drawer (⌘⇧Y)")
        drawerButton.setAccessibilityLabel(drawerButton.toolTip)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override var wantsUpdateLayer: Bool { false }

    package override func layout() {
        super.layout()
        let gap: CGFloat = 8
        let left = min(gap, bounds.width / 2)
        let right = max(left, bounds.maxX - 10)
        let drawerWidth = min(23, right - left)
        drawerButton.frame = centeredRect(x: right - drawerWidth, width: drawerWidth, height: 22)
        let dividerX = max(left, drawerButton.frame.minX - gap - 1)
        dividerFrame = centeredRect(x: dividerX, width: min(1, drawerButton.frame.minX - dividerX), height: 13)
        let textEnd = max(left, dividerX - gap)

        var branch = branchButton.preferredWidth
        var diagnostics = diagnosticsButton.preferredWidth
        var server = languageServerButton.preferredWidth
        var lang = ChromeDrawing.textWidth(language, font: textFont)
        var cursor = showsLineColumn ? min(150, ChromeDrawing.textWidth(lineColumn, font: textFont)) : 0

        func remaining() -> CGFloat {
            let widths = [branch, diagnostics, server, lang, cursor].filter { $0 > 0 }
            return textEnd - left - widths.reduce(0, +) - gap * CGFloat(max(0, widths.count - 1))
        }

        server = max(0, server + min(0, remaining()))
        if server < 16 { server = 0 }
        if remaining() < 0, branch > 0 { branch = branchButton.minimumWidth }
        if remaining() < 0 { lang = 0 }
        cursor = max(0, cursor + min(0, remaining()))
        if cursor < 16 { cursor = 0 }
        if remaining() < 0 { branch = 0 }
        diagnostics = max(0, diagnostics + min(0, remaining()))

        var leading = left
        func placeLeading(width: CGFloat, height: CGFloat) -> NSRect {
            guard width > 0 else { return .zero }
            let result = centeredRect(x: leading, width: width, height: height)
            leading += width + gap
            return result
        }
        branchButton.frame = placeLeading(width: branch, height: 14)
        diagnosticsButton.frame = placeLeading(width: diagnostics, height: 21)
        languageServerButton.frame = placeLeading(width: server, height: 22)
        cursorFrame = cursor > 0 ? centeredRect(x: textEnd - cursor, width: cursor, height: 22) : .zero
        let langEnd = cursor > 0 ? cursorFrame.minX - gap : textEnd
        languageFrame = lang > 0 ? centeredRect(x: langEnd - lang, width: lang, height: 22) : .zero
        let encodingEnd = languageFrame.isEmpty ? langEnd : languageFrame.minX - gap
        let encodingWidth = encoding.isEmpty ? 0 : ChromeDrawing.textWidth(encoding, font: textFont)
        let fitsEncoding = encodingWidth > 0 && encodingEnd - encodingWidth >= leading
        encodingFrame = fitsEncoding ? centeredRect(x: encodingEnd - encodingWidth, width: encodingWidth, height: 22) : .zero

        removeAllToolTips()
        if !encodingFrame.isEmpty { addToolTip(encodingFrame, owner: self, userData: nil) }
        if !languageFrame.isEmpty { addToolTip(languageFrame, owner: self, userData: nil) }
        if !cursorFrame.isEmpty { addToolTip(cursorFrame, owner: self, userData: nil) }
        needsDisplay = true
    }

    private func centeredRect(x: CGFloat, width: CGFloat, height: CGFloat) -> NSRect {
        let height = min(bounds.height, height)
        return NSRect(x: x, y: bounds.midY - height / 2, width: width, height: height)
    }

    package override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.separatorColor.setFill()
            NSRect(x: bounds.minX, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
            dividerFrame.fill()
            ChromeDrawing.drawText(encoding, font: textFont, in: encodingFrame)
            ChromeDrawing.drawText(language, font: textFont, in: languageFrame)
            ChromeDrawing.drawText(lineColumn, font: textFont, in: cursorFrame)
        }
    }

    package func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                      userData data: UnsafeMutableRawPointer?) -> String {
        if cursorFrame.contains(point) { return lineColumn }
        if encodingFrame.contains(point) { return encoding }
        return language
    }

    package override func accessibilityChildren() -> [Any]? {
        var children: [Any] = [branchButton, diagnosticsButton, languageServerButton].filter {
            !$0.isHidden && !$0.frame.isEmpty
        }
        if !encodingFrame.isEmpty {
            encodingElement.frameInHost = encodingFrame
            encodingElement.setAccessibilityLabel(encoding)
            children.append(encodingElement)
        }
        if !languageFrame.isEmpty {
            languageElement.frameInHost = languageFrame
            languageElement.setAccessibilityLabel(language)
            children.append(languageElement)
        }
        if !cursorFrame.isEmpty {
            cursorElement.frameInHost = cursorFrame
            cursorElement.setAccessibilityLabel(lineColumn)
            children.append(cursorElement)
        }
        if !drawerButton.frame.isEmpty { children.append(drawerButton) }
        return children
    }

    package func updateBranch(_ branch: String?) {
        branchButton.title = branch ?? ""
        branchButton.isHidden = branch == nil
        branchButton.toolTip = branch.map { L10n.format("%@ · Switch Branch…", $0) }
        branchButton.setAccessibilityLabel(branch.map { L10n.format("Git branch %@. Switch branch.", $0) })
        needsLayout = true
    }

    package func updateCursor(line: Int, col: Int) {
        let next = L10n.format("Line: %ld  Col: %ld", line, col)
        guard lineColumn != next else { return }
        lineColumn = next
        needsLayout = true
    }

    package func updateMedia(_ label: String) {
        language = label
        encoding = ""
        showsLineColumn = false
        needsLayout = true
    }

    package func updateLanguage(_ lang: DocumentLanguage, encoding: String = "") {
        language = L10n.languageName(lang)
        self.encoding = encoding
        showsLineColumn = true
        needsLayout = true
    }

    package func updateLanguageServer(_ status: String?, errors: Int, warnings: Int, showsDiagnostics: Bool = true) {
        updateLanguageServerBadge(status)
        diagnosticsButton.isHidden = (!showsDiagnostics || status == nil) && errors == 0 && warnings == 0
        diagnosticsButton.setCounts(errors: errors, warnings: warnings)
        let counts = L10n.format("%@, %@. Show diagnostics.", L10n.errorCount(errors), L10n.warningCount(warnings))
        let description = status.map { "\($0). \(counts)" } ?? counts
        diagnosticsButton.toolTip = description
        diagnosticsButton.setAccessibilityLabel(description)
        needsLayout = true
    }

    package func updateLanguageServerBadge(_ title: String?) {
        guard languageServerButton.title != (title ?? "") || languageServerButton.isHidden != (title == nil) else { return }
        languageServerButton.title = title ?? ""
        languageServerButton.isHidden = title == nil
        languageServerButton.toolTip = title
        languageServerButton.setAccessibilityLabel(title)
        needsLayout = true
    }

    package func setDrawerVisible(_ visible: Bool) {
        drawerButton.drawerVisible = visible
        let label = visible ? L10n.text("Hide Utility Drawer (⌘⇧Y)") : L10n.text("Show Utility Drawer (⌘⇧Y)")
        drawerButton.toolTip = label
        drawerButton.setAccessibilityLabel(label)
        drawerButton.setAccessibilityValue(visible ? 1 : 0)
    }
}

/// A status item has a single native hit target that also supplies its accessibility action.
package final class StatusBarControl: NSView {
    fileprivate enum Style { case branch, diagnostics, title, drawer }

    package fileprivate(set) var title = "" { didSet { needsDisplay = true } }
    fileprivate var onClick: (() -> Void)?
    fileprivate var drawerVisible = false { didSet { needsDisplay = true } }

    private let style: Style
    private let titleFont = NSFont.systemFont(ofSize: 11)
    private let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    private let branchIcon = WorkspaceIconBadge(symbol: "arrow.triangle.branch")
    private var errorCount = 0
    private var warningCount = 0
    private var errorText = "0"
    private var warningText = "0"
    private var tracking: NSTrackingArea?
    private var hovered = false
    private var pressed = false

    fileprivate init(_ style: Style) {
        self.style = style
        super.init(frame: .zero)
        clipsToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    fileprivate func setCounts(errors: Int, warnings: Int) {
        errorCount = errors
        warningCount = warnings
        errorText = String(errors)
        warningText = String(warnings)
        needsDisplay = true
    }

    private var errorIcon: WorkspaceIconBadge {
        .init(symbol: "xmark.circle.fill", color: errorCount > 0 ? .systemRed : .secondaryLabelColor)
    }

    private var warningIcon: WorkspaceIconBadge {
        .init(symbol: "exclamationmark.triangle.fill", color: warningCount > 0 ? .systemOrange : .secondaryLabelColor)
    }

    fileprivate var preferredWidth: CGFloat {
        guard !isHidden else { return 0 }
        switch style {
        case .branch:
            return min(150, ChromeDrawing.textWidth(title, font: titleFont) + iconWidth(branchIcon) + 6)
        case .diagnostics:
            return iconWidth(errorIcon) + iconWidth(warningIcon) + 21
                + ChromeDrawing.textWidth(errorText, font: countFont) + ChromeDrawing.textWidth(warningText, font: countFont)
        case .title:
            return min(176, ChromeDrawing.textWidth(title, font: titleFont) + 4)
        case .drawer:
            return 23
        }
    }

    fileprivate var minimumWidth: CGFloat { iconWidth(branchIcon) }

    private func iconWidth(_ icon: WorkspaceIconBadge) -> CGFloat { icon.image(size: 10)?.alignmentRect.width ?? 0 }

    package override func draw(_ dirtyRect: NSRect) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if hovered || pressed { ChromeDrawing.drawHighlight(in: bounds.insetBy(dx: 2, dy: 2), pressed: pressed) }
            switch style {
            case .branch:
                let width = min(bounds.width, iconWidth(branchIcon))
                ChromeDrawing.drawIcon(branchIcon, size: 10,
                                       in: NSRect(x: 0, y: 0, width: width, height: bounds.height))
                ChromeDrawing.drawText(title, font: titleFont,
                                       in: NSRect(x: width + 4, y: 0, width: max(0, bounds.width - width - 6), height: bounds.height),
                                       middleTruncation: true)
            case .diagnostics:
                let second = drawCount(errorText, icon: errorIcon, x: 4)
                _ = drawCount(warningText, icon: warningIcon, x: second + 7)
            case .title:
                ChromeDrawing.drawText(title, font: titleFont, in: bounds.insetBy(dx: 2, dy: 0))
            case .drawer:
                let icon = WorkspaceIconBadge(symbol: "rectangle.bottomthird.inset.filled",
                                              color: drawerVisible ? .controlAccentColor : .secondaryLabelColor)
                ChromeDrawing.drawIcon(icon, size: 13, in: bounds)
            }
            if window?.firstResponder === self { ChromeDrawing.drawFocus(in: bounds) }
        }
    }

    private func drawCount(_ title: String, icon: WorkspaceIconBadge, x: CGFloat) -> CGFloat {
        let iconRect = NSRect(x: x, y: 0, width: iconWidth(icon), height: bounds.height)
        let labelWidth = ChromeDrawing.textWidth(title, font: countFont)
        ChromeDrawing.drawIcon(icon, size: 10, in: iconRect)
        let label = NSRect(x: iconRect.maxX + 3, y: 0, width: labelWidth, height: bounds.height)
        ChromeDrawing.drawText(title, font: countFont, in: label)
        return label.maxX
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    package override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    package override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    package override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }

    package override func mouseDown(with event: NSEvent) {
        pressed = true
        needsDisplay = true
    }

    package override func mouseUp(with event: NSEvent) {
        let activate = pressed && bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        needsDisplay = true
        if activate { performClick(nil) }
    }

    package override var acceptsFirstResponder: Bool { !isHidden && !frame.isEmpty }
    package override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    package override func resignFirstResponder() -> Bool { needsDisplay = true; return true }

    package override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else {
            super.keyDown(with: event)
            return
        }
        switch event.specialKey {
        case .enter, .carriageReturn, .newline: performClick(nil)
        case nil where event.charactersIgnoringModifiers == " ": performClick(nil)
        default: super.keyDown(with: event)
        }
    }

    package func performClick(_ sender: Any?) {
        guard !isHidden else { return }
        onClick?()
    }

    package override func accessibilityPerformPress() -> Bool {
        guard !isHidden else { return false }
        performClick(nil)
        return true
    }
}
