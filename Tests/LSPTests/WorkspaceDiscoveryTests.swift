import Foundation
import LiteEditLSP
import XCTest

final class WorkspaceDiscoveryTests: XCTestCase {
    func testWorkspaceDiscoveryStopsAtFilesystemRootWithoutAMarker() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        XCTAssertNil(LanguageServerManager.workspaceRoot(for: nil, workspace: folder))

        let file = folder.appendingPathComponent("standalone.go")
        try Data().write(to: file)
        XCTAssertEqual(LanguageServerManager.workspaceRoot(for: file)?.path, LSPFileURI.canonicalURL(folder).path)
    }

    func testWorkspaceDiscoveryPrefersEnclosingGoWorkAndOtherwiseFindsGoMod() throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let module = folder.appendingPathComponent("module", isDirectory: true)
        let source = module.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data().write(to: module.appendingPathComponent("go.mod"))
        let file = source.appendingPathComponent("main.go")
        try Data().write(to: file)

        XCTAssertEqual(LanguageServerManager.workspaceRoot(for: file)?.path, LSPFileURI.canonicalURL(module).path)
        XCTAssertEqual(LanguageServerManager.workspaceRoot(for: nil, workspace: source)?.path,
                       LSPFileURI.canonicalURL(module).path)

        try Data().write(to: folder.appendingPathComponent("go.work"))
        XCTAssertEqual(LanguageServerManager.workspaceRoot(for: file)?.path, LSPFileURI.canonicalURL(folder).path)
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}
