import Foundation

package struct SessionSnapshot {
    package let folder: URL?
    package let files: [URL]
    package let activeFile: URL?
    package let cursors: [String: Int]
    package let windowZoomed: Bool
    fileprivate let legacyIndex: Int

    package init(folder: URL?, files: [URL], activeFile: URL?, cursors: [String: Int], windowZoomed: Bool) {
        self.init(folder: folder, files: files, activeFile: activeFile, cursors: cursors,
                  windowZoomed: windowZoomed, legacyIndex: activeFile.flatMap { files.firstIndex(of: $0) } ?? -1)
    }

    fileprivate init(folder: URL?, files: [URL], activeFile: URL?, cursors: [String: Int],
                     windowZoomed: Bool, legacyIndex: Int) {
        self.folder = folder
        self.files = files
        self.activeFile = activeFile
        self.cursors = cursors
        self.windowZoomed = windowZoomed
        self.legacyIndex = legacyIndex
    }

    // Resolve against the original order before skipping any files that could
    // not be restored. Prefer the next tab, or the previous tab at the end.
    package func restoredActiveFile(among openedFiles: [URL]) -> URL? {
        let opened = Set(openedFiles.map(\.path))
        if let activeFile, opened.contains(activeFile.path) { return activeFile }
        guard !files.isEmpty else { return nil }
        let preferredIndex = activeFile.flatMap { active in files.firstIndex { $0.path == active.path } }
        let index = preferredIndex ?? min(max(legacyIndex, 0), files.count - 1)
        return files[index...].first { opened.contains($0.path) }
            ?? files[..<index].last { opened.contains($0.path) }
    }
}

package struct SessionStore {
    private let defaults: UserDefaults

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    package func load() -> SessionSnapshot {
        let url = { (path: String) in URL(fileURLWithPath: path) }
        return SessionSnapshot(
            folder: defaults.string(forKey: "SessionFolder").map(url),
            files: (defaults.stringArray(forKey: "SessionFiles") ?? []).map(url),
            activeFile: defaults.string(forKey: "SessionActiveFilePath").map(url),
            cursors: defaults.dictionary(forKey: "SessionCursors") as? [String: Int] ?? [:],
            windowZoomed: defaults.bool(forKey: "SessionWindowZoomed"),
            legacyIndex: defaults.integer(forKey: "SessionActiveIndex")
        )
    }

    package func save(_ snapshot: SessionSnapshot) {
        defaults.set(snapshot.folder?.path, forKey: "SessionFolder")
        defaults.set(snapshot.files.map(\.path), forKey: "SessionFiles")
        defaults.set(snapshot.legacyIndex, forKey: "SessionActiveIndex")
        defaults.set(snapshot.activeFile?.path, forKey: "SessionActiveFilePath")
        defaults.set(snapshot.cursors, forKey: "SessionCursors")
        defaults.set(snapshot.windowZoomed, forKey: "SessionWindowZoomed")
    }
}
