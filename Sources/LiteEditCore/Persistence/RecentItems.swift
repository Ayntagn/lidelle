import Foundation

package enum RecentItems {
    private static let filesKey = "RecentFiles"
    private static let foldersKey = "RecentFolders"
    private static let maxFiles = 15
    private static let maxFolders = 5

    // MARK: - Read

    package static var files: [URL] {
        files(in: .standard)
    }

    package static var folders: [URL] {
        folders(in: .standard)
    }

    package static func files(in defaults: UserDefaults) -> [URL] {
        paths(for: filesKey, in: defaults).map { URL(fileURLWithPath: $0) }
    }

    package static func folders(in defaults: UserDefaults) -> [URL] {
        paths(for: foldersKey, in: defaults).map { URL(fileURLWithPath: $0) }
    }

    // MARK: - Write

    package static func addFile(_ url: URL, in defaults: UserDefaults = .standard) {
        add(url.path, to: filesKey, max: maxFiles, in: defaults)
    }

    package static func addFolder(_ url: URL, in defaults: UserDefaults = .standard) {
        add(url.path, to: foldersKey, max: maxFolders, in: defaults)
    }

    package static func clearAll(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: filesKey)
        defaults.removeObject(forKey: foldersKey)
    }

    // MARK: - Internal

    private static func paths(for key: String, in defaults: UserDefaults) -> [String] {
        (defaults.stringArray(forKey: key) ?? [])
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    private static func add(_ path: String, to key: String, max: Int, in defaults: UserDefaults) {
        var list = defaults.stringArray(forKey: key) ?? []
        list.removeAll { $0 == path }
        list.insert(path, at: 0)
        if list.count > max { list = Array(list.prefix(max)) }
        defaults.set(list, forKey: key)
    }
}
