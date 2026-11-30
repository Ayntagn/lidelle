import LiteEditPluginAPI
import LiteEditCLIProtocol
import AppKit

@MainActor
package enum CLIInstaller {
    private static let helperSuffix = "/Contents/Helpers/lite"

    package static func show(in window: NSWindow, bundle: Bundle = .main) {
        let helper = bundle.bundleURL.appendingPathComponent("Contents/Helpers/lite")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else {
            showMessage(L10n.text("The bundled lite command is missing."),
                        detail: L10n.text("Open the packaged LiteEdit.app and try again."), in: window)
            return
        }
        let panel = NSOpenPanel()
        panel.title = L10n.text("Install 'lite' Command…")
        panel.message = L10n.text("Choose a writable directory on your shell’s PATH.")
        panel.prompt = L10n.text("Install")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        let paths = [URL(fileURLWithPath: "/usr/local/bin"), local] +
            (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        panel.directoryURL = paths.first { url in
            (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true &&
                FileManager.default.isWritableFile(atPath: url.path)
        } ?? FileManager.default.homeDirectoryForCurrentUser

        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let directory = panel.url else { return }
            let link = directory.appendingPathComponent("lite")
            do {
                switch try existing(at: link, pointingTo: helper) {
                case .absent:
                    try create(link, pointingTo: helper)
                    showSuccess(link, in: window)
                case .current:
                    showSuccess(link, in: window)
                case let .relocated(oldTarget):
                    let alert = NSAlert()
                    alert.messageText = L10n.text("Update the existing lite link?")
                    alert.informativeText = L10n.format("Replace the link to %@ with a link to %@.", oldTarget, helper.path)
                    alert.addButton(withTitle: L10n.text("Update Link"))
                    alert.addButton(withTitle: L10n.text("Cancel"))
                    alert.beginSheetModal(for: window) { response in
                        guard response == .alertFirstButtonReturn else { return }
                        do {
                            try replace(link, previous: oldTarget, pointingTo: helper)
                            showSuccess(link, in: window)
                        } catch { showError(error, in: window) }
                    }
                }
            } catch { showError(error, in: window) }
        }
    }

    package enum Existing: Equatable {
        case absent, current, relocated(String)
    }

    package static func existing(at link: URL, pointingTo helper: URL) throws -> Existing {
        var info = stat()
        guard lstat(link.path, &info) == 0 else {
            if errno == ENOENT { return .absent }
            throw CLISocket.systemError(L10n.text("Cannot inspect the destination"))
        }
        if info.st_mode & S_IFMT == S_IFLNK, info.st_uid == geteuid(),
           let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path) {
            let target = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
            if target.resolvingSymlinksInPath() == helper.resolvingSymlinksInPath() { return .current }
            if target.path.hasSuffix(helperSuffix),
               target.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().pathExtension == "app" {
                return .relocated(destination)
            }
        }
        throw CLIError(L10n.format("%@ already exists. Choose another PATH directory or move that file first.", link.path))
    }

    package static func create(_ link: URL, pointingTo helper: URL) throws {
        guard symlink(helper.path, link.path) == 0 else {
            throw CLISocket.systemError(L10n.text("Cannot install the lite link"))
        }
    }

    package static func replace(_ link: URL, previous: String, pointingTo helper: URL) throws {
        // Stage the new link in the destination directory, swap atomically,
        // then inspect the actual displaced entry before discarding it.
        let staged = link.deletingLastPathComponent().appendingPathComponent(".lite-" + UUID().uuidString)
        try create(staged, pointingTo: helper)
        var removeStaged = true
        defer { if removeStaged { _ = unlink(staged.path) } }
        guard renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, link.path, UInt32(RENAME_SWAP)) == 0 else {
            throw CLISocket.systemError(L10n.text("Cannot update the lite link"))
        }
        if case let .relocated(displaced)? = try? existing(at: staged, pointingTo: helper),
           displaced == previous { return }
        removeStaged = renameatx_np(AT_FDCWD, staged.path, AT_FDCWD, link.path, UInt32(RENAME_SWAP)) == 0
        if !removeStaged {
            throw CLIError(L10n.format("The destination changed. Its previous entry is at %@.", staged.path))
        }
        throw CLIError(L10n.text("The destination changed. Retry the installation."))
    }

    private static func showSuccess(_ link: URL, in window: NSWindow) {
        showMessage(L10n.text("The lite command is installed."),
                    detail: L10n.format("Link: %@", link.path), in: window)
    }

    private static func showError(_ error: Error, in window: NSWindow) {
        showMessage(L10n.text("Could not install lite."), detail: error.localizedDescription, in: window)
    }

    private static func showMessage(_ title: String, detail: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: L10n.text("OK"))
        alert.beginSheetModal(for: window)
    }
}
