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
        var keyEquivalent: String? = nil
        var isChord = false
        let perform: (EditorViewController) -> Void

        var descriptor: CommandDescriptor {
            CommandDescriptor(id: id, title: title, shortcut: keyEquivalent, category: "Editor",
                              shortcutDisplay: shortcut.isEmpty ? nil : shortcut)
        }

        var isFold: Bool { id.rawValue.hasPrefix("editor.fold.") }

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
        Binding(id: CommandID("editor.nextOccurrence"), title: "Add Next Occurrence", shortcut: "⌘D",
                modifiers: .command, keyCode: 2, keyEquivalent: "d") { $0.addNextOccurrence() },
        Binding(id: CommandID("editor.skipOccurrence"), title: "Skip Current & Add Next Occurrence", shortcut: "⌘K ⌘D",
                modifiers: .command, keyCode: 2, keyEquivalent: "", isChord: true) { $0.addNextOccurrence(skipping: true) },
        Binding(id: CommandID("editor.duplicate"), title: "Duplicate Line / Selection", shortcut: "⌘⇧D",
                modifiers: [.command, .shift], keyCode: 2, keyEquivalent: "d") { $0.duplicateSelectionOrLine(actionName: "Duplicate Line / Selection") },
        Binding(id: CommandID("editor.cursorAbove"), title: "Add Cursor Above", shortcut: "⌃⇧↑",
                modifiers: [.control, .shift], keyCode: 126, keyEquivalent: "\u{F700}") { $0.addCursor(direction: -1) },
        Binding(id: CommandID("editor.cursorBelow"), title: "Add Cursor Below", shortcut: "⌃⇧↓",
                modifiers: [.control, .shift], keyCode: 125, keyEquivalent: "\u{F701}") { $0.addCursor(direction: 1) },
        Binding(id: CommandID("editor.expandSelection"), title: "Expand Selection", shortcut: "⌃⇧→",
                modifiers: [.control, .shift], keyCode: 124, keyEquivalent: "\u{F703}") { $0.expandSelection() },
        Binding(id: CommandID("editor.shrinkSelection"), title: "Shrink Selection", shortcut: "⌃⇧←",
                modifiers: [.control, .shift], keyCode: 123, keyEquivalent: "\u{F702}") { $0.shrinkSelection() },
        Binding(id: CommandID("editor.fold.toggle"), title: "Toggle Fold", shortcut: "⌘⌥[",
                modifiers: [.command, .option], keyCode: 33, keyEquivalent: "[") { $0.toggleFold() },
        Binding(id: CommandID("editor.fold.unfold"), title: "Unfold", shortcut: "⌘⌥]",
                modifiers: [.command, .option], keyCode: 30, keyEquivalent: "]") { $0.toggleFold(unfoldingOnly: true) },
        Binding(id: CommandID("editor.fold.all"), title: "Fold All", shortcut: "",
                modifiers: [], keyCode: 0, keyEquivalent: "") { $0.setAllFolds(collapsed: true) },
        Binding(id: CommandID("editor.fold.unfoldAll"), title: "Unfold All", shortcut: "",
                modifiers: [], keyCode: 0, keyEquivalent: "") { $0.setAllFolds(collapsed: false) },
    ]
    private static var installed = false
    private static weak var chordEditor: EditorViewController?
    private static var chordExpires = TimeInterval.zero

    package static var editingMenuActions: [(descriptor: CommandDescriptor, modifiers: NSEvent.ModifierFlags)] {
        bindings.filter { $0.keyEquivalent != nil }.map { ($0.descriptor, $0.modifiers) }
    }

    package static func hasEditorKeyboardBinding(_ id: CommandID) -> Bool {
        bindings.contains { $0.id == id && !$0.shortcut.isEmpty }
    }

    package static func install(commands: CommandRegistry, localize: @escaping (String) -> String = { $0 },
                                interceptKey: @escaping (NSEvent) -> Bool = { _ in false },
                                editorForCommands: (@MainActor @Sendable () -> EditorViewController?)? = nil) {
        guard !installed else { return }
        installed = true

        let resolveEditor = editorForCommands ?? { activeEditor(in: NSApp.keyWindow) }
        for binding in bindings {
            var descriptor = binding.descriptor
            descriptor.isEnabled = {
                guard let editor = resolveEditor() else { return false }
                return binding.isFold ? editor.aidEnabled(.codeFolding) : editor.acceptsEditorCommands
            }
            commands.register(descriptor) {
                guard let editor = resolveEditor() else { return }
                if binding.id.rawValue == "editor.duplicate" {
                    editor.duplicateSelectionOrLine(actionName: localize(binding.title))
                } else {
                    binding.perform(editor)
                }
            }
        }

        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if interceptKey(event) {
                chordEditor = nil
                return nil
            }
            guard let editor = activeEditor(in: event.window), !editor.textView.hasMarkedText() else {
                chordEditor = nil
                return event
            }

            let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
            let time = ProcessInfo.processInfo.systemUptime
            let useChord = chordEditor === editor && time <= chordExpires
            chordEditor = nil
            if event.keyCode == 40, modifiers == .command, editor.acceptsEditorCommands {
                chordEditor = editor
                chordExpires = time + 1.5
                return nil
            }
            if useChord, let binding = bindings.first(where: { $0.isChord && $0.modifiers == modifiers && $0.keyCode == event.keyCode }) {
                return commands.execute(binding.id) ? nil : event
            }
            if let binding = bindings.first(where: { !$0.isChord && !$0.shortcut.isEmpty && $0.modifiers == modifiers && $0.keyCode == event.keyCode }) {
                return commands.execute(binding.id) ? nil : event
            }

            if !editor.multiEditCursors.isEmpty {
                return editor.handleMultiEditKey(event) ? nil : event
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
            chordEditor = nil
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

        var ranges: [NSRange] = []
        Self.enumerateOccurrences(of: needle, in: ns, range: NSRange(location: 0, length: ns.length),
                                  wholeWord: false) {
            ranges.append($0)
            return ranges.count < Self.selectionLimit
        }
        if let first = ranges.first { setEditingSelections(ranges, primary: ranges.contains(sel) ? sel : first) }
    }
}

// MARK: - Multi-edit key routing

extension EditorViewController {

    fileprivate func handleMultiEditKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key  = event.keyCode

        if key == 53 { exitMultiEdit(collapseSelection: true); return true }

        if mods.isEmpty, [36, 76].contains(key) {
            multiEditInsert(effectiveLineEnding ?? "\n")
            return true
        }
        if mods.isEmpty && key == 48 {
            multiEditInsert(indentUnit)
            return true
        }
        if [123, 124, 125, 126, 36, 76, 48].contains(key) {
            exitMultiEdit(); return false
        }

        if mods.contains(.command) { exitMultiEdit(); return false }

        if key == 51  { deleteAtMultiEditCursors(backward: true); return true }
        if key == 117 { deleteAtMultiEditCursors(backward: false); return true }

        // Let the input context deliver insertText or marked text.
        return false
    }

    func exitMultiEdit(collapseSelection: Bool = false) {
        let primary = primaryMultiSelection
        discardEditingSelections()
        if let primary {
            textView.setSelectedRange(collapseSelection ? NSRange(location: primary.location, length: 0) : primary)
        }
    }
}

// MARK: - Multi-edit operations

extension EditorViewController {
    func multiEditInsert(_ text: String) {
        batchReplace(multiEditCursors, with: text)
    }

    func deleteAtMultiEditCursors(backward: Bool) {
        let text = textView.string as NSString
        let ranges = multiEditCursors.map { cursor in
            guard cursor.length == 0 else { return cursor }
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

        let primary = primaryMultiSelection ?? selectedUTF16Range
        let primaryIndex = multiEditCursors.firstIndex(of: primary) ?? 0
        let primaryTarget = targetRanges[primaryIndex]
        let mergedPrimary = merged.firstIndex { $0 == primaryTarget || NSIntersectionRange($0, primaryTarget).length > 0 } ?? 0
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
        let newPrimary = TextCoordinateMap.clampToCharacterBoundary(positions[mergedPrimary], in: updated)
        setEditingSelections(cursors, primary: NSRange(location: newPrimary, length: 0))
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

    /// Removes one configured indentation level from each selected line.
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
            var columns = 0
            while columns < textSettings.indentWidth, let first = line.first {
                if first == "\t" {
                    columns += textSettings.tabWidth - columns % textSettings.tabWidth
                } else if first == " " {
                    columns += 1
                } else {
                    break
                }
                line.removeFirst()
            }
            if columns > textSettings.indentWidth {
                result += String(repeating: " ", count: columns - textSettings.indentWidth)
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
