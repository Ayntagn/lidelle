import AppKit
import LiteEditCore

@MainActor
package enum EditorShortcuts {
    private struct Binding {
        let id: CommandID
        let title: String
        let shortcut: String
        let modifiers: NSEvent.ModifierFlags
        let keyCode: UInt16
        let perform: (EditorViewController) -> Void
    }

    private static let bindings = [
        Binding(id: CommandID("editor.moveLineUp"), title: "Move Line Up", shortcut: "⌥↑",
                modifiers: .option, keyCode: 126) { $0.moveLineUp() },
        Binding(id: CommandID("editor.moveLineDown"), title: "Move Line Down", shortcut: "⌥↓",
                modifiers: .option, keyCode: 125) { $0.moveLineDown() },
        Binding(id: CommandID("editor.deleteLine"), title: "Delete Line", shortcut: "⌘⇧K",
                modifiers: [.command, .shift], keyCode: 40) { $0.deleteCurrentLine() },
        Binding(id: CommandID("editor.selectOccurrences"), title: "Select All Occurrences", shortcut: "⌘⇧L",
                modifiers: [.command, .shift], keyCode: 37) { $0.selectAllOccurrences() },
    ]
    private static var installed = false

    package static func install(commands: CommandRegistry,
                                editorForCommands: (@MainActor @Sendable () -> EditorViewController?)? = nil) {
        guard !installed else { return }
        installed = true

        let resolveEditor = editorForCommands ?? { activeEditor(in: NSApp.keyWindow) }
        for binding in bindings {
            let descriptor = CommandDescriptor(id: binding.id, title: binding.title, shortcut: binding.shortcut,
                                               category: "Editor", shortcutDisplay: binding.shortcut,
                                               isEnabled: { resolveEditor() != nil })
            commands.register(descriptor) {
                guard let editor = resolveEditor() else { return }
                binding.perform(editor)
            }
        }

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard let editor = activeEditor(in: event.window), !editor.textView.hasMarkedText() else { return event }

            if !editor.multiEditCursors.isEmpty {
                return editor.handleMultiEditKey(event) ? nil : event
            }

            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if let binding = bindings.first(where: { $0.modifiers == modifiers && $0.keyCode == event.keyCode }) {
                return commands.execute(binding.id) ? nil : event
            }

            if event.keyCode == 48 {
                if modifiers.isEmpty, editor.indentSelectedLines() { return nil }
                if modifiers == .shift {
                    editor.unindentSelectedLines()
                    return nil
                }
            }
            return event
        }

        NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            activeEditor(in: event.window)?.exitMultiEdit()
            return event
        }
    }

    private static func activeEditor(in window: NSWindow?) -> EditorViewController? {
        guard let textView = window?.firstResponder as? NSTextView else { return nil }
        var next = textView.nextResponder
        while let responder = next {
            if let editor = responder as? EditorViewController, editor.textView === textView {
                return editor
            }
            next = responder.nextResponder
        }
        return nil
    }
}

// MARK: - Option+Up / Option+Down — move line

extension EditorViewController {

    package var acceptsEditorCommands: Bool {
        textView?.isEditable == true && !textView.hasMarkedText()
    }

    fileprivate func moveLineUp() {
        let ns = textView.string as NSString
        guard ns.length > 0 else { return }

        let sel      = textView.selectedRange()
        let curRange = ns.lineRange(for: sel)
        guard curRange.location > 0 else { return }

        let aboveRange = ns.lineRange(for: NSRange(location: curRange.location - 1, length: 0))

        var curText   = ns.substring(with: curRange)
        var aboveText = ns.substring(with: aboveRange)

        if curText.last?.isNewline != true, let ending = aboveText.last, ending.isNewline {
            curText.append(ending)
            aboveText.removeLast()
        }

        let fullRange = NSRange(location: aboveRange.location,
                                length: NSMaxRange(curRange) - aboveRange.location)
        replaceText(in: fullRange, with: curText + aboveText)

        let newStart = aboveRange.location + (sel.location - curRange.location)
        textView.setSelectedRange(NSRange(location: newStart, length: sel.length))
    }

    fileprivate func moveLineDown() {
        let ns = textView.string as NSString
        guard ns.length > 0 else { return }

        let sel      = textView.selectedRange()
        let curRange = ns.lineRange(for: sel)
        guard NSMaxRange(curRange) < ns.length else { return }

        let belowRange = ns.lineRange(for: NSRange(location: NSMaxRange(curRange), length: 0))

        var curText   = ns.substring(with: curRange)
        var belowText = ns.substring(with: belowRange)

        if belowText.last?.isNewline != true, let ending = curText.last, ending.isNewline {
            belowText.append(ending)
            curText.removeLast()
        }

        let fullRange = NSRange(location: curRange.location,
                                length: NSMaxRange(belowRange) - curRange.location)
        replaceText(in: fullRange, with: belowText + curText)

        let newStart = curRange.location
                     + (belowText as NSString).length
                     + (sel.location - curRange.location)
        textView.setSelectedRange(NSRange(location: newStart, length: sel.length))
    }
}

// MARK: - Cmd+Shift+K — delete current line

extension EditorViewController {

    fileprivate func deleteCurrentLine() {
        let ns = textView.string as NSString
        guard ns.length > 0 else { return }

        let sel = textView.selectedRange()
        var lineRange = ns.lineRange(for: sel)

        if NSMaxRange(lineRange) == ns.length && lineRange.location > 0 {
            let ending = TextCoordinateMap.composedCharacterRange(at: lineRange.location - 1, in: ns)
            lineRange = NSUnionRange(ending, lineRange)
        }

        replaceText(in: lineRange, with: "")

        let newPos = min(lineRange.location, (textView.string as NSString).length)
        textView.setSelectedRange(NSRange(location: newPos, length: 0))
    }
}

// MARK: - Cmd+Shift+L — select all occurrences & enter multi-edit

extension EditorViewController {

    func selectAllOccurrences() {
        let sel = textView.selectedRange()
        guard sel.length > 0 else { return }

        let ns     = textView.string as NSString
        let needle = ns.substring(with: sel)

        var ranges: [NSValue] = []
        var pos = 0
        while pos < ns.length {
            let r = ns.range(of: needle,
                             range: NSRange(location: pos, length: ns.length - pos))
            if r.location == NSNotFound { break }
            ranges.append(NSValue(range: r))
            pos = NSMaxRange(r)
        }

        guard !ranges.isEmpty else { return }
        textView.setSelectedRanges(ranges, affinity: .downstream, stillSelecting: false)

        multiEditCursors = ranges.count > 1 ? ranges.map(\.rangeValue) : []
    }
}

// MARK: - Multi-edit key routing

extension EditorViewController {

    fileprivate func handleMultiEditKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key  = event.keyCode

        if key == 53 { exitMultiEdit(); return true }

        if [123, 124, 125, 126, 36, 76, 48].contains(key) {
            exitMultiEdit(); return false
        }

        if mods.contains(.command) { exitMultiEdit(); return false }

        if key == 51  { deleteAtMultiEditCursors(backward: true); return true }
        if key == 117 { deleteAtMultiEditCursors(backward: false); return true }

        if let chars = event.characters, !chars.isEmpty,
           chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            multiEditInsert(chars)
            return true
        }

        exitMultiEdit()
        return false
    }

    func exitMultiEdit() {
        guard !multiEditCursors.isEmpty else { return }
        multiEditCursors.removeAll(keepingCapacity: true)
        textView.setSelectedRange(textView.selectedRange())
    }
}

// MARK: - Multi-edit operations

extension EditorViewController {
    func multiEditInsert(_ text: String) {
        batchReplace(multiEditCursors, with: text)
    }

    func deleteAtMultiEditCursors(backward: Bool) {
        let text = textView.string as NSString
        let hasSelection = multiEditCursors.contains { $0.length > 0 }
        let ranges = multiEditCursors.map { cursor in
            guard !hasSelection else { return cursor }
            let index = backward ? cursor.location - 1 : cursor.location
            guard index >= 0, index < text.length else { return cursor }
            return TextCoordinateMap.composedCharacterRange(at: index, in: text)
        }
        batchReplace(ranges, with: "")
    }

    private func batchReplace(_ targetRanges: [NSRange], with replacement: String) {
        guard let storage = textView.textStorage else { return }
        let text = storage.string as NSString
        let ranges = targetRanges.map { range -> NSRange in
            let start = TextCoordinateMap.clampToCharacterBoundary(range.location, in: text)
            guard range.length > 0 else { return NSRange(location: start, length: 0) }
            let last = min(NSMaxRange(range), text.length) - 1
            let end = last >= start ? NSMaxRange(TextCoordinateMap.composedCharacterRange(at: last, in: text)) : start
            return NSRange(location: start, length: end - start)
        }.sorted { ($0.location, $0.length) < ($1.location, $1.length) }

        var merged: [NSRange] = []
        for range in ranges {
            if let last = merged.last, last == range || NSMaxRange(last) > range.location {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else {
                merged.append(range)
            }
        }

        let edits = merged.filter { $0.length > 0 || !replacement.isEmpty }
        guard !edits.isEmpty,
              textView.shouldChangeText(inRanges: edits.map { NSValue(range: $0) },
                                        replacementStrings: Array(repeating: replacement, count: edits.count)) else { return }

        let insertLength = replacement.utf16.count
        var offset = 0
        let positions = merged.map { range in
            let position = range.location + offset + insertLength
            offset += insertLength - range.length
            return position
        }

        storage.beginEditing()
        for range in edits.reversed() {
            storage.replaceCharacters(in: range, with: replacement)
        }
        storage.endEditing()
        textView.didChangeText()

        let updated = storage.string as NSString
        let offsets = Set(positions.map { TextCoordinateMap.clampToCharacterBoundary($0, in: updated) }).sorted()
        let cursors = offsets.map { NSRange(location: $0, length: 0) }
        multiEditCursors = cursors.count > 1 ? cursors : []
        textView.setSelectedRanges(cursors.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
    }
}

// MARK: - Tab / Shift+Tab — indent / unindent selected lines

extension EditorViewController {

    /// Indents all selected lines when the selection spans multiple lines.
    /// Returns `false` (pass-through to default Tab behavior) for single-line or empty selections.
    fileprivate func indentSelectedLines() -> Bool {
        let sel = textView.selectedRange()
        guard sel.length > 0 else { return false }

        let ns = textView.string as NSString
        guard ns.substring(with: sel).contains(where: \.isNewline) else { return false }

        let lineRange = ns.lineRange(for: sel)
        let text = ns.substring(with: lineRange)

        var indented = indentUnit
        for index in text.indices {
            let character = text[index]
            indented.append(character)
            if character.isNewline, text.index(after: index) != text.endIndex {
                indented.append(indentUnit)
            }
        }

        replaceText(in: lineRange, with: indented)
        textView.setSelectedRange(NSRange(location: lineRange.location,
                                          length: (indented as NSString).length))
        return true
    }

    /// Removes one level of indentation (one tab or up to the configured indent width) from
    /// each selected line, or the current line when nothing is selected.
    fileprivate func unindentSelectedLines() {
        let sel = textView.selectedRange()
        let ns = textView.string as NSString
        let lineRange = ns.lineRange(for: sel)
        let text = ns.substring(with: lineRange)

        var result = ""
        var remaining = text[...]
        while !remaining.isEmpty {
            let end = remaining.firstIndex(where: \.isNewline).map { remaining.index(after: $0) } ?? remaining.endIndex
            var line = remaining[..<end]
            if line.first == "\t" {
                line.removeFirst()
            } else {
                for _ in 0..<textSettings.indentWidth {
                    guard line.first == " " else { break }
                    line.removeFirst()
                }
            }
            result += line
            remaining = remaining[end...]
        }

        guard result != text else { return }
        replaceText(in: lineRange, with: result)
        textView.setSelectedRange(NSRange(location: lineRange.location,
                                          length: (result as NSString).length))
    }
}

// MARK: - Single-range text replacement (used by move / delete line)

extension EditorViewController {

    fileprivate func replaceText(in range: NSRange, with replacement: String) {
        guard textView.shouldChangeText(in: range, replacementString: replacement) else { return }
        textView.textStorage?.replaceCharacters(in: range, with: replacement)
        textView.didChangeText()
    }
}
