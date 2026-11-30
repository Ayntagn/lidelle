import AppKit
import LiteEditCore

package enum ExplorerCommand: String, CaseIterable {
    case newFile, newFolder, rename, duplicate, trash, reveal, copyPath

    package var id: CommandID { CommandID("explorer." + rawValue) }

    package var title: String {
        switch self {
        case .newFile: return "New File"
        case .newFolder: return "New Folder"
        case .rename: return "Rename"
        case .duplicate: return "Duplicate"
        case .trash: return "Move to Trash"
        case .reveal: return "Reveal in Finder"
        case .copyPath: return "Copy Path"
        }
    }

    package var paletteTitle: String { self == .newFile ? "New File in Explorer" : title }

    package var needsItem: Bool { self != .newFile && self != .newFolder }

    package var shortcut: String? {
        switch self {
        case .newFile: return "⌘N"
        case .newFolder: return "⌘⇧N"
        case .rename: return "↩"
        case .duplicate: return "⌘D"
        case .trash: return "⌘⌫"
        case .reveal, .copyPath: return nil
        }
    }

    package static func keyBinding(for event: NSEvent) -> Self? {
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        switch (event.keyCode, modifiers) {
        case (45, .command): return .newFile
        case (45, [.command, .shift]): return .newFolder
        case (36, []), (120, []): return .rename
        case (2, .command): return .duplicate
        case (51, .command): return .trash
        default: return nil
        }
    }
}
