import LiteEditCLIProtocol
import LiteEditCore
import XCTest

final class CLIParserTests: TemporaryDirectoryTestCase {
    func testPathsAndRightmostCoordinates() throws {
        let file = directory.appendingPathComponent("名字:with spaces")
        try Data().write(to: file)
        let exact = file.appendingPathExtension("swift").appendingPathExtension("txt")
        try Data().write(to: exact)
        let numbered = directory.appendingPathComponent("literal:12")
        try Data().write(to: numbered)
        let result = try CLIParser.parse(["--wait", ".", file.lastPathComponent + ":2:3",
                                          exact.lastPathComponent + ":4", "literal:12"], cwd: directory)
        guard case let .open(request) = result else { return XCTFail("Expected an open request") }
        XCTAssertTrue(request.wait)
        XCTAssertEqual(request.targets, [
            .init(path: directory.path, directory: true),
            .init(path: file.path, line: 2, column: 3),
            .init(path: exact.path, line: 4),
            .init(path: numbered.path),
        ])
    }

    func testOptionsAndInvalidLocations() throws {
        try Data().write(to: directory.appendingPathComponent("-test"))
        try Data().write(to: directory.appendingPathComponent("file"))
        XCTAssertEqual(try CLIParser.parse(["--", "-test"], cwd: directory),
                       .open(.init(targets: [.init(path: directory.appendingPathComponent("-test").path)])))
        for arguments in [["--bad"], ["file:0"], ["file:1:0"], ["file:-2"], ["file:x"],
                          ["." + ":1"], ["--literal", "file:1"], ["-", "file"], ["--wait", "."]] {
            XCTAssertThrowsError(try CLIParser.parse(arguments, cwd: directory), "\(arguments)")
        }
        XCTAssertEqual(try CLIParser.parse(["-h"], cwd: directory), .help)
        XCTAssertEqual(try CLIParser.parse(["-v"], cwd: directory), .version)
        XCTAssertEqual(try CLIParser.parse(["-"], cwd: directory), .open(.init(stdin: true)))
    }

    func testFramingValidatesVersionAndRoundTripsRequest() throws {
        let token = UUID()
        let frame = CLIFrame(kind: .request, id: token, request: .init(stdin: true))
        let payload = try CLIFrame.encode(frame)
        XCTAssertEqual(try CLIFrame.decode(payload), frame)
        let changed = Data(String(decoding: payload, as: UTF8.self)
            .replacingOccurrences(of: "\"version\":1", with: "\"version\":42").utf8)
        XCTAssertThrowsError(try CLIFrame.decode(changed))
        XCTAssertThrowsError(try CLIFrame.decode(Data()))
    }

    @MainActor
    func testLanguageModePersists() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).languageMode, .system)
        ModuleSettingsStore(defaults: defaults).languageMode = .simplifiedChinese
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).languageMode, .simplifiedChinese)
        ModuleSettingsStore(defaults: defaults).languageMode = .english
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).languageMode, .english)
    }
}
