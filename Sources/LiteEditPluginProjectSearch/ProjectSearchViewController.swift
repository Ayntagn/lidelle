import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditEditor

@MainActor
package final class ProjectSearchViewController: NSViewController, NSSearchFieldDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate {
    private final class Item: NSObject, @unchecked Sendable {
        enum Kind: Sendable {
            case folder
            case file(URL)
            case match(URL, WorkspaceSearchLineMatch, NSRange, path: String?)
            case replaceFile(WorkspaceReplaceFilePreview)
            case replaceLine(URL, WorkspaceReplaceLinePreview)
        }

        let title: String
        let kind: Kind
        let children: [Item]

        init(_ title: String, kind: Kind, children: [Item] = []) {
            self.title = title
            self.kind = kind
            self.children = children
        }
    }

    private final class Folder {
        let name: String
        var directories: [Folder] = []
        var childrenByName: [String: Folder] = [:]
        var files: [Item] = []

        init(_ name: String) { self.name = name }

        func child(_ name: String) -> Folder {
            if let child = childrenByName[name] { return child }
            let child = Folder(name)
            childrenByName[name] = child
            directories.append(child)
            return child
        }

        var items: [Item] {
            directories.map { Item($0.name, kind: .folder, children: $0.items) } + files
        }
    }

    private struct ResultLayout: Sendable {
        let items: [Item]
        let matches: Int

        static func build(from results: [WorkspaceSearchFileResult], tree: Bool) throws -> Self {
            let root = Folder("")
            var list: [Item] = []
            var count = 0
            for file in results {
                try Task.checkCancellation()
                var matches: [Item] = []
                for line in file.matches {
                    try Task.checkCancellation()
                    for range in line.ranges {
                        let path = tree ? nil : file.relativePath
                        matches.append(Item(line.preview, kind: .match(file.fileURL, line, range, path: path)))
                    }
                    count += line.ranges.count
                }
                if tree {
                    let components = file.relativePath.split(separator: "/").map(String.init)
                    let parent = components.dropLast().reduce(root) { $0.child($1) }
                    parent.files.append(Item(components.last ?? file.relativePath, kind: .file(file.fileURL), children: matches))
                } else {
                    list.append(contentsOf: matches)
                }
            }
            return ResultLayout(items: tree ? root.items : list, matches: count)
        }

        static func buildPreview(from plan: WorkspaceReplacePlan) throws -> Self {
            var count = 0
            let items = try plan.files.map { file in
                try Task.checkCancellation()
                count += file.matchCount
                let lines = try file.lines.map { line in
                    try Task.checkCancellation()
                    return Item(line.before, kind: .replaceLine(file.fileURL, line))
                }
                return Item("\(file.relativePath) (\(file.matchCount))", kind: .replaceFile(file), children: lines)
            }
            return ResultLayout(items: items, matches: count)
        }
    }

    private enum Option: Int {
        case matchCase, wholeWord, regularExpression
    }

    private let query = NSSearchField()
    private let replacement = NSTextField()
    private let replaceToggle = NSButton()
    private let previewButton = NSButton()
    private let applyButton = NSButton()
    private let options = NSSegmentedControl(labels: ["Aa", "ab", ".*"], trackingMode: .selectAny, target: nil, action: nil)
    private let presentation = NSSegmentedControl(labels: [L10n.text("Tree"), L10n.text("List")], trackingMode: .selectOne, target: nil, action: nil)
    private let summary = NSTextField(wrappingLabelWithString: "")
    private let outline = SearchResultsOutlineView()
    private let searchService = WorkspaceSearchService()
    private let replaceService = WorkspaceReplaceService()
    private let documents: DocumentStore
    private let applyBuffers: ([EditorTextEditGroup]) -> Bool
    private let openMatch: (URL, WorkspaceSearchLineMatch, NSRange) -> Void
    private var showReplace = false
    private var replaceRow: NSStackView!
    private var collapsedControlsTop: NSLayoutConstraint!
    private var expandedControlsTop: NSLayoutConstraint!
    private var root: URL?
    private var searchTask: Task<Void, Never>?
    private var layoutTask: Task<Void, Never>?
    private var results: [WorkspaceSearchFileResult] = []
    private var items: [Item] = []
    private var preparingPreview = false
    private var replacePlan: WorkspaceReplacePlan?
    private var includedFiles: Set<URL> = []

    package init(documents: DocumentStore, applyBuffers: @escaping ([EditorTextEditGroup]) -> Bool,
         openMatch: @escaping (URL, WorkspaceSearchLineMatch, NSRange) -> Void) {
        self.documents = documents
        self.applyBuffers = applyBuffers
        self.openMatch = openMatch
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError() }

    package override func loadView() {
        let container = NSView()
        view = container
        query.placeholderString = L10n.text("Search project")
        query.setAccessibilityLabel(L10n.text("Search project"))
        query.sendsSearchStringImmediately = false
        query.sendsWholeSearchString = true
        query.delegate = self
        query.target = self
        query.action = #selector(searchNow)

        replaceToggle.bezelStyle = .inline
        replaceToggle.isBordered = false
        replaceToggle.imagePosition = .imageOnly
        replaceToggle.toolTip = L10n.text("Toggle Replace")
        replaceToggle.setAccessibilityLabel(replaceToggle.toolTip)
        replaceToggle.target = self
        replaceToggle.action = #selector(toggleReplace)
        updateReplaceToggle()
        let queryRow = NSStackView(views: [replaceToggle, query])
        queryRow.alignment = .centerY
        queryRow.spacing = 3

        replacement.placeholderString = L10n.text("Replace")
        replacement.setAccessibilityLabel(replacement.placeholderString)
        replacement.toolTip = L10n.text("Use $1, $2, and so on for regular expression capture groups.")
        replacement.bezelStyle = .roundedBezel
        replacement.font = Theme.uiFont
        replacement.delegate = self
        replacement.target = self
        replacement.action = #selector(previewReplace)

        previewButton.title = L10n.text("Preview Replace")
        previewButton.action = #selector(previewReplace)
        applyButton.title = L10n.text("Replace All")
        applyButton.action = #selector(applyReplacement)
        for button in [previewButton, applyButton] {
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.target = self
        }
        let actions = NSStackView(views: [previewButton, applyButton])
        actions.spacing = 3
        replaceRow = NSStackView(views: [replacement, actions])
        replaceRow.orientation = .vertical
        replaceRow.alignment = .leading
        replaceRow.spacing = 4
        replaceRow.isHidden = true
        replacement.widthAnchor.constraint(equalTo: replaceRow.widthAnchor).isActive = true

        options.controlSize = .small
        options.target = self
        options.action = #selector(searchNow)
        options.setAccessibilityLabel(L10n.text("Search options"))
        for (option, label) in [(Option.matchCase, "Match case"), (.wholeWord, "Match whole word"),
                                (.regularExpression, "Regular expression")] {
            options.setToolTip(L10n.text(label), forSegment: option.rawValue)
            options.setWidth(25, forSegment: option.rawValue)
        }
        presentation.controlSize = .small
        presentation.selectedSegment = 0
        presentation.target = self
        presentation.action = #selector(changePresentation)
        presentation.setAccessibilityLabel(L10n.text("Result layout"))
        for (index, symbol) in ["list.bullet.indent", "list.bullet"].enumerated() {
            let label = presentation.label(forSegment: index)
            presentation.setToolTip(label, forSegment: index)
            presentation.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: label), forSegment: index)
            presentation.setLabel("", forSegment: index)
            presentation.setWidth(26, forSegment: index)
        }

        let spacer = NSView()
        let controls = NSStackView(views: [options, spacer, presentation])
        controls.spacing = 6
        summary.font = Theme.uiFontSmall
        summary.textColor = .secondaryLabelColor
        summary.maximumNumberOfLines = 3

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.headerView = nil
        outline.rowHeight = 24
        outline.indentationPerLevel = 12
        outline.style = .sourceList
        outline.backgroundColor = .clear
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(openSelected)
        outline.doubleAction = #selector(expandSelected)
        outline.onActivate = { [weak self] in self?.openSelected() }
        outline.setAccessibilityLabel(L10n.text("Project search results"))

        let scroll = NSScrollView()
        scroll.clipsToBounds = true
        scroll.contentView.clipsToBounds = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true

        let separator = NSBox()
        separator.boxType = .separator
        for child in [queryRow, replaceRow!, controls, summary, separator, scroll] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
        }
        collapsedControlsTop = controls.topAnchor.constraint(equalTo: queryRow.bottomAnchor, constant: 6)
        expandedControlsTop = controls.topAnchor.constraint(equalTo: replaceRow.bottomAnchor, constant: 6)
        NSLayoutConstraint.activate([
            queryRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 9),
            queryRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            queryRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            replaceToggle.widthAnchor.constraint(equalToConstant: 17),
            replaceRow.topAnchor.constraint(equalTo: queryRow.bottomAnchor, constant: 5),
            replaceRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 5),
            replaceRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -5),
            collapsedControlsTop,
            controls.leadingAnchor.constraint(equalTo: queryRow.leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: queryRow.trailingAnchor),
            summary.topAnchor.constraint(equalTo: controls.bottomAnchor, constant: 7),
            summary.leadingAnchor.constraint(equalTo: queryRow.leadingAnchor),
            summary.trailingAnchor.constraint(equalTo: queryRow.trailingAnchor),
            separator.topAnchor.constraint(equalTo: summary.bottomAnchor, constant: 6),
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 2),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        updateSummary()
        updateReplaceControls()
    }

    package func setRoot(_ url: URL?) {
        root = url
        scheduleSearch()
    }

    package func focusSearch() {
        view.window?.makeFirstResponder(query)
    }

    package func cancelSearch() {
        searchTask?.cancel()
        searchTask = nil
        layoutTask?.cancel()
        layoutTask = nil
    }

    package func scheduleSearch() {
        guard isViewLoaded else { return }
        runSearch(debounced: true)
    }

    package func refreshSearch() {
        if replacePlan == nil, !preparingPreview { scheduleSearch() }
    }

    package func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === replacement, replacePlan == nil, !preparingPreview { return }
        scheduleSearch()
    }

    @objc private func searchNow() {
        runSearch(debounced: false)
    }

    private func runSearch(debounced: Bool) {
        cancelSearch()
        resetReplacePlan()
        let text = query.stringValue
        results = []
        items = []
        outline.reloadData()
        guard let root, !text.isEmpty else {
            updateSummary(matches: 0)
            return
        }
        let caseSensitive = options.isSelected(forSegment: Option.matchCase.rawValue)
        let useRegex = options.isSelected(forSegment: Option.regularExpression.rawValue)
        let wholeWord = options.isSelected(forSegment: Option.wholeWord.rawValue)
        let service = searchService
        summary.textColor = .secondaryLabelColor
        summary.stringValue = L10n.text("Searching…")
        searchTask = Task { [weak self] in
            do {
                if debounced { try await Task.sleep(nanoseconds: 250_000_000) }
                let results = try await service.search(root: root, query: text, caseSensitive: caseSensitive,
                                                       useRegex: useRegex, wholeWord: wholeWord)
                try Task.checkCancellation()
                self?.results = results
                self?.rebuildResults()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.summary.textColor = .systemOrange
                self?.summary.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func toggleReplace() {
        showReplace.toggle()
        replaceRow.isHidden = !showReplace
        if showReplace {
            collapsedControlsTop.isActive = false
            expandedControlsTop.isActive = true
        } else {
            expandedControlsTop.isActive = false
            collapsedControlsTop.isActive = true
            if replacePlan != nil || preparingPreview { runSearch(debounced: false) }
        }
        updateReplaceToggle()
        updateReplaceControls()
    }

    private func updateReplaceToggle() {
        replaceToggle.image = NSImage(systemSymbolName: showReplace ? "chevron.down" : "chevron.right",
                                      accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        replaceToggle.setAccessibilityValue(showReplace ? 1 : 0)
    }

    private func resetReplacePlan() {
        preparingPreview = false
        replacePlan = nil
        includedFiles = []
        updateReplaceControls()
    }

    private func updateReplaceControls() {
        previewButton.isEnabled = showReplace && root != nil && !query.stringValue.isEmpty && !preparingPreview
        applyButton.isEnabled = showReplace && !includedFiles.isEmpty
        presentation.isEnabled = replacePlan == nil && !preparingPreview
    }

    @objc private func previewReplace() {
        guard showReplace, !preparingPreview, let root, !query.stringValue.isEmpty else { return }
        cancelSearch()
        resetReplacePlan()
        preparingPreview = true
        items = []
        results = []
        outline.reloadData()
        updateReplaceControls()
        summary.textColor = .secondaryLabelColor
        summary.stringValue = L10n.text("Preparing replacement preview…")

        let search = query.stringValue
        let replacementText = replacement.stringValue
        let matchCase = options.isSelected(forSegment: Option.matchCase.rawValue)
        let wholeWord = options.isSelected(forSegment: Option.wholeWord.rawValue)
        let regex = options.isSelected(forSegment: Option.regularExpression.rawValue)
        let openDocuments = documents.documents
        let service = replaceService
        searchTask = Task { [weak self] in
            do {
                let plan = try await service.preview(root: root, query: search, replacement: replacementText,
                                                     caseSensitive: matchCase, wholeWord: wholeWord, useRegex: regex,
                                                     openDocuments: openDocuments)
                let worker = Task.detached(priority: .userInitiated) {
                    try ResultLayout.buildPreview(from: plan)
                }
                let layout = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard let self else { return }
                self.preparingPreview = false
                self.replacePlan = plan
                self.includedFiles = Set(plan.files.map(\.fileURL))
                self.items = layout.items
                self.outline.reloadData()
                if layout.matches <= 250 { self.outline.expandItem(nil, expandChildren: true) }
                self.updatePreviewSummary()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.resetReplacePlan()
                self.showReplaceError(error)
            }
        }
    }

    @objc private func applyReplacement() {
        guard let replacePlan, !includedFiles.isEmpty else { return }
        let selected = replacePlan.files.filter { includedFiles.contains($0.fileURL) }
        do {
            _ = try replaceService.apply(replacePlan, including: includedFiles, documents: documents) { edits in
                let groups = edits.map { buffer in
                    EditorTextEditGroup(documentID: buffer.documentID, revision: buffer.revision, edits: buffer.edits.map {
                        EditorTextEdit(range: $0.range, newText: $0.newText)
                    })
                }
                guard groups.isEmpty || applyBuffers(groups) else { throw BufferChanged() }
            }
            summary.textColor = .secondaryLabelColor
            summary.stringValue = L10n.format("Replaced %@ in %@.", matchCount(selected), fileCount(selected.count))
        } catch {
            showReplaceError(error)
        }
        resetReplacePlan()
        items = []
        outline.reloadData()
    }

    private struct BufferChanged: LocalizedError {
        var errorDescription: String? { L10n.text("An open editor changed. Preview the replacements again.") }
    }

    private func showReplaceError(_ error: Error) {
        summary.textColor = .systemOrange
        switch error {
        case WorkspaceReplaceError.stale(let path):
            summary.stringValue = L10n.format("%@ changed after the preview. Preview the replacements again.", path)
        case WorkspaceReplaceError.duplicateBuffer(let path):
            summary.stringValue = L10n.format("Close the duplicate tabs for %@ and retry the edit.", path)
        case WorkspaceReplaceError.invalidCaptureReference(let reference):
            summary.stringValue = L10n.format("The regular expression has no capture group %@.", reference)
        case WorkspaceReplaceError.rollbackFailed(let message, let paths):
            summary.stringValue = L10n.format("%@ Could not restore %@.", message, paths.joined(separator: ", "))
        default:
            summary.stringValue = error.localizedDescription
        }
    }

    private func updatePreviewSummary() {
        guard let replacePlan else { return }
        let selected = replacePlan.files.filter { includedFiles.contains($0.fileURL) }
        summary.textColor = .secondaryLabelColor
        if replacePlan.files.isEmpty {
            summary.stringValue = L10n.text("No replacements to preview.")
        } else {
            summary.stringValue = L10n.format("%@ in %@ selected for replacement.", matchCount(selected),
                                            fileCount(selected.count))
        }
        updateReplaceControls()
    }

    private func matchCount(_ files: [WorkspaceReplaceFilePreview]) -> String {
        L10n.count(files.reduce(0) { $0 + $1.matchCount }, singular: "%ld match", plural: "%ld matches")
    }

    private func fileCount(_ value: Int) -> String {
        L10n.count(value, singular: "%ld file", plural: "%ld files")
    }

    private func updateSummary(matches: Int = 0) {
        summary.textColor = .secondaryLabelColor
        if root == nil {
            summary.stringValue = L10n.text("Open a folder to search.")
        } else if query.stringValue.isEmpty {
            summary.stringValue = ""
        } else {
            summary.stringValue = L10n.format("%@ in %@", L10n.count(matches, singular: "%ld match", plural: "%ld matches"),
                                         L10n.count(results.count, singular: "%ld file", plural: "%ld files"))
        }
    }

    @objc private func changePresentation() {
        if !results.isEmpty { rebuildResults() }
    }

    private func rebuildResults() {
        layoutTask?.cancel()
        let tree = presentation.selectedSegment == 0
        let results = self.results
        let worker = Task.detached(priority: .userInitiated) {
            try ResultLayout.build(from: results, tree: tree)
        }
        layoutTask = Task { [weak self] in
            await withTaskCancellationHandler {
                guard let layout = try? await worker.value, !Task.isCancelled, let self else { return }
                self.items = layout.items
                self.outline.reloadData()
                // Large result sets stay collapsed so AppKit creates rows on demand.
                if tree, layout.matches <= 250 { self.outline.expandItem(nil, expandChildren: true) }
                self.updateSummary(matches: layout.matches)
            } onCancel: {
                worker.cancel()
            }
        }
    }

    package func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? Item)?.children.count ?? items.count
    }

    package func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? Item)?.children[index] ?? items[index]
    }

    package func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? Item)?.children.isEmpty == false
    }

    package func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let item = item as? Item else { return 24 }
        switch item.kind {
        case .match(_, _, _, .some), .replaceLine: return 36
        default: return 24
        }
    }

    package func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? Item else { return nil }
        let id = NSUserInterfaceItemIdentifier("searchResultCell")
        let cell = (outlineView.makeView(withIdentifier: id, owner: nil) as? SearchResultCell) ?? SearchResultCell()
        cell.identifier = id
        let label = cell.label
        label.lineBreakMode = .byTruncatingTail
        label.font = Theme.uiFont
        label.maximumNumberOfLines = 1
        label.toolTip = item.title
        cell.setInclusion(nil)
        let badge: WorkspaceIconBadge?
        switch item.kind {
        case .folder, .file:
            label.stringValue = item.title
            label.textColor = Theme.sidebarText
            if case let .file(url) = item.kind { badge = workspaceFileIcon(url) }
            else { badge = .folder }
        case let .match(url, line, range, path):
            badge = path == nil ? nil : workspaceFileIcon(url)
            let position = "\(line.lineNumber):\(range.location + 1)"
            let prefix = path.map { "\($0):\(position)\n" } ?? "\(position)  "
            let preview = line.preview as NSString
            let start = max(0, range.location - 12)
            let end = min(preview.length, max(NSMaxRange(range), range.location + 100))
            let slice = preview.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: end - start))
            let leading = slice.location == 0 ? "" : "…"
            let trailing = NSMaxRange(slice) == preview.length ? "" : "…"
            let snippet = leading + preview.substring(with: slice) + trailing
            let text = NSMutableAttributedString(string: prefix + snippet, attributes: [
                .font: Theme.lineNumFont, .foregroundColor: Theme.sidebarText,
            ])
            text.addAttribute(.foregroundColor, value: Theme.gutterText, range: NSRange(location: 0, length: prefix.utf16.count))
            text.addAttribute(.backgroundColor, value: Theme.selection,
                              range: NSRange(location: prefix.utf16.count + leading.utf16.count + range.location - slice.location,
                                             length: range.length))
            if path != nil { label.maximumNumberOfLines = 2 }
            label.toolTip = prefix + line.preview
            label.attributedStringValue = text
        case let .replaceFile(file):
            badge = workspaceFileIcon(file.fileURL)
            label.stringValue = item.title
            label.textColor = Theme.sidebarText
            let url = file.fileURL
            cell.setInclusion(includedFiles.contains(url), label: L10n.format("Include %@ in replacements", file.relativePath)) {
                [weak self] included in
                guard let self else { return }
                if included { self.includedFiles.insert(url) }
                else { self.includedFiles.remove(url) }
                self.updatePreviewSummary()
            }
        case let .replaceLine(_, line):
            badge = nil
            let before = "\(line.lineNumber)  − \(replacementSnippet(line.before, near: line.ranges.first?.location ?? 0))"
            let indent = String(repeating: " ", count: String(line.lineNumber).count + 2)
            let after = "\(indent)+ \(replacementSnippet(line.after, near: line.ranges.first?.location ?? 0))"
            let text = NSMutableAttributedString(string: before, attributes: [
                .font: Theme.lineNumFont, .foregroundColor: Theme.gitDeleted,
            ])
            text.append(NSAttributedString(string: "\n\(after)", attributes: [
                .font: Theme.lineNumFont, .foregroundColor: Theme.gitAdded,
            ]))
            label.maximumNumberOfLines = 2
            label.toolTip = "\(line.lineNumber)  − \(line.before)\n+ \(line.after)"
            label.attributedStringValue = text
        }
        cell.setBadge(badge)
        return cell
    }

    @objc private func openSelected() {
        let row = outline.selectedRow
        guard row >= 0, let item = outline.item(atRow: row) as? Item else { return }
        switch item.kind {
        case let .match(url, line, range, _):
            openMatch(url, line, range)
        case let .replaceLine(url, line):
            guard let range = line.ranges.first else { return }
            openMatch(url, .init(lineNumber: line.lineNumber, preview: line.before, ranges: line.ranges), range)
        default: break
        }
    }

    private func replacementSnippet(_ line: String, near offset: Int) -> String {
        let source = line as NSString
        let start = min(source.length, max(0, offset - 15))
        let length = min(source.length - start, 140)
        let range = source.rangeOfComposedCharacterSequences(for: NSRange(location: start, length: length))
        let snippet = source.substring(with: range)
            .replacingOccurrences(of: "\r\n", with: "↵")
            .replacingOccurrences(of: "\n", with: "↵")
            .replacingOccurrences(of: "\r", with: "↵")
        let leading = range.location == 0 ? "" : "…"
        let trailing = NSMaxRange(range) == source.length ? "" : "…"
        return leading + snippet + trailing
    }

    @objc private func expandSelected() {
        let row = outline.clickedRow
        guard row >= 0, let item = outline.item(atRow: row), outline.isExpandable(item) else { return }
        if outline.isItemExpanded(item) { outline.collapseItem(item) } else { outline.expandItem(item) }
    }
}

private final class SearchResultCell: NSTableCellView {
    let label = NSTextField(labelWithString: "")
    private let icon = NSImageView()
    private let inclusion = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private var changeInclusion: ((Bool) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        inclusion.controlSize = .small
        inclusion.isHidden = true
        inclusion.target = self
        inclusion.action = #selector(inclusionChanged)
        let row = NSStackView(views: [inclusion, icon, label])
        row.alignment = .centerY
        row.spacing = 5
        row.detachesHiddenViews = true
        row.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        icon.setAccessibilityElement(false)
        addSubview(row)
        textField = label
        imageView = icon
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func setBadge(_ badge: WorkspaceIconBadge?) {
        icon.isHidden = badge == nil
        badge?.apply(to: icon)
    }

    func setInclusion(_ included: Bool?, label: String? = nil, onChange: ((Bool) -> Void)? = nil) {
        inclusion.isHidden = included == nil
        inclusion.state = included == true ? .on : .off
        inclusion.setAccessibilityLabel(label)
        changeInclusion = onChange
    }

    @objc private func inclusionChanged() { changeInclusion?(inclusion.state == .on) }
}

@MainActor
private final class SearchResultsOutlineView: NSOutlineView {
    var onActivate: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if event.characters == "\r" || event.characters == "\u{3}" {
            onActivate?()
        } else {
            super.keyDown(with: event)
        }
    }
}

extension ProjectSearchViewController: PluginSidebarFocus {
    package func focusSidebar() { focusSearch() }
}
