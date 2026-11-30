import Foundation
import LiteEditCore

enum L10n {
    struct Catalog {
        private let active: [String: String]
        private let english: [String: String]
        let identifier: String

        init(mode: AppLanguageMode, preferredLanguages: [String] = Locale.preferredLanguages) {
            switch mode {
            case .english: identifier = "en"
            case .simplifiedChinese: identifier = "zh-Hans"
            case .system:
                identifier = Bundle.preferredLocalizations(from: ["en", "zh-Hans"], forPreferences: preferredLanguages)
                    .first ?? "en"
            }
            english = Self.load("en")
            active = identifier == "en" ? english : Self.load(identifier)
        }

        var keys: Set<String> { Set(active.keys) }

        func text(_ key: String) -> String { active[key] ?? english[key] ?? key }

        private static func load(_ language: String) -> [String: String] {
            // Use the app resources in a packaged build. In SwiftPM and XCTest
            // the package bundle is adjacent to the executable.
            func read(_ bundle: Bundle) -> [String: String]? {
                guard let url = bundle.url(forResource: "Localizable", withExtension: "strings",
                                           subdirectory: nil, localization: language),
                      let data = try? Data(contentsOf: url) else { return nil }
                return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String]
            }
            if let strings = read(.main) { return strings }
            if let url = Bundle.main.resourceURL?.appendingPathComponent("LiteEdit_LiteEditApp.bundle"),
               let bundle = Bundle(url: url), let strings = read(bundle) { return strings }
            return read(.module) ?? [:]
        }
    }

    private static let active = Catalog(mode: UserDefaults.standard.string(forKey: "LiteEdit.LanguageMode")
        .flatMap(AppLanguageMode.init(rawValue:)) ?? .system)
    private static let chinese = Catalog(mode: .simplifiedChinese)

    static func text(_ english: String) -> String { active.text(english) }
    static var locale: Locale { Locale(identifier: active.identifier) }

    static func format(_ english: String, _ arguments: CVarArg...) -> String {
        String(format: text(english), locale: locale, arguments: arguments)
    }

    private static func languageKey(_ language: DocumentLanguage) -> String {
        language == .go ? "Go Language Name" : language.displayName
    }

    static func languageName(_ language: DocumentLanguage) -> String { text(languageKey(language)) }

    static func languageCommandAliases(_ language: DocumentLanguage) -> [String] {
        ["Set Language to \(language.displayName)",
         String(format: chinese.text("Set Language to %@"), chinese.text(languageKey(language)))]
    }

    static func count(_ value: Int, singular: String, plural: String) -> String {
        format(value == 1 ? singular : plural, value)
    }

    static func errorCount(_ value: Int) -> String { count(value, singular: "%ld error", plural: "%ld errors") }
    static func warningCount(_ value: Int) -> String { count(value, singular: "%ld warning", plural: "%ld warnings") }

    static func command(_ descriptor: CommandDescriptor) -> CommandDescriptor {
        let english = descriptor.title
        let title = text(english)
        let aliases = [english, chinese.text(english)].filter { $0 != title }
        return .init(id: descriptor.id, title: title, shortcut: descriptor.shortcut,
                     category: text(descriptor.category), keywords: descriptor.keywords,
                     aliases: descriptor.aliases + aliases, shortcutDisplay: descriptor.shortcutDisplay,
                     isEnabled: descriptor.isEnabled)
    }
}
