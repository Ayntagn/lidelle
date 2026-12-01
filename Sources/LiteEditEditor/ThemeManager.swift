import AppKit
import LiteEditCore
import LiteEditSyntax
import struct LiteEditCore.RGBColor

/// Resolved once per selected theme and appearance. Drawing paths use these cached colors.
package final class ThemePalette {
    let spec: ThemeSpec
    package let background: NSColor
    package let foreground: NSColor
    package let gutterBackground: NSColor
    package let gutterText: NSColor
    package let gutterActiveText: NSColor
    package let selection: NSColor
    package let currentLine: NSColor
    package let cursor: NSColor
    package let tabBar: NSColor
    package let tabActive: NSColor
    package let accent: NSColor

    package let previewSecondaryText: NSColor
    let scrimFloor: Double

    private let comment: NSColor
    private let string: NSColor
    private let keyword: NSColor
    private let function: NSColor
    private let number: NSColor
    private let type: NSColor
    private let member: NSColor
    private let syntaxAccent: NSColor
    private let diagnosticColors: [EditorDiagnostic.Severity: NSColor]

    init(spec: ThemeSpec) {
        self.spec = spec
        func read(_ role: String) -> RGBColor {
            // Catalog specs contain every required role after base inheritance and validation.
            RGBColor(hex: spec.colors[role]!)!
        }

        let canvas = read("editor.background")
        let text = read("editor.foreground")
        let gutterInk = read("editor.gutterForeground")
        let activeGutterInk = read("editor.gutterActiveForeground")
        let gutterCanvas = read("editor.gutterBackground")
        let caret = read("editor.cursor")
        let commentInk = read("syntax.comment")
        let stringInk = read("syntax.string")
        let keywordInk = read("syntax.keyword")
        let functionInk = read("syntax.function")
        let numberInk = read("syntax.number")
        let typeInk = read("syntax.type")
        let memberInk = read("syntax.member")
        let accentInk = read("syntax.accent")
        let codeInks = [text, commentInk, stringInk, keywordInk, functionInk, numberInk, typeInk, memberInk, accentInk]
        let glassInks = codeInks + [gutterInk, activeGutterInk]
        let selectionFill = read("editor.selection").composited(over: canvas)
        let currentLineFill = read("editor.currentLine").composited(over: canvas)
        let diagnosticHex: [EditorDiagnostic.Severity: String] = spec.appearance == .dark
            ? [.error: "#FF858C", .warning: "#E8B667", .information: "#80D2CC", .hint: "#A8ADBA"]
            : [.error: "#B53540", .warning: "#965216", .information: "#156A71", .hint: "#646973"]
        let diagnostics = diagnosticHex.mapValues { hex in
            let ink = RGBColor(hex: hex)!
            return ink.contrastRatio(with: canvas) >= 3 && ink.contrastRatio(with: currentLineFill) >= 3 ? ink : text
        }

        background = canvas.nsColor
        foreground = text.nsColor
        gutterBackground = gutterCanvas.nsColor
        gutterText = gutterInk.nsColor
        gutterActiveText = activeGutterInk.nsColor
        previewSecondaryText = gutterInk.contrastRatio(with: currentLineFill) >= 4.5 ? gutterInk.nsColor : text.nsColor
        selection = selectionFill.nsColor
        currentLine = currentLineFill.nsColor
        cursor = caret.nsColor
        comment = commentInk.nsColor
        string = stringInk.nsColor
        keyword = keywordInk.nsColor
        function = functionInk.nsColor
        number = numberInk.nsColor
        type = typeInk.nsColor
        member = memberInk.nsColor
        syntaxAccent = accentInk.nsColor
        tabBar = read("chrome.tabBar").composited(over: canvas).nsColor
        tabActive = read("chrome.tabActive").composited(over: canvas).nsColor
        accent = spec.colors["chrome.accent"].flatMap(RGBColor.init(hex:))?.nsColor ?? .controlAccentColor
        diagnosticColors = diagnostics.mapValues(\.nsColor)

        let textFloor = RGBColor.scrimFloor(background: canvas, foregrounds: glassInks) ?? 1
        let markerFloor = RGBColor.scrimFloor(background: canvas, foregrounds: [caret] + Array(diagnostics.values),
                                              minimumContrast: 3) ?? 1
        scrimFloor = max(textFloor, markerFloor)
    }

    package func color(for role: SyntaxTokenRole) -> NSColor {
        switch role {
        case .plain, .variable, .punctuation: return foreground
        case .keyword, .operatorToken: return keyword
        case .string: return string
        case .comment: return comment
        case .number, .boolean, .constant: return number
        case .type: return type
        case .function: return function
        case .escape, .attribute: return syntaxAccent
        case .property, .parameter: return member
        }
    }

    func diagnosticColor(for severity: EditorDiagnostic.Severity) -> NSColor {
        diagnosticColors[severity] ?? severity.color
    }
}

extension LiteEditCore.RGBColor {
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

@MainActor
package final class ThemeManager: NSObject {
    package static let didChangeNotification = Notification.Name("LiteEdit.ThemeManager.didChange")
    package static let editorFontDidChangeNotification = Notification.Name("Lidelle.EditorFontDidChange")

    private let settings: ModuleSettingsStore
    private let catalog: ThemeCatalog
    private let reduceTransparency: () -> Bool
    private let increaseContrast: () -> Bool
    private let events: EventBus
    private var subscription: EventBus.Token?
    private var accessibilityObservation: NSObjectProtocol?
    private var palettes: [ThemeAppearance: ThemePalette] = [:]
    private var requestedOpacity = 1.0
    private var reducesTransparency = false
    private var increasesContrast = false
    package private(set) var surfaceMode = GlassSurfaceMode.chromeGlass

    package init(
        settings: ModuleSettingsStore, catalog: ThemeCatalog,
        reduceTransparency: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency },
        increaseContrast: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    ) {
        self.settings = settings
        self.catalog = catalog
        self.reduceTransparency = reduceTransparency
        self.increaseContrast = increaseContrast
        events = settings.events
        super.init()
        Theme.editorFontSize = CGFloat(settings.editorFontSize)
        refresh()
        subscription = events.subscribe { [weak self] event in
            switch event {
            case .moduleSettingsChanged(.glassSurfaceMode), .moduleSettingsChanged(.editorBackdropOpacity),
                 .moduleSettingsChanged(.themeSelection):
                self?.refresh()
            case .moduleSettingsChanged(.editorFontSize):
                guard let self else { return }
                Theme.editorFontSize = CGFloat(self.settings.editorFontSize)
                NotificationCenter.default.post(name: Self.editorFontDidChangeNotification, object: self)
            default: break
            }
        }
        accessibilityObservation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    deinit {
        if let accessibilityObservation {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObservation)
        }
        if let subscription {
            Task { @MainActor [events] in events.unsubscribe(subscription) }
        }
    }

    package var usesTranslucentEditor: Bool {
        surfaceMode == .translucentGlass && !reducesTransparency
    }

    package func palette(for appearance: NSAppearance) -> ThemePalette {
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return palettes[dark ? .dark : .light]!
    }

    package func effectiveScrimOpacity(for appearance: NSAppearance) -> Double {
        guard usesTranslucentEditor else { return 1 }
        return max(requestedOpacity, minimumScrimOpacity(for: appearance))
    }

    package func minimumScrimOpacity(for appearance: NSAppearance) -> Double {
        guard !reducesTransparency else { return 1 }
        return max(palette(for: appearance).scrimFloor, increasesContrast ? 0.95 : 0.60)
    }

    package func refresh() {
        let mode = settings.glassSurfaceMode
        let opacity = settings.editorBackdropOpacity
        let reduce = reduceTransparency()
        let increase = increaseContrast()
        var changed = mode != surfaceMode || opacity != requestedOpacity
            || reduce != reducesTransparency || increase != increasesContrast

        surfaceMode = mode
        requestedOpacity = opacity
        reducesTransparency = reduce
        increasesContrast = increase

        for (appearance, id, defaultID) in [
            (ThemeAppearance.light, settings.lightThemeID, "xcode-light"),
            (.dark, settings.darkThemeID, "xcode-dark"),
        ] {
            let fallback = ThemeCatalog.builtIns.first { $0.id == defaultID }!
            let existing = palettes[appearance]
            let selection = catalog.theme(id: id)
            let spec = if let selection, selection.appearance == appearance {
                selection
            } else if selection == nil, let existing, existing.spec.id == id {
                existing.spec
            } else {
                fallback
            }
            guard existing?.spec != spec else { continue }
            palettes[appearance] = ThemePalette(spec: spec)
            changed = true
        }

        if changed { NotificationCenter.default.post(name: Self.didChangeNotification, object: self) }
    }

}
