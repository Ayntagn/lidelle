import Foundation
import LiteEditCore

package enum L10n {
    package struct Catalog: Sendable {
        private let active: [String: String]
        private static let english = load("en")
        private static let chinese = load("zh-Hans")
        package let identifier: String

        package init(mode: AppLanguageMode, preferredLanguages: [String] = Locale.preferredLanguages) {
            switch mode {
            case .english: identifier = "en"
            case .simplifiedChinese: identifier = "zh-Hans"
            case .system:
                identifier = Bundle.preferredLocalizations(from: ["en", "zh-Hans"], forPreferences: preferredLanguages)
                    .first ?? "en"
            }
            active = identifier == "en" ? Self.english : Self.chinese
        }

        package var keys: Set<String> { Set(active.keys) }

        package func text(_ key: String) -> String {
            if let value = active[key] { return value }
            return identifier == "en" ? key : Self.english[key] ?? key
        }

        fileprivate func translation(for key: String) -> String? { active[key] }

        private static func load(_ language: String) -> [String: String] {
            // The packaged app ships its catalogs in Contents/Resources.
            // SwiftPM runs and tests use the generated resource bundle.
            let bundle: Bundle = Bundle.main.bundleIdentifier == "com.lidelle.app" ? .main : .module
            guard let url = bundle.url(forResource: "Localizable", withExtension: "strings",
                                       subdirectory: nil, localization: language),
                  let data = try? Data(contentsOf: url) else { return [:] }
            return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String] ?? [:]
        }
    }

    private static let active = Catalog(mode: UserDefaults.standard.string(forKey: "LiteEdit.LanguageMode")
        .flatMap(AppLanguageMode.init(rawValue:)) ?? .system)
    private static let chinese = Catalog(mode: .simplifiedChinese)
    private static let catalogKey = "LiteEdit.L10n.CatalogOverride"

    private static var catalog: Catalog { Thread.current.threadDictionary[catalogKey] as? Catalog ?? active }

    /// Runs synchronous view construction under a specific catalog without changing preferences.
    package static func withCatalog<T>(_ catalog: Catalog, perform: () throws -> T) rethrows -> T {
        let values = Thread.current.threadDictionary
        let previous = values[catalogKey]
        values[catalogKey] = catalog
        defer { values[catalogKey] = previous }
        return try perform()
    }

    package static func text(_ english: String) -> String { catalog.text(english) }
    package static var locale: Locale { Locale(identifier: catalog.identifier) }

    package static func format(_ english: String, _ arguments: CVarArg...) -> String {
        String(format: text(english), locale: locale, arguments: arguments)
    }

    private static func languageKey(_ language: DocumentLanguage) -> String {
        language == .go ? "Go Language Name" : language.displayName
    }

    package static func languageName(_ language: DocumentLanguage) -> String { text(languageKey(language)) }

    package static func languageCommandAliases(_ language: DocumentLanguage) -> [String] {
        ["Set Language to \(language.displayName)",
         String(format: chinese.text("Set Language to %@"), chinese.text(languageKey(language)))]
    }

    package static func count(_ value: Int, singular: String, plural: String) -> String {
        format(value == 1 ? singular : plural, value)
    }

    package static func errorCount(_ value: Int) -> String { count(value, singular: "%ld error", plural: "%ld errors") }
    package static func warningCount(_ value: Int) -> String { count(value, singular: "%ld warning", plural: "%ld warnings") }

    package static func command(_ descriptor: CommandDescriptor) -> CommandDescriptor {
        let english = descriptor.title
        let title = if descriptor.id.rawValue.hasPrefix("ext.") {
            english
        } else if let language = selectionLanguage(descriptor.id) {
            format("Set Language to %@", languageName(language))
        } else {
            text(english)
        }
        return .init(id: descriptor.id, title: title, shortcut: descriptor.shortcut,
                     category: text(descriptor.category), keywords: descriptor.keywords,
                     aliases: title == english ? descriptor.aliases : descriptor.aliases + [english],
                     shortcutDisplay: descriptor.shortcutDisplay,
                     isEnabled: descriptor.isEnabled)
    }

    package static func commandSearchAliases(_ descriptor: CommandDescriptor) -> [String] {
        if let language = selectionLanguage(descriptor.id) { return languageCommandAliases(language) }
        return ([descriptor.title] + descriptor.aliases).compactMap { chinese.translation(for: $0) }
    }

    private static func selectionLanguage(_ id: CommandID) -> DocumentLanguage? {
        let prefix = "editor.language."
        guard id.rawValue.hasPrefix(prefix) else { return nil }
        return DocumentLanguage(rawValue: String(id.rawValue.dropFirst(prefix.count)))
    }
}
