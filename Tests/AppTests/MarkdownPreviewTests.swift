import AppKit
import XCTest
import LiteEditCore
import LiteEditPluginMediaPreview
@testable import LiteEditEditor

final class MarkdownPreviewTests: XCTestCase {
    @MainActor
    func testMountedPreviewScalesTextAndPreservesSelection() async throws {
        let key = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { defaults.removePersistentDomain(forName: key) }
        let settings = ModuleSettingsStore(defaults: defaults)
        defer { settings.resetZoom() }
        let manager = ThemeManager(settings: settings, catalog: ThemeCatalog())
        let preview = MarkdownPreviewViewController(themeManager: manager, onHide: {})
        let scroll = try XCTUnwrap(preview.view.subviews.compactMap { $0 as? NSScrollView }.first)
        let text = try XCTUnwrap(scroll.documentView as? NSTextView)
        let document = Document(content: "# Heading\n\nBody **text**.\n", language: .markdown)
        preview.display(await MarkdownPreviewRenderer.parse(document), resetViewport: true)
        let storage = try XCTUnwrap(text.textStorage)
        let bodySize = try font(of: "Body", in: storage).pointSize
        let selection = (text.string as NSString).range(of: "text")
        text.setSelectedRange(selection)

        settings.zoomIn()
        XCTAssertGreaterThan(try font(of: "Body", in: storage).pointSize, bodySize)
        XCTAssertEqual(text.selectedRange(), selection)
        XCTAssertTrue(NSFontManager.shared.traits(of: try font(of: "text", in: storage)).contains(.boldFontMask))
        settings.resetZoom()
        XCTAssertEqual(try font(of: "Body", in: storage).pointSize, bodySize)
    }

    @MainActor
    func testRendersMarkdownBlocksAndInlineFormatting() async throws {
        let source = """
        # 中文 👩‍💻
        ## Second heading
        ### Third heading
        #### Fourth heading
        ##### Fifth heading
        ###### Sixth heading

        Some **bold**, *italic*, `inline code`, and [project](https://example.com/project).

        > A quote

        - Unordered item
        - Another item

        3. Ordered item

        ---

        Last paragraph
        """
        let preview = await MarkdownPreviewRenderer.render(Document(content: source, language: .markdown))
        let headings = ["中文 👩‍💻", "Second heading", "Third heading", "Fourth heading",
                        "Fifth heading", "Sixth heading"]
        let sizes = try headings.map { try font(of: $0, in: preview).pointSize }
        XCTAssertEqual(sizes, sizes.sorted(by: >))
        XCTAssertEqual(Set(sizes).count, 6)
        XCTAssertGreaterThan(try XCTUnwrap(sizes.last), try font(of: "Some ", in: preview).pointSize)
        XCTAssertTrue(NSFontManager.shared.traits(of: try font(of: "bold", in: preview)).contains(.boldFontMask))
        XCTAssertTrue(NSFontManager.shared.traits(of: try font(of: "italic", in: preview)).contains(.italicFontMask))
        XCTAssertTrue(try font(of: "inline code", in: preview).isFixedPitch)
        XCTAssertEqual(try attribute(.link, of: "project", in: preview) as? URL,
                       URL(string: "https://example.com/project"))
        XCTAssertGreaterThan(
            try XCTUnwrap(attribute(.paragraphStyle, of: "A quote", in: preview) as? NSParagraphStyle).headIndent, 0)
        XCTAssertTrue(preview.string.contains("•\tUnordered item"))
        XCTAssertTrue(preview.string.contains("3.\tOrdered item"))
        XCTAssertTrue(preview.string.contains("⸻"))
        XCTAssertFalse(preview.string.contains("**bold**"))
        XCTAssertFalse(preview.string.contains("https://"))
    }

    @MainActor
    func testFencedGoUsesSyntaxColorsWithoutChangingSourceOrEditorStorage() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).md")
        let source = "# 原文 🦊\r\n\r\n```go\r\npackage main\r\nvar answer = 42\r\n```\r\n"
        try source.write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }

        let events = EventBus()
        let documents = DocumentStore(events: events)
        let document = try documents.openFile(url: url, inNewTab: true)
        let editor = EditorViewController(documents: documents, events: events)
        _ = editor.view
        let storage = try XCTUnwrap(editor.textView.textStorage)
        let preview = await MarkdownPreviewRenderer.render(document)

        XCTAssertTrue(preview.string.contains("原文 🦊"))
        XCTAssertTrue(try font(of: "package", in: preview).isFixedPitch)
        XCTAssertEqual(try attribute(.foregroundColor, of: "package", in: preview) as? NSColor, Theme.keyword)
        XCTAssertEqual(try attribute(.foregroundColor, of: "42", in: preview) as? NSColor, Theme.number)
        XCTAssertEqual(Array(storage.string.utf8), Array(source.utf8))
        XCTAssertEqual(documents.document(id: document.id)?.content, source)
        XCTAssertEqual(documents.document(id: document.id)?.revision, 0)
        XCTAssertEqual(documents.document(id: document.id)?.isModified, false)
    }

    @MainActor
    func testPipeTableHasNativeCellsAndColumnAlignment() async throws {
        let source = """
        | Language | Count |
        | :------- | ----: |
        | **简体** | 42 |
        """
        let preview = await MarkdownPreviewRenderer.render(Document(content: source, language: .markdown))
        let headerStyle = try XCTUnwrap(attribute(.paragraphStyle, of: "Language", in: preview) as? NSParagraphStyle)
        let countStyle = try XCTUnwrap(attribute(.paragraphStyle, of: "42", in: preview) as? NSParagraphStyle)
        let headerCell = try XCTUnwrap(headerStyle.textBlocks.first as? NSTextTableBlock)
        let countCell = try XCTUnwrap(countStyle.textBlocks.first as? NSTextTableBlock)
        XCTAssertEqual(headerCell.table.numberOfColumns, 2)
        XCTAssertTrue(headerCell.table === countCell.table)
        XCTAssertEqual(headerCell.startingRow, 0)
        XCTAssertEqual(countCell.startingRow, 1)
        XCTAssertEqual(countCell.startingColumn, 1)
        XCTAssertEqual(countStyle.alignment, .right)
        XCTAssertTrue(NSFontManager.shared.traits(of: try font(of: "简体", in: preview)).contains(.boldFontMask))
        XCTAssertFalse(preview.string.contains("|"))

        let textView = NSTextView(usingTextLayoutManager: false)
        textView.frame.size = NSSize(width: 360, height: 220)
        let storage = try XCTUnwrap(textView.textStorage)
        let layout = try XCTUnwrap(textView.layoutManager)
        let container = try XCTUnwrap(textView.textContainer)
        container.containerSize = NSSize(width: 360, height: 220)
        storage.setAttributedString(preview)
        layout.ensureLayout(for: container)
        func rect(of text: String) -> NSRect {
            let characters = (preview.string as NSString).range(of: text)
            let glyphs = layout.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
            return layout.boundingRect(forGlyphRange: glyphs, in: container)
        }
        XCTAssertEqual(rect(of: "Language").minY, rect(of: "Count").minY, accuracy: 1)
        XCTAssertLessThan(rect(of: "Language").maxX, rect(of: "Count").minX)
        XCTAssertLessThan(rect(of: "Count").minY, rect(of: "42").minY)
    }

    private func attribute(_ key: NSAttributedString.Key, of text: String,
                           in preview: NSAttributedString) throws -> Any? {
        let range = (preview.string as NSString).range(of: text)
        let index = try XCTUnwrap(range.location == NSNotFound ? nil : range.location, "Missing \(text) in preview")
        return preview.attribute(key, at: index, effectiveRange: nil)
    }

    private func font(of text: String, in preview: NSAttributedString) throws -> NSFont {
        try XCTUnwrap(attribute(.font, of: text, in: preview) as? NSFont)
    }
}
