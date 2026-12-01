import Foundation

package struct SessionSnapshot: Codable, Sendable {
    package let folder: URL?
    package let files: [URL]
    package let activeFile: URL?
    package let cursors: [String: Int]
    package let windowZoomed: Bool
    package let layout: SessionPaneLayout?
    fileprivate let legacyIndex: Int

    package init(folder: URL?, files: [URL], activeFile: URL?, cursors: [String: Int],
                 windowZoomed: Bool, layout: SessionPaneLayout? = nil) {
        self.init(folder: folder, files: files, activeFile: activeFile, cursors: cursors,
                  windowZoomed: windowZoomed, legacyIndex: activeFile.flatMap { files.firstIndex(of: $0) } ?? -1,
                  layout: layout)
    }

    fileprivate init(folder: URL?, files: [URL], activeFile: URL?, cursors: [String: Int],
                     windowZoomed: Bool, legacyIndex: Int, layout: SessionPaneLayout? = nil) {
        self.folder = folder
        self.files = files
        self.activeFile = activeFile
        self.cursors = cursors
        self.windowZoomed = windowZoomed
        self.legacyIndex = legacyIndex
        self.layout = layout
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

    package var hasRestoreCandidates: Bool {
        folder != nil || (layout?.containsFileReference ?? !files.isEmpty)
    }

    package var restorableFolder: URL? {
        guard let folder,
              (try? folder.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            return nil
        }
        return folder
    }
}

package struct SessionStore {
    private struct VersionedSnapshot: Codable {
        let version: Int
        let snapshot: SessionSnapshot
    }

    private static let versionedKey = "SessionSnapshot"
    private let defaults: UserDefaults

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    package func load() -> SessionSnapshot {
        if let data = defaults.data(forKey: Self.versionedKey),
           let stored = try? PropertyListDecoder().decode(VersionedSnapshot.self, from: data),
           stored.version == 2, stored.snapshot.layout != nil {
            return stored.snapshot
        }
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
        if snapshot.layout != nil {
            let stored = VersionedSnapshot(version: 2, snapshot: snapshot)
            if let data = try? PropertyListEncoder().encode(stored) {
                defaults.set(data, forKey: Self.versionedKey)
            }
        } else {
            defaults.removeObject(forKey: Self.versionedKey)
        }
        // Keep the flat snapshot readable by earlier LiteEdit builds.
        defaults.set(snapshot.folder?.path, forKey: "SessionFolder")
        defaults.set(snapshot.files.map(\.path), forKey: "SessionFiles")
        defaults.set(snapshot.legacyIndex, forKey: "SessionActiveIndex")
        defaults.set(snapshot.activeFile?.path, forKey: "SessionActiveFilePath")
        defaults.set(snapshot.cursors, forKey: "SessionCursors")
        defaults.set(snapshot.windowZoomed, forKey: "SessionWindowZoomed")
    }
}
