import Foundation

package struct CommandID: Hashable, Sendable {
    package let rawValue: String

    package init(_ rawValue: String) {
        self.rawValue = rawValue
    }
}

package struct CommandDescriptor: Sendable {
    package let id: CommandID
    package let title: String
    package let shortcut: String?
    package let category: String
    package let keywords: [String]
    package let aliases: [String]
    package let shortcutDisplay: String?
    package var isEnabled: (@MainActor @Sendable () -> Bool)?

    package init(id: CommandID, title: String, shortcut: String? = nil, category: String = "General",
                 keywords: [String] = [], aliases: [String] = [], shortcutDisplay: String? = nil,
                 isEnabled: (@MainActor @Sendable () -> Bool)? = nil) {
        self.id = id
        self.title = title
        self.shortcut = shortcut
        self.category = category
        self.keywords = keywords
        self.aliases = aliases
        self.shortcutDisplay = shortcutDisplay
        self.isEnabled = isEnabled
    }
}

@MainActor
package final class CommandRegistry {
    private struct Entry {
        let descriptor: CommandDescriptor
        let recordInHistory: Bool
        let action: () -> Void
    }

    private struct SearchFields {
        let folded: [String]
        let titleCount: Int
    }

    private let present: (CommandDescriptor) -> CommandDescriptor
    private let searchAliases: (CommandDescriptor) -> [String]
    private var entries: [CommandID: Entry] = [:]
    private var fallbacks: [CommandID: Entry] = [:]
    private var searchIndex: [CommandID: SearchFields] = [:]
    private var recent: [CommandID] = []

    package init(present: @escaping (CommandDescriptor) -> CommandDescriptor = { $0 },
                 searchAliases: @escaping (CommandDescriptor) -> [String] = { _ in [] }) {
        self.present = present
        self.searchAliases = searchAliases
    }

    @discardableResult
    package func register(_ descriptor: CommandDescriptor, recordInHistory: Bool = true,
                          action: @escaping () -> Void) -> Bool {
        guard entries[descriptor.id] == nil else { return false }
        entries[descriptor.id] = makeEntry(descriptor, recordInHistory: recordInHistory, action: action)
        searchIndex[descriptor.id] = nil
        return true
    }

    /// A descriptor remains searchable while the plugin that implements it is cold.
    package func registerFallback(_ descriptor: CommandDescriptor, action: @escaping () -> Void) {
        fallbacks[descriptor.id] = makeEntry(descriptor, recordInHistory: true, action: action)
        if entries[descriptor.id] == nil { searchIndex[descriptor.id] = nil }
    }

    package func unregisterFallback(_ id: CommandID) {
        fallbacks[id] = nil
        if entries[id] == nil { unregister(id) }
    }

    package func hasBinding(for id: CommandID) -> Bool { entries[id] != nil }

    private func entry(for id: CommandID) -> Entry? { entries[id] ?? fallbacks[id] }

    private func makeEntry(_ descriptor: CommandDescriptor, recordInHistory: Bool,
                           action: @escaping () -> Void) -> Entry {
        Entry(descriptor: present(descriptor), recordInHistory: recordInHistory, action: action)
    }

    package func executeRegistered(_ id: CommandID) {
        guard let entry = entries[id], entry.descriptor.isEnabled?() ?? true else { return }
        entry.action()
    }

    package func unregister(_ id: CommandID) {
        entries[id] = nil
        searchIndex[id] = nil
        recent.removeAll { $0 == id }
    }

    package func descriptor(for id: CommandID) -> CommandDescriptor? {
        entry(for: id)?.descriptor
    }

    package func isEnabled(_ id: CommandID) -> Bool {
        guard let entry = entry(for: id) else { return false }
        return entry.descriptor.isEnabled?() ?? true
    }

    @discardableResult
    package func execute(_ id: CommandID) -> Bool {
        guard isEnabled(id), let action = entry(for: id)?.action else { return false }
        recordExecution(id)
        action()
        return true
    }

    package func recordExecution(_ id: CommandID) {
        guard entry(for: id)?.recordInHistory == true else { return }
        recent.removeAll { $0 == id }
        recent.insert(id, at: 0)
        if recent.count > 5 { recent.removeLast() }
    }

    package func clearSearchCache() { searchIndex.removeAll() }

    private func fields(for descriptor: CommandDescriptor) -> SearchFields {
        if let fields = searchIndex[descriptor.id] { return fields }
        let titles = [descriptor.title] + descriptor.aliases + searchAliases(descriptor)
        let fields = SearchFields(folded: (titles + [descriptor.category] + descriptor.keywords).map(Self.folded),
                                  titleCount: titles.count)
        searchIndex[descriptor.id] = fields
        return fields
    }

    package func searchCommands(query: String) -> [CommandDescriptor] {
        let terms = Self.folded(query).split(whereSeparator: \.isWhitespace)
        let available = fallbacks.merging(entries) { _, active in active }
        let matches = available.values.compactMap { entry -> (CommandDescriptor, Int)? in
            let descriptor = entry.descriptor
            guard descriptor.isEnabled?() ?? true else { return nil }
            var score = 0
            if !terms.isEmpty {
                let fields = fields(for: descriptor)
                for term in terms {
                    let best = fields.folded.enumerated().compactMap { index, field in
                        Self.match(term, in: field).map { $0 + (index < fields.titleCount ? 12 : 0) }
                    }.max()
                    guard let best else { return nil }
                    score += best
                }
            }
            if let position = recent.firstIndex(of: descriptor.id) { score += 5 - position }
            return (descriptor, score)
        }
        return matches.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            let titleOrder = lhs.0.title.localizedStandardCompare(rhs.0.title)
            if titleOrder != .orderedSame { return titleOrder == .orderedAscending }
            return lhs.0.id.rawValue < rhs.0.id.rawValue
        }.map(\.0)
    }

    private static func folded(_ string: String) -> String {
        string.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: .current)
    }

    private static func match(_ term: Substring, in field: String) -> Int? {
        if field == term { return 120 }
        if field.hasPrefix(term) { return 100 }
        if field.contains(term) { return 80 }

        var next = term.startIndex
        var first: Int?
        for (index, character) in field.enumerated() where character == term[next] {
            if first == nil { first = index }
            term.formIndex(after: &next)
            if next == term.endIndex {
                let gaps = index + 1 - (first ?? 0) - term.count
                return max(10, 50 - 2 * gaps - (first ?? 0))
            }
        }
        return nil
    }
}
