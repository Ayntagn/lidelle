import AppKit
import XCTest
import LiteEditCore
@testable import LiteEditSyntax
@testable import LiteEditEditor

final class TreeSitterPerformanceTests: XCTestCase {
    @MainActor
    func testParseEditAndQuery100000LineGoFile() async throws {
        // Use the Phase 2 fixture and viewport for the rendering comparison.
        let line = "var value = \"中文🙂\"\n"
        let lineLength = line.utf16.count
        let text = String(repeating: line, count: 100_000)
        let middle = 50_000 * lineLength
        let viewport = (text as NSString).lineRange(for: NSRange(location: middle - 3_000, length: 40 * lineLength + 6_000))
        let literal = NSRange(location: middle + 12, length: 6)
        let replacement = "`新文本👩‍💻`"
        let edit = SyntaxEdit(oldRange: literal, newRange: NSRange(location: literal.location, length: replacement.utf16.count))
        let updated = (text as NSString).replacingCharacters(in: literal, with: replacement)
        let renderer = DecorationRenderer()
        let service = SyntaxService()
        let suite = "LiteEdit.ViewportBenchmark.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = ModuleSettingsStore(defaults: defaults)
        let manager = ThemeManager(settings: settings, catalog: ThemeCatalog(),
                                   reduceTransparency: { false }, increaseContrast: { false })
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let modes = GlassSurfaceMode.allCases
        let modeRenderers = modes.map { mode in
            settings.glassSurfaceMode = mode
            return DecorationRenderer(palette: manager.palette(for: dark))
        }

        let document = Document(content: text, language: .go)
        var initial: [Double] = []
        var incremental: [Double] = []
        var queries: [Double] = []
        var highlights: [Double] = []
        var fallback: [Double] = []
        var aidsPaint: [Double] = []
        var viewportAids: [Double] = []
        var modePaint = Array(repeating: [Double](), count: modes.count)
        for sample in 0...9 {
            try autoreleasepool {
                let (session, initialTime) = try timed {
                    try TreeSitterDocumentSession(language: .go, content: text, revision: 0, registry: .shared)
                }
                let snapshot = session.snapshot()
                let (tokens, queryTime) = timed { snapshot.tokens(in: viewport) }
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: Theme.editorFont, .foregroundColor: Theme.foreground, .paragraphStyle: NSParagraphStyle.default,
                ]
                let storage = NSTextStorage(string: text, attributes: attributes)
                let (_, paintTime) = timed {
                    let batch = SyntaxHighlightBatch(range: viewport, stage: .treeSitter,
                                                     syntax: snapshot.tokens(in: viewport), semantic: [])
                    renderer.render(in: storage, highlights: batch)
                }
                let aided = NSTextStorage(string: text, attributes: attributes)
                let layout = NSLayoutManager()
                layout.backgroundLayoutEnabled = false
                let visible = NSRange(location: middle, length: 40 * lineLength)
                let container = NSTextContainer(containerSize: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
                layout.addTextContainer(container)
                aided.addLayoutManager(layout)
                // Measure a scrolled editor. The initial layout needed to reach the
                // middle of a large document is outside the existing query/paint gate.
                layout.ensureLayout(forCharacterRange: visible)
                let (_, aidsTime) = timed {
                    _ = snapshot.stickyHeaders(at: visible.location)
                    let colors = Theme.bracketColors
                    for token in snapshot.bracketTokens(in: visible) {
                        layout.addTemporaryAttribute(.foregroundColor, value: colors[token.depth % colors.count],
                                                     forCharacterRange: token.range)
                    }
                    _ = snapshot.bracketPair(at: middle)
                    _ = EditorOverviewBarView.bins(count: 960, lineCount: 100_000, changes: [], diagnostics: [:])
                }
                let fallbackStorage = NSTextStorage(string: text, attributes: attributes)
                let (_, fallbackTime) = timed {
                    renderer.render(in: fallbackStorage, highlights: service.highlights(for: document, in: viewport))
                }
                // Exercise the resolved palette paint path for each mode on the same
                // snapshot. Cycle their order so each mode runs first in some trials.
                for i in modes.indices {
                    let index = (i + sample) % modes.count
                    let renderer = modeRenderers[index]
                    let themedStorage = NSTextStorage(string: text, attributes: attributes)
                    let (_, modeTime) = timed {
                        let batch = SyntaxHighlightBatch(range: viewport, stage: .treeSitter,
                                                         syntax: snapshot.tokens(in: viewport), semantic: [])
                        renderer.render(in: themedStorage, highlights: batch)
                    }
                    if sample > 0 { modePaint[index].append(modeTime) }
                }
                let (changes, incrementalTime) = try timed { try session.applyEdit(edit, content: updated, revision: 1) }
                if sample > 0 {
                    initial.append(initialTime)
                    incremental.append(incrementalTime)
                    queries.append(queryTime)
                    highlights.append(paintTime)
                    fallback.append(fallbackTime)
                    viewportAids.append(aidsTime)
                    aidsPaint.append(paintTime + aidsTime)
                } else {
                    XCTAssertTrue(tokens.contains {
                        $0.role == .keyword && $0.range == NSRange(location: middle, length: 3)
                    })
                    XCTAssertTrue(tokens.allSatisfy { NSIntersectionRange($0.range, viewport).length > 0 })
                    XCTAssertTrue(changes.allSatisfy { NSMaxRange($0) <= middle + lineLength * 2 })
                    let updatedTokens = session.snapshot().tokens(in: viewport)
                    XCTAssertTrue(updatedTokens.contains { $0.role == .string && $0.range == edit.newRange })
                    XCTAssertEqual(storage.attribute(.foregroundColor, at: middle, effectiveRange: nil) as? NSColor, Theme.keyword)
                    XCTAssertEqual(storage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor, Theme.foreground)
                }
            }
        }
        print("PHASE 3 100000 lines, \(text.utf8.count) bytes, \(viewport.length) UTF-16 units after line alignment")
        report("Initial UTF-16 buffer + parse", initial)
        report("Single-line incremental edit + reparse + damage", incremental)
        report("Buffered viewport Tree-sitter query", queries)
        report("Buffered viewport Tree-sitter query + AppKit paint", highlights)
        report("N3 visible scope, bracket and overview preparation", viewportAids)
        report("Buffered viewport query + AppKit paint and N3 decoration work", aidsPaint)
        report("Buffered viewport regex fallback + AppKit paint", fallback)
        for (mode, timings) in zip(modes, modePaint) {
            report("\(mode.rawValue) cached palette viewport query + AppKit paint", timings)
        }
        #if !DEBUG
        XCTAssertLessThanOrEqual(highlights.sorted()[highlights.count / 2], 0.62)
        XCTAssertLessThanOrEqual(aidsPaint.sorted()[aidsPaint.count / 2], 0.66)
        #endif
    }

    func testColdGrammarDecodeInFreshProcesses() throws {
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        var timings: [String: [Double]] = [:]
        for _ in 0..<5 {
            let process = Process()
            let output = Pipe()
            process.executableURL = products.appendingPathComponent("LiteEdit")
            process.arguments = ["--check-syntax-queries"]
            process.standardOutput = output
            try process.run()
            let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, result)
            for line in result.split(separator: "\n") {
                let fields = line.split(separator: " ")
                guard fields.count == 5, fields[1] == "LZFSE", let milliseconds = Double(fields[3]) else { continue }
                timings[String(fields[0]), default: []].append(milliseconds)
            }
        }
        for grammar in ["swift", "typescript", "tsx"] {
            let samples = try XCTUnwrap(timings[grammar], grammar)
            XCTAssertEqual(samples.count, 5)
            report("\(grammar) cold LZFSE decode", samples)
            #if !DEBUG
            XCTAssertLessThan(samples.sorted()[samples.count / 2], 2, grammar)
            #endif
        }
    }

    private func timed<T>(_ operation: () throws -> T) rethrows -> (T, Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try operation()
        return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }

    private func report(_ operation: String, _ timings: [Double]) {
        let sorted = timings.sorted()
        let p95 = sorted[Int(ceil(Double(sorted.count) * 0.95)) - 1]
        let values = String(format: "median %.3f ms, p95 %.3f ms, min %.3f ms, max %.3f ms",
                            sorted[sorted.count / 2], p95, sorted[0], sorted[sorted.count - 1])
        print("PHASE 3 \(operation) | \(values) | n=\(sorted.count)")
    }
}
