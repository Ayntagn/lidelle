import AppKit
import LiteEditCore
import LiteEditEditor
import MachO
@testable import LiteEditApp
import XCTest

final class ColdGrammarLaunchTests: XCTestCase {
    @MainActor
    func testWorkspaceLoadsOnlyTheGrammarOfTheOpenedFile() async throws {
        // dyld images are process-wide and AppKit window activation affects
        // the focus state of other workspace tests.
        let childKey = "LITEEDIT_COLD_GRAMMAR_TEST_CHILD"
        if ProcessInfo.processInfo.environment[childKey] != "1" {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [
                "xctest", "-XCTest", "AppTests.ColdGrammarLaunchTests/testWorkspaceLoadsOnlyTheGrammarOfTheOpenedFile",
                Bundle(for: Self.self).bundlePath,
            ]
            process.environment = ProcessInfo.processInfo.environment.merging([childKey: "1"]) { _, value in value }
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let log = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, log)
            XCTAssertTrue(log.contains("LiteEdit cold grammar mapping verified."), log)
            return
        }

        _ = NSApplication.shared
        let suite = "LiteEdit.ColdGrammar.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let coordinator = WindowCoordinator(commands: CommandRegistry(), defaults: defaults, startsWithWelcome: true)
        let window = try XCTUnwrap(coordinator.window)
        defer { window.close() }
        coordinator.showWindow(nil)
        coordinator.restoreAfterFirstFrame()
        for _ in 0..<100 {
            if coordinator.hasRestoredSession { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(coordinator.hasRestoredSession)
        XCTAssertTrue(coordinator.showsWelcome)
        XCTAssertEqual(grammarImages(), [])

        let files: [(String, String, String?)] = [
            ("first.go", "package p\nfunc Go() {}\n", nil),
            ("first.swift", "struct First {}\n", "Swift"),
            ("second.swift", "struct Second {}\n", nil),
            ("first.ts", "function first(): number { return 1; }\n", "TypeScript"),
            ("second.ts", "function second(): number { return 2; }\n", nil),
            ("card.tsx", "function Card() { return <div>Hello</div>; }\n", "TSX"),
        ]
        var expected: [String] = []
        for (name, source, grammar) in files {
            let file = directory.appendingPathComponent(name)
            try source.write(to: file, atomically: true, encoding: .utf8)
            XCTAssertTrue(coordinator.openExternalFile(file))
            if let grammar {
                expected.append(grammar)
                expected.sort()
                // Wait for the editor's background parse to map the image.
                for _ in 0..<200 {
                    if grammarImages().contains(grammar) { break }
                    try await Task.sleep(for: .milliseconds(5))
                }
            }
            XCTAssertEqual(grammarImages(), expected, name)
            let document = try XCTUnwrap(coordinator.documents.activeDocument)
            XCTAssertEqual(document.fileURL, file)
            let symbols = await coordinator.activeEditor.localDocumentSymbols(for: document)
            XCTAssertFalse(symbols.isEmpty, name)
            XCTAssertEqual(grammarImages(), expected, name)
        }

        await coordinator.prepareForTermination()
        print("LiteEdit cold grammar mapping verified.")
    }

    private func grammarImages() -> [String] {
        let prefix = "libLiteEditGrammar"
        return (0..<_dyld_image_count()).compactMap { index -> String? in
            guard let name = _dyld_get_image_name(index) else { return nil }
            let basename = String(cString: name).split(separator: "/").last
            guard let basename, basename.hasPrefix(prefix), basename.hasSuffix(".dylib") else { return nil }
            return String(basename.dropFirst(prefix.count).dropLast(".dylib".count))
        }.sorted()
    }
}
