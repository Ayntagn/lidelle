import AppKit
import LiteEditCore
import LiteEditSyntax

@MainActor
package enum MarkdownPreviewRenderer {
    package static func render(_ document: Document) async -> NSAttributedString {
        let parsed = await parse(document)
        guard !Task.isCancelled else { return NSAttributedString() }
        return render(parsed, palette: nil)
    }

    package static func parse(_ document: Document) async -> AttributedString {
        let parsing = Task.detached(priority: .userInitiated) {
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full)
            return (try? AttributedString(markdown: document.content, options: options,
                                          baseURL: document.fileURL)) ?? AttributedString(document.content)
        }
        return await parsing.value
    }

    package static func render(_ markdown: AttributedString, palette: ThemePalette?) -> NSAttributedString {
        var renderer = Renderer(markdown: markdown, palette: palette)
        return renderer.render()
    }

    private struct Block {
        let intent: PresentationIntent?
        var range: Range<AttributedString.Index>

        var components: [PresentationIntent.IntentType] { intent?.components ?? [] }
        var kind: PresentationIntent.Kind { components.first?.kind ?? .paragraph }

        var tableCell: TableCell? {
            guard case let .tableCell(column) = kind,
                  let table = components.first(where: {
                      if case .table = $0.kind { return true }
                      return false
                  }),
                  case let .table(columns) = table.kind else { return nil }
            let row = components.compactMap { component -> Int? in
                if case let .tableRow(row) = component.kind { return row }
                return nil
            }.first ?? 0
            return TableCell(tableID: table.identity, columns: columns, row: row, column: column)
        }
    }

    private struct TableCell {
        let tableID: Int
        let columns: [PresentationIntent.TableColumn]
        let row: Int
        let column: Int
    }

    @MainActor
    private struct Renderer {
        let markdown: AttributedString
        let palette: ThemePalette?
        private let preview = NSMutableAttributedString()
        private let bodyFont = NSFont.systemFont(ofSize: 14)
        private var seenListItems: Set<Int> = []

        private var foreground: NSColor { palette?.foreground ?? Theme.foreground }
        private var secondaryText: NSColor { palette?.previewSecondaryText ?? Theme.gutterText }
        private var codeBackground: NSColor { palette?.currentLine ?? Theme.previewCodeBackground }

        init(markdown: AttributedString, palette: ThemePalette?) {
            self.markdown = markdown
            self.palette = palette
        }

        mutating func render() -> NSAttributedString {
            var blocks: [Block] = []
            for run in markdown.runs {
                if let last = blocks.indices.last, blocks[last].intent == run.presentationIntent {
                    blocks[last].range = blocks[last].range.lowerBound..<run.range.upperBound
                } else {
                    blocks.append(Block(intent: run.presentationIntent, range: run.range))
                }
            }

            preview.beginEditing()
            var index = blocks.startIndex
            while index < blocks.endIndex {
                let block = blocks[index]
                if let cell = block.tableCell {
                    var rows: [Int: [Int: Block]] = [:]
                    while index < blocks.endIndex, let next = blocks[index].tableCell, next.tableID == cell.tableID {
                        rows[next.row, default: [:]][next.column] = blocks[index]
                        index += 1
                    }
                    appendTable(columns: cell.columns, rows: rows)
                } else {
                    appendBlock(block)
                    index += 1
                }
            }
            preview.endEditing()
            return NSAttributedString(attributedString: preview)
        }

        private mutating func appendBlock(_ block: Block) {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 3
            style.paragraphSpacing = 10
            var font = bodyFont
            var color = foreground
            var prefix = ""

            let quoteDepth = block.components.filter { $0.kind == .blockQuote }.count
            if quoteDepth > 0 {
                let inset = CGFloat(quoteDepth) * 16
                style.firstLineHeadIndent = inset
                style.headIndent = inset
                color = secondaryText
                prefix = "│  "
            }

            let listItems = block.components.filter {
                if case .listItem = $0.kind { return true }
                return false
            }
            if let item = listItems.first, case let .listItem(ordinal) = item.kind,
               let itemIndex = block.components.firstIndex(of: item) {
                let indent = CGFloat(listItems.count - 1) * 20 + style.headIndent
                style.headIndent = indent + 28
                style.firstLineHeadIndent = style.headIndent
                style.paragraphSpacing = 3
                if seenListItems.insert(item.identity).inserted {
                    style.firstLineHeadIndent = indent
                    style.tabStops = [NSTextTab(textAlignment: .left, location: style.headIndent)]
                    let ordered = block.components.dropFirst(itemIndex + 1).first?.kind == .orderedList
                    prefix += ordered ? "\(ordinal).\t" : "•\t"
                }
            }

            switch block.kind {
            case let .header(level):
                let sizes: [CGFloat] = [28, 24, 21, 18, 16, 15]
                let size = sizes[max(0, min(level - 1, sizes.count - 1))]
                font = .systemFont(ofSize: size, weight: .semibold)
                style.paragraphSpacingBefore = 12
            case .thematicBreak:
                style.paragraphSpacingBefore = 6
                color = secondaryText
            case let .codeBlock(language):
                appendCode(String(markdown[block.range].characters), language: language, style: style)
                return
            default:
                break
            }

            let attributes: [NSAttributedString.Key: Any] = [
                .font: font, .foregroundColor: color, .paragraphStyle: style,
            ]
            if !prefix.isEmpty { append(prefix, attributes: attributes) }
            appendInline(block, attributes: attributes)
            append("\n", attributes: attributes)
        }

        private func appendCode(_ code: String, language: String?, style: NSMutableParagraphStyle) {
            let range = NSRange(location: preview.length, length: code.utf16.count)
            style.firstLineHeadIndent += 10
            style.headIndent += 10
            style.paragraphSpacing = 0
            style.lineSpacing = 2
            let attributes: [NSAttributedString.Key: Any] = [
                .font: Theme.editorFont, .foregroundColor: foreground,
                .backgroundColor: codeBackground, .paragraphStyle: style,
            ]
            append(code, attributes: attributes)
            if let name = language?.split(whereSeparator: \.isWhitespace).first {
                let aliases = ["golang": "go", "py3": "py", "python": "py", "rust": "rs",
                               "javascript": "js", "typescript": "ts", "bash": "sh", "shell": "sh"]
                let hint = name.lowercased()
                let url = URL(fileURLWithPath: "preview." + (aliases[hint] ?? hint))
                let syntax = RegexSyntaxEngine.cached(for: DocumentLanguage.detect(for: url))
                syntax.enumerateTokens(in: code, range: NSRange(location: 0, length: range.length)) { span in
                    preview.addAttribute(.foregroundColor, value: palette?.color(for: span.role) ?? Theme.color(for: span.role),
                                         range: NSRange(location: range.location + span.range.location,
                                                        length: span.range.length))
                }
            }
            if !code.hasSuffix("\n") { append("\n", attributes: attributes) }
            append("\n", attributes: [.font: bodyFont])
        }

        private func appendTable(columns: [PresentationIntent.TableColumn], rows: [Int: [Int: Block]]) {
            guard !columns.isEmpty, let lastRow = rows.keys.max() else { return }
            let table = NSTextTable()
            table.numberOfColumns = columns.count
            table.collapsesBorders = true

            for row in 0...lastRow {
                for (column, specification) in columns.enumerated() {
                    let cell = NSTextTableBlock(table: table, startingRow: row, rowSpan: 1,
                                                startingColumn: column, columnSpan: 1)
                    cell.setWidth(8, type: .absolute, for: .padding)
                    cell.setWidth(1, type: .absolute, for: .border)
                    cell.setBorderColor(Theme.border)
                    cell.backgroundColor = row == 0 ? codeBackground : palette?.background ?? Theme.background

                    let style = NSMutableParagraphStyle()
                    style.textBlocks = [cell]
                    switch specification.alignment {
                    case .left: style.alignment = .left
                    case .center: style.alignment = .center
                    case .right: style.alignment = .right
                    @unknown default: style.alignment = .natural
                    }
                    let attributes: [NSAttributedString.Key: Any] = [
                        .font: NSFont.systemFont(ofSize: bodyFont.pointSize, weight: row == 0 ? .semibold : .regular),
                        .foregroundColor: foreground, .paragraphStyle: style,
                    ]
                    if let block = rows[row]?[column] { appendInline(block, attributes: attributes) }
                    append("\n", attributes: attributes)
                }
            }
            append("\n", attributes: [.font: bodyFont])
        }

        private func appendInline(_ block: Block, attributes: [NSAttributedString.Key: Any]) {
            let baseFont = attributes[.font] as? NSFont ?? bodyFont
            for run in markdown[block.range].runs {
                var styled = attributes
                let intent = run.inlinePresentationIntent ?? []
                var font = baseFont
                if intent.contains(.code) {
                    font = .monospacedSystemFont(ofSize: baseFont.pointSize - 1, weight: .regular)
                    styled[.backgroundColor] = codeBackground
                }
                if intent.contains(.stronglyEmphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                }
                if intent.contains(.emphasized) {
                    font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                }
                styled[.font] = font
                if intent.contains(.strikethrough) { styled[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if let url = run.link?.absoluteURL, Self.isSupportedLink(url) { styled[.link] = url }
                append(String(markdown[run.range].characters), attributes: styled)
            }
        }

        private static func isSupportedLink(_ url: URL) -> Bool {
            switch url.scheme?.lowercased() {
            case "http", "https", "mailto": return true
            case "file":
                return DocumentLanguage.detect(for: url) != .plainText || url.pathExtension.lowercased() == "txt"
            default: return false
            }
        }

        private func append(_ text: String, attributes: [NSAttributedString.Key: Any]) {
            preview.append(NSAttributedString(string: text, attributes: attributes))
        }
    }
}
