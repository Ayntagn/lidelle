import Foundation

package enum ThemeAppearance: String, Codable, Sendable {
    case light, dark
}

package struct RGBColor: Equatable, Sendable {
    package let red: Double
    package let green: Double
    package let blue: Double
    package let alpha: Double

    package init(red: Double, green: Double, blue: Double, alpha: Double = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    package init?(hex: String) {
        let bytes = hex.utf8
        guard (bytes.count == 7 || bytes.count == 9), bytes.first == 35 else { return nil }
        var value: UInt32 = 0
        for byte in bytes.dropFirst() {
            let digit: UInt8
            switch byte {
            case 48...57: digit = byte - 48
            case 65...70: digit = byte - 55
            case 97...102: digit = byte - 87
            default: return nil
            }
            value = (value << 4) | UInt32(digit)
        }
        if bytes.count == 7 { value = (value << 8) | 255 }
        self.init(red: Double(value >> 24) / 255,
                  green: Double((value >> 16) & 255) / 255,
                  blue: Double((value >> 8) & 255) / 255,
                  alpha: Double(value & 255) / 255)
    }

    package var relativeLuminance: Double {
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    package func contrastRatio(with other: RGBColor) -> Double {
        let a = relativeLuminance
        let b = other.relativeLuminance
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    package func composited(over backdrop: RGBColor) -> RGBColor {
        let remaining = backdrop.alpha * (1 - alpha)
        let combined = alpha + remaining
        guard combined > 0 else { return .init(red: 0, green: 0, blue: 0, alpha: 0) }
        return .init(red: (red * alpha + backdrop.red * remaining) / combined,
                     green: (green * alpha + backdrop.green * remaining) / combined,
                     blue: (blue * alpha + backdrop.blue * remaining) / combined,
                     alpha: combined)
    }

    /// For opaque text, sRGB composition over black and white bounds the luminance
    /// of every possible backdrop. Each text color must pass on the same side of
    /// that entire interval to avoid a contrast failure on an intermediate gray.
    package static func scrimFloor(background: RGBColor, foregrounds: [RGBColor],
                                   minimumContrast: Double = 4.5) -> Double? {
        let black = RGBColor(red: 0, green: 0, blue: 0)
        let white = RGBColor(red: 1, green: 1, blue: 1)
        let luminances = foregrounds.map(\.relativeLuminance)
        func passes(_ opacity: Double) -> Bool {
            let scrim = RGBColor(red: background.red, green: background.green,
                                 blue: background.blue, alpha: opacity)
            let darkest = scrim.composited(over: black).relativeLuminance + 0.05
            let lightest = scrim.composited(over: white).relativeLuminance + 0.05
            return luminances.allSatisfy {
                let text = $0 + 0.05
                return text / lightest >= minimumContrast || darkest / text >= minimumContrast
            }
        }
        guard passes(1) else { return nil }
        if passes(0) { return 0 }
        var low = 0.0
        var high = 1.0
        for _ in 0..<32 {
            let mid = (low + high) / 2
            if passes(mid) { high = mid } else { low = mid }
        }
        return high
    }
}

package struct ThemeSpec: Codable, Equatable, Sendable {
    package let version: Int
    package let id: String
    package let name: String
    package let appearance: ThemeAppearance
    package let base: String?
    package let colors: [String: String]
    package var isBuiltIn: Bool { base == nil && ThemeCatalog.builtIns.contains { $0.id == id } }
}

package struct ThemeFileError: LocalizedError, Sendable {
    package let url: URL
    package let reason: String
    package var errorDescription: String? { "\(url.lastPathComponent): \(reason)" }
}

/// File operations serialize independently of the in-memory snapshot so AppKit
/// can continue resolving colors while Settings loads or imports themes.
package final class ThemeCatalog: @unchecked Sendable {
    package let directoryURL: URL
    private let fileLock = NSLock()
    private let snapshotLock = NSLock()
    private var imported: [String: ThemeSpec] = [:]
    private static let byteLimit = 32 * 1024
    private static let themeLimit = 128

    package init(directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/liteedit/themes", isDirectory: true)) {
        self.directoryURL = directoryURL
    }

    package var themes: [ThemeSpec] {
        Self.builtIns + snapshotLock.withLock {
            imported.values.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        }
    }

    package func theme(id: String) -> ThemeSpec? {
        Self.builtIns.first { $0.id == id } ?? snapshotLock.withLock { imported[id] }
    }

    @discardableResult
    package func reload() -> [ThemeFileError] {
        fileLock.withLock { loadFromDisk() }
    }

    @discardableResult
    package func importTheme(from url: URL) throws -> ThemeSpec {
        try fileLock.withLock {
            let (data, theme) = try read(url)
            _ = loadFromDisk()
            let destination = directoryURL.appendingPathComponent(theme.id + ".json")
            guard self.theme(id: theme.id) == nil, !FileManager.default.fileExists(atPath: destination.path) else {
                throw ThemeFileError(url: url, reason: "A theme with ID ‘\(theme.id)’ already exists.")
            }
            guard snapshotLock.withLock({ imported.count < Self.themeLimit }) else {
                throw ThemeFileError(url: url, reason: "The catalog already contains \(Self.themeLimit) custom themes.")
            }
            do {
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                try data.write(to: destination, options: .atomic)
            } catch {
                throw ThemeFileError(url: url, reason: "Could not install the theme. \(error.localizedDescription)")
            }
            snapshotLock.withLock { imported[theme.id] = theme }
            return theme
        }
    }

    private func loadFromDisk() -> [ThemeFileError] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directoryURL,
                includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles)
                .filter { $0.pathExtension.lowercased() == "json" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch {
            return [ThemeFileError(url: directoryURL, reason: error.localizedDescription)]
        }

        var snapshot = snapshotLock.withLock { imported }
        var seen: Set<String> = []
        var errors: [ThemeFileError] = []
        for file in files {
            do {
                let (_, theme) = try read(file)
                guard seen.insert(theme.id).inserted else {
                    throw ThemeFileError(url: file, reason: "Duplicate theme ID ‘\(theme.id)’.")
                }
                guard snapshot[theme.id] != nil || snapshot.count < Self.themeLimit else {
                    throw ThemeFileError(url: file, reason: "The catalog already contains \(Self.themeLimit) custom themes.")
                }
                snapshot[theme.id] = theme
            } catch let error as ThemeFileError {
                errors.append(error)
            } catch {
                errors.append(ThemeFileError(url: file, reason: error.localizedDescription))
            }
        }
        snapshotLock.withLock { imported = snapshot }
        return errors
    }

    private func read(_ url: URL) throws -> (Data, ThemeSpec) {
        func invalid(_ reason: String) -> ThemeFileError { ThemeFileError(url: url, reason: reason) }
        let data: Data
        do {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else { throw invalid("Choose a regular JSON file.") }
            guard (values.fileSize ?? 0) <= Self.byteLimit else { throw invalid("Theme exceeds 32 KiB.") }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: Self.byteLimit + 1) ?? Data()
        } catch let error as ThemeFileError {
            throw error
        } catch {
            throw invalid(error.localizedDescription)
        }
        guard data.count <= Self.byteLimit else { throw invalid("Theme exceeds 32 KiB.") }

        let spec: ThemeSpec
        do { spec = try JSONDecoder().decode(ThemeSpec.self, from: data) }
        catch { throw invalid("Invalid theme JSON. \(error.localizedDescription)") }
        guard spec.version == 1 else { throw invalid("Unsupported theme version \(spec.version).") }
        guard !spec.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw invalid("Theme name is empty.")
        }
        guard (1...120).contains(spec.id.utf8.count), spec.id.utf8.allSatisfy({
            switch $0 {
            case 45, 48...57, 65...90, 95, 97...122: return true
            default: return false
            }
        }) else { throw invalid("Theme ID must use 1–120 letters, digits, hyphens or underscores.") }
        guard !Self.builtIns.contains(where: { $0.id.lowercased() == spec.id.lowercased() }) else {
            throw invalid("Theme ID collides with a built-in theme.")
        }

        let baseID = spec.base ?? (spec.appearance == .dark ? "xcode-dark" : "xcode-light")
        guard let base = Self.builtIns.first(where: { $0.id == baseID }),
              base.appearance == spec.appearance else {
            throw invalid("Base must be a built-in \(spec.appearance.rawValue) theme.")
        }
        let allowed = Set(Self.roleOrder + ["editor.gutterBackground", "editor.cursor", "chrome.accent"])
        for role in spec.colors.keys.sorted() {
            guard allowed.contains(role) else { throw invalid("Unknown color role ‘\(role)’.") }
            guard spec.colors[role].flatMap(RGBColor.init(hex:)) != nil else {
                throw invalid("Invalid hex color for ‘\(role)’.")
            }
        }

        let colors = base.colors.merging(spec.colors) { _, value in value }
        let rgb = colors.compactMapValues(RGBColor.init(hex:))
        let failure = Self.contrastFailure(in: rgb)
        if let failure { throw invalid(failure) }
        return (data, ThemeSpec(version: spec.version, id: spec.id, name: spec.name,
                                appearance: spec.appearance, base: baseID, colors: colors))
    }

    private static let syntaxRoles = ["syntax.comment", "syntax.string", "syntax.keyword", "syntax.function",
                                      "syntax.number", "syntax.type", "syntax.member", "syntax.accent"]
    private static let roleOrder = [
        "editor.background", "editor.foreground", "editor.gutterForeground", "editor.gutterActiveForeground",
        "editor.selection", "editor.currentLine",
    ] + syntaxRoles + ["chrome.tabBar", "chrome.tabActive"]

    private static func contrastFailure(in colors: [String: RGBColor]) -> String? {
        let foreground = "editor.foreground"
        let background = "editor.background"
        let gutterBackground = "editor.gutterBackground"
        let gutterRoles = ["editor.gutterForeground", "editor.gutterActiveForeground"]
        let codeRoles = [foreground] + syntaxRoles
        for role in [background, gutterBackground, "editor.cursor"] + codeRoles + gutterRoles {
            guard colors[role]?.alpha == 1 else { return "‘\(role)’ requires an opaque color." }
        }
        let editor = colors[background]!
        let gutter = colors[gutterBackground]!
        let line = colors["editor.currentLine"]!.composited(over: editor)
        let selection = colors["editor.selection"]!.composited(over: editor)
        func fails(_ role: String, _ surface: RGBColor, minimum: Double = 4.5) -> Bool {
            colors[role]!.contrastRatio(with: surface) < minimum
        }
        for role in codeRoles where fails(role, editor) || fails(role, line) {
            return "‘\(role)’ needs at least 4.5:1 contrast against the editor background and current line."
        }
        for role in gutterRoles where fails(role, gutter) || fails(role, editor) {
            return "‘\(role)’ needs at least 4.5:1 contrast against the gutter and editor backgrounds."
        }
        if fails(foreground, selection) { return "Selection needs at least 4.5:1 contrast against editor text." }
        if fails("editor.cursor", editor, minimum: 3) || fails("editor.cursor", line, minimum: 3) {
            return "Cursor needs at least 3:1 contrast against the editor background and current line."
        }
        return nil
    }

    private static func builtIn(_ id: String, _ name: String, _ appearance: ThemeAppearance, _ values: String) -> ThemeSpec {
        var colors = Dictionary(uniqueKeysWithValues: zip(roleOrder, values.split(separator: " ").map { "#" + $0 }))
        colors["editor.gutterBackground"] = colors["editor.background"]
        colors["editor.cursor"] = colors["editor.foreground"]
        return ThemeSpec(version: 1, id: id, name: name, appearance: appearance, base: nil, colors: colors)
    }

    // Editor background, text, gutter labels, active number, selection, current line,
    // syntax roles in the order above, and the two tab fills. Colors are sRGB.
    package static let builtIns: [ThemeSpec] = [
        builtIn("xcode-light", "Default Light", .light,
                "FFFFFF 1D1D1F 686B73 343D49 EDF4FF F6F8FC 536579 C41A16 9B2393 326D74 1C00CF 0B4F79 42596B 875011 F1F2F5 FCFCFD"),
        builtIn("xcode-dark", "Default Dark", .dark,
                "1F2024 E6E8EC 979CA8 C8CCD4 344760 292B32 73A742 FC6A5D FC5FA3 67B7A4 D0BF69 5DD8FF BDD7E8 F0CA8E 23252A 2D3037"),
        builtIn("codeedit-dusk", "CodeEdit Dusk", .dark,
                "1F2028 E4E7F1 989EB4 CFD5E6 374760 282B36 A1BF86 EBAA86 EDA9CB 8DC3FC F3C990 9FD3CF C2B3F0 F2B9A4 252633 303443"),
        builtIn("tokyo-night", "Tokyo Night", .dark,
                "1A1B26 C0CAF5 909CC4 C0CAF5 33467C 24283B 929FC3 9ECE6A BB9AF7 7AA2F7 FF9E64 2AC3DE 7DCFFF E0AF68 212333 292D44"),
        builtIn("catppuccin-latte", "Catppuccin Latte", .light,
                "EFF1F5 4C4F69 62677C 4C4F69 DCE0E9 E7EAF0 5C627A 34702E 7525A5 2059AD 965017 1B6576 835361 A32D53 E6E9EF DCE0E9"),
        builtIn("catppuccin-mocha", "Catppuccin Mocha", .dark,
                "1E1E2E CDD6F4 9CA3BE BAC2DE 414559 292B3D A6ADC8 A6E3A1 CBA6F7 89B4FA FAB387 94E2D5 F5C2E7 F9E2AF 181825 313244"),
        builtIn("solarized-light", "Solarized Light", .light,
                "FDF6E3 394F57 576C72 394F57 E6E4C9 F2EBD7 586A6F 176D65 805500 165F8C A13826 5B4E90 8C365C 736119 EEE8D5 FDF6E3"),
        builtIn("solarized-dark", "Solarized Dark", .dark,
                "002B36 BFCDCB 8EA5A6 E0E7DC 154B58 073642 93A6A6 56C7B7 DDB654 71BFFF FF977D ABAEFF F8A1C3 D2CC72 073642 124450"),
        builtIn("one-dark", "One Dark", .dark,
                "282C34 B4BCC8 9DA5B4 C4CAD4 394A5B 2D323C 9DA5B4 98C379 CF85E5 61AFEF D19A66 E5C07B E5A0A7 82C7D3 21252B 303643"),
        builtIn("gruvbox-dark", "Gruvbox Dark", .dark,
                "282828 EBDBB2 A89984 D5C4A1 504337 32302F BDA986 B8BB26 FB806E 93B6A8 D3869B FABD2F 8EC07C FE8019 21201F 3C3836"),
        builtIn("minimal-glass-light", "Minimal Glass Light", .light,
                "F8FAFD 242A36 61697B 384255 DFE8FA EEF3FB 59647B 356449 654488 245D8A 884E29 365881 555B75 795222 E8EDF7 F6F8FC"),
        builtIn("minimal-glass-dark", "Minimal Glass Dark", .dark,
                "202730 E5EDF7 A2AFBE C6D2E2 3B506C 2B3542 A4B2C4 B1D8AD CCB7EC 99C3F1 E9BF97 9CCDD0 B1C4EA F3D0A5 252F3D 303D50"),
    ]
}
