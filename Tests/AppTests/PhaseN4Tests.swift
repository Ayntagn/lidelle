@testable import LiteEditWorkspaceUI
@testable import LiteEditPluginMediaPreview
import AppKit
import ImageIO
import PDFKit
import XCTest
@testable import LiteEditApp
import LiteEditCLIProtocol
@testable import LiteEditCore
@testable import LiteEditEditor
import LiteEditPluginAPI
import LiteEditPluginShell

@MainActor
final class PhaseN4Tests: XCTestCase {
    func testCLIFileLocationAndWaitFollowsMoveAndMerge() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let file = directory.appendingPathComponent("test.txt")
        try "zero\n中😀尾\n".write(to: file, atomically: true, encoding: .utf8)
        let id = UUID()
        let shell = try await activateShell(in: coordinator)
        let opened = try shell.openCLIRequest(.init(targets: [.init(path: file.path, line: 2, column: 3)], wait: true))
        XCTAssertEqual(coordinator.activeEditor.selectedUTF16Range.location, 6)
        let original = try XCTUnwrap(coordinator.editorLayout.focusedPane.activeTab)
        shell.attachments.attach(id, tabs: opened.tabs, input: nil)
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let copy = try XCTUnwrap(coordinator.editorLayout.focusedPane.activeTab)
        coordinator.closeCurrentTab()
        XCTAssertEqual(shell.attachments.tabs(for: id), [original.id])
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        let survivor = try XCTUnwrap(coordinator.editorLayout.focusedPane.activeTab)
        XCTAssertNotEqual(copy.id, survivor.id)
        coordinator.mergeAllPanes()
        XCTAssertEqual(shell.attachments.tabs(for: id), [survivor.id])
        coordinator.closeCurrentTab()
        XCTAssertTrue(shell.attachments.tabs(for: id).isEmpty)
    }

    func testStdinUTF8AndSessionExclusion() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let recentFiles = RecentItems.files
        let shell = try await activateShell(in: coordinator)
        let opened = try shell.openCLIRequest(.init(stdin: true))
        let document = try XCTUnwrap(opened.input)
        XCTAssertFalse(coordinator.activeEditor.isDocumentEditable)
        let bytes = Array("中😀尾".utf8)
        var decoder = CLIUTF8Stream()
        XCTAssertEqual(decoder.decode(Data(bytes[0..<2])), "")
        let first = decoder.decode(Data(bytes[2..<5]))
        XCTAssertEqual(first, "中")
        let rest = decoder.decode(Data(bytes[5...]), finished: true)
        XCTAssertEqual(rest, "😀尾")
        shell.updateCLIInput(document, text: first + rest)
        coordinator.saveSession()
        XCTAssertTrue(SessionStore(defaults: defaults).load().files.isEmpty)
        XCTAssertEqual(RecentItems.files, recentFiles)
        shell.finishCLIInput(document, truncated: true)
        XCTAssertTrue(coordinator.activeEditor.isDocumentEditable)
        XCTAssertEqual(coordinator.activeEditor.displayedText, "中😀尾")
    }

    func testStdinDetectionRepaintsTextReceivedBeforeTheLanguageSignal() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let shell = try await activateShell(in: coordinator)
        let opened = try shell.openCLIRequest(.init(stdin: true))
        let input = try XCTUnwrap(opened.input)
        let editor = coordinator.activeEditor
        let first = "int count = 7; // 中🙂\r\n"
        shell.updateCLIInput(input, text: first)
        XCTAssertEqual(editor.selectedLanguage, .plainText)
        let storage = try XCTUnwrap(editor.textView.textStorage)
        let numberOffset = (first as NSString).range(of: "7").location
        let plain = storage.attribute(.foregroundColor, at: numberOffset, effectiveRange: nil) as? NSColor

        shell.updateCLIInput(input, text: first + "/* vim:ft=c: */\r\n")
        XCTAssertEqual(editor.selectedLanguage, .c)
        try await eventually {
            storage.attribute(.foregroundColor, at: numberOffset, effectiveRange: nil) as? NSColor != plain
        }
        shell.finishCLIInput(input, truncated: false)
        XCTAssertTrue(editor.isDocumentEditable)
    }

    func testLocalizedPaletteMatchesEitherLanguageAndCatalogsHaveParity() throws {
        let chinese = L10n.Catalog(mode: .simplifiedChinese)
        XCTAssertEqual(chinese.text("Open Source"), "打开源代码")
        XCTAssertEqual(chinese.text("unlisted English"), "unlisted English")
        XCTAssertEqual(chinese.keys, L10n.Catalog(mode: .english).keys)
        XCTAssertFalse(chinese.keys.isEmpty)
        let registry = CommandRegistry()
        let id = CommandID("fixture")
        registry.register(.init(id: id, title: chinese.text("Open Source"), aliases: ["Open Source"])) {}
        XCTAssertEqual(registry.searchCommands(query: "源代码").map(\.id), [id])
        XCTAssertEqual(registry.searchCommands(query: "open source").map(\.id), [id])
    }

    func testNativeRasterSVGAndPDFFixtures() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let raster = directory.appendingPathComponent("pixel.png")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 20, pixelsHigh: 10,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.setColor(.red, atX: 0, y: 0)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: raster)
        XCTAssertEqual(MediaKind.classify(raster), .raster)
        let decoded = try MediaRaster.decode(raster, maxPixels: 512)
        XCTAssertEqual(decoded.image.width, 20)
        XCTAssertEqual(decoded.image.height, 10)
        for ext in ["jpg", "pdf", "svg"] {
            let bad = directory.appendingPathComponent("invalid." + ext)
            try Data("bad file".utf8).write(to: bad)
            switch ext {
            case "jpg": XCTAssertThrowsError(try MediaRaster.decode(bad, maxPixels: 512))
            case "pdf": XCTAssertNil(PDFDocument(url: bad))
            default: XCTAssertThrowsError(try MediaSVG.inspect(bad))
            }
        }
        let svg = directory.appendingPathComponent("graphic.svg")
        try """
        <svg xmlns="http://www.w3.org/2000/svg" width="20" height="10" viewBox="0 0 20 10"><path d="M0 0h20v10z"/></svg>
        """.write(to: svg, atomically: true, encoding: .utf8)
        XCTAssertEqual(MediaKind.classify(svg), .svg)
        XCTAssertEqual(try MediaSVG.inspect(svg).metadata, "0 0 20 10")
    }

    func testImageZoomKeepsItsAnchorAndPanesRestoreIndependently() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let url = directory.appendingPathComponent("photo.jpg")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1000, pixelsHigh: 700,
            bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: url)
        XCTAssertFalse(coordinator.modules.isActive(id: MediaPreviewModule.moduleID))
        let decoded = try MediaRaster.decode(url, maxPixels: 500)
        XCTAssertEqual(decoded.image.width, 500)
        XCTAssertEqual(decoded.image.height, 350)
        let host = ImageZoomScroll(image: NSImage(cgImage: decoded.image, size: .zero),
                                   size: CGSize(width: 1000, height: 700))
        host.frame = CGRect(x: 0, y: 0, width: 350, height: 300)
        host.layoutSubtreeIfNeeded()
        host.setZoom(1)
        host.pan(to: CGPoint(x: 150, y: 100))
        let point = CGPoint(x: 160, y: 160)
        let anchor = host.contentView.convert(point, from: host)
        host.setZoom(2, at: anchor)
        let anchored = host.contentView.convert(point, from: host)
        XCTAssertEqual(anchored.x, anchor.x, accuracy: 1)
        XCTAssertEqual(anchored.y, anchor.y, accuracy: 1)

        coordinator.openFile(url)
        try await eventually { coordinator.activeMediaPreview?.isReady == true }
        let left = try XCTUnwrap(coordinator.activeMediaPreview)
        let leftID = coordinator.editorLayout.focusedPaneID
        let window = try XCTUnwrap(coordinator.window)
        let fontSize = coordinator.settings.editorFontSize
        let fit = left.state.zoom
        func zoomKey(_ characters: String, _ code: UInt16) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
            XCTAssertTrue(coordinator.handleViewZoomKey(event))
        }
        try zoomKey("=", 24)
        XCTAssertGreaterThan(left.state.zoom, fit)
        let enlarged = left.state.zoom
        try zoomKey("-", 27)
        XCTAssertLessThan(left.state.zoom, enlarged)
        try zoomKey("0", 29)
        XCTAssertTrue(left.state.fit)
        XCTAssertEqual(left.state.zoom, fit, accuracy: 0.01)
        XCTAssertEqual(coordinator.settings.editorFontSize, fontSize)
        try zoomKey("=", 24)
        XCTAssertTrue(coordinator.splitPane(.sideBySide))
        try await eventually { coordinator.activeMediaPreview?.isReady == true }
        let right = try XCTUnwrap(coordinator.activeMediaPreview)
        XCTAssertEqual(left.asset, right.asset)
        right.zoom(.inwards)
        XCTAssertGreaterThan(right.state.zoom, left.state.zoom)
        let zooms = [left.state.zoom, right.state.zoom]
        coordinator.saveSession()
        let restored = WindowCoordinator(commands: CommandRegistry(), defaults: defaults)
        defer { restored.window?.close(); restored.deactivateSidebarModules() }
        restored.restoreSession()
        try await eventually { restored.activeMediaPreview?.isReady == true }
        XCTAssertEqual(try XCTUnwrap(restored.activeMediaPreview).state.zoom, zooms[1], accuracy: 0.01)
        restored.focusPane(leftID)
        try await eventually { restored.activeMediaPreview?.isReady == true }
        XCTAssertEqual(try XCTUnwrap(restored.activeMediaPreview).state.zoom, zooms[0], accuracy: 0.01)
    }

    func testSVGSourceToggleRendersUnsavedEditsAndRejectsExternalReferences() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let svg = directory.appendingPathComponent("vector.svg")
        let source = """
        <svg xmlns="http://www.w3.org/2000/svg" width="24" height="12" viewBox="0 0 24 12">
          <defs><linearGradient id="g"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient></defs>
          <path transform="translate(1 1)" d="M0 0h22v10z" fill="url(#g)" opacity=".8"/>
          <text x="1" y="9">Hi</text>
        </svg>
        """
        try source.write(to: svg, atomically: true, encoding: .utf8)
        coordinator.openFile(svg)
        try await eventually { coordinator.activeMediaPreview?.isReady == true }
        let id = try XCTUnwrap(coordinator.editorLayout.focusedDocumentID)
        coordinator.toggleSVGSource(showSource: true)
        XCTAssertNil(coordinator.activeMediaPreview)
        XCTAssertTrue(coordinator.activeEditor.isDocumentEditable)
        XCTAssertEqual(coordinator.activeEditor.displayedText, source)
        XCTAssertTrue(coordinator.activeEditor.applyTextEdits([.init(range: NSRange(location: 0, length: source.utf16.count),
            newText: "<svg xmlns=\"http://www.w3.org/2000/svg\"><image href=\"https://example.invalid/image.png\"/></svg>")],
            to: id, revision: 1, actionName: "Edit SVG"))
        coordinator.toggleSVGSource(showSource: false)
        try await eventually { coordinator.activeMediaPreview?.previewError != nil }
        XCTAssertEqual(coordinator.activeMediaPreview?.previewError, L10n.text("SVG preview requires a self-contained file."))
        XCTAssertEqual(try String(contentsOf: svg, encoding: .utf8), source)
        coordinator.toggleSVGSource(showSource: true)
        XCTAssertTrue(coordinator.activeEditor.displayedText.contains("example.invalid"))

        let malformed = directory.appendingPathComponent("broken.svg")
        try "<svg><path></svg>".write(to: malformed, atomically: true, encoding: .utf8)
        coordinator.openFile(malformed)
        try await eventually { coordinator.activeMediaPreview?.previewError != nil }
        coordinator.toggleSVGSource(showSource: true)
        XCTAssertEqual(coordinator.activeEditor.displayedText, "<svg><path></svg>")
    }

    func testPDFOpensRotatedCroppedPagesAndReleasesItsDocumentOnClose() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let url = directory.appendingPathComponent("pages.pdf")
        var box = CGRect(x: 0, y: 0, width: 300, height: 500)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for _ in 0..<3 {
            context.beginPDFPage(nil)
            context.fill(CGRect(x: 20, y: 20, width: 40, height: 60))
            context.endPDFPage()
        }
        context.closePDF()
        let source = try XCTUnwrap(PDFDocument(url: url))
        let edited = try XCTUnwrap(source.page(at: 1))
        edited.rotation = 90
        edited.setBounds(CGRect(x: 15, y: 20, width: 240, height: 390), for: .cropBox)
        XCTAssertTrue(source.write(to: url))
        let encrypted = directory.appendingPathComponent("locked.pdf")
        XCTAssertTrue(source.write(to: encrypted, withOptions: [.ownerPasswordOption: "fixture-owner", .userPasswordOption: "open-secret"]))
        let read = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertEqual(read.pageCount, 3)
        let rotated = try XCTUnwrap(read.page(at: 1))
        XCTAssertEqual(rotated.rotation, 90)
        XCTAssertEqual(min(rotated.bounds(for: .cropBox).width, rotated.bounds(for: .cropBox).height), 240)
        coordinator.openFile(url)
        if MediaPreviewController.canRenderPDF {
            try await eventually { coordinator.activeMediaPreview?.isReady == true }
            let preview = try XCTUnwrap(coordinator.activeMediaPreview)
            let host = try XCTUnwrap(preview.pdfView)
            XCTAssertEqual(host.document?.pageCount, 3)
            let second = try XCTUnwrap(host.document?.page(at: 1))
            host.go(to: second)
            try await eventually { preview.state.page == 1 }
            coordinator.closeCurrentTab()
            XCTAssertNil(host.document)
        } else {
            try await eventually { coordinator.activeMediaPreview?.previewError != nil }
            XCTAssertEqual(coordinator.activeMediaPreview?.previewError, MediaError.pdfGraphicsUnavailable.localizedDescription)
            coordinator.closeCurrentTab()
        }

        coordinator.openFile(encrypted)
        try await eventually { coordinator.activeMediaPreview?.pdfView?.document?.isLocked == true }
        let locked = try XCTUnwrap(coordinator.activeMediaPreview)
        XCTAssertFalse(locked.isReady)
        let lockedHost = try XCTUnwrap(locked.pdfView)
        coordinator.closeCurrentTab()
        XCTAssertNil(lockedHost.document)
        let corrupt = directory.appendingPathComponent("bad.pdf")
        try Data("%PDF-".utf8).write(to: corrupt)
        coordinator.openFile(corrupt)
        try await eventually { coordinator.activeMediaPreview?.previewError != nil }
        XCTAssertNil(coordinator.activeMediaPreview?.pdfView?.document)
    }

    func testConcurrentCLIRequestsAndDetachPreserveOtherWaiters() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let file = directory.appendingPathComponent("existing.txt")
        try "content".write(to: file, atomically: true, encoding: .utf8)
        let shell = try await activateShell(in: coordinator)
        let first = try connection(in: shell)
        let second = try connection(in: shell)
        defer { first.socket.interrupt(); second.socket.interrupt() }
        let request = CLIRequest(targets: [.init(path: directory.path, directory: true), .init(path: file.path)], wait: true)
        async let openedFirst: Void = requestOpen(first, request)
        async let openedSecond: Void = requestOpen(second, request)
        _ = try await (openedFirst, openedSecond)
        let tab = try XCTUnwrap(coordinator.editorLayout.focusedPane.activeTab)
        XCTAssertEqual(shell.attachments.tabs(for: first.id), [tab.id])
        XCTAssertEqual(shell.attachments.tabs(for: second.id), [tab.id])
        coordinator.saveSession()
        XCTAssertEqual(SessionStore(defaults: defaults).load().folder?.standardizedFileURL.path, directory.standardizedFileURL.path)
        first.socket.interrupt()
        try await eventually { shell.attachments.tabs(for: first.id).isEmpty }
        XCTAssertEqual(shell.attachments.tabs(for: second.id), [tab.id])
        coordinator.closeCurrentTab()
        let reply = try await second.socket.receiveAsync(for: second.id)
        XCTAssertEqual(reply.kind, .finished)
    }

    func testCLIWaitSurvivesCanceledSavePromptAndFinishesOnClose() async throws {
        var decision: ((NSApplication.ModalResponse) -> Void)?
        let (coordinator, directory, defaults) = try fixture { _, _, completion in decision = completion }
        defer { cleanup(coordinator, directory, defaults) }
        let file = directory.appendingPathComponent("edit.txt")
        try "content".write(to: file, atomically: true, encoding: .utf8)
        let shell = try await activateShell(in: coordinator)
        let peer = try connection(in: shell)
        defer { peer.socket.interrupt() }
        try await requestOpen(peer, .init(targets: [.init(path: file.path)], wait: true))
        let tab = try XCTUnwrap(coordinator.editorLayout.focusedPane.activeTab)
        XCTAssertTrue(coordinator.activeEditor.applyTextEdits([.init(range: NSRange(location: 0, length: 0), newText: "dirty ")],
            to: tab.documentID, revision: 0, actionName: "Typing"))
        coordinator.closeCurrentTab()
        try XCTUnwrap(decision)(.alertThirdButtonReturn)
        XCTAssertEqual(shell.attachments.tabs(for: peer.id), [tab.id])
        coordinator.closeCurrentTab()
        try XCTUnwrap(decision)(.alertSecondButtonReturn)
        let reply = try await peer.socket.receiveAsync(for: peer.id)
        XCTAssertEqual(reply.kind, .finished)
    }

    func testCLIStreamingFramesUnlockStdinAtEOF() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let shell = try await activateShell(in: coordinator)
        let peer = try connection(in: shell)
        defer { peer.socket.interrupt() }
        try await requestOpen(peer, .init(stdin: true))
        XCTAssertFalse(coordinator.activeEditor.isDocumentEditable)
        let bytes = Array("中😀尾".utf8)
        for range in [0..<2, 2..<5, 5..<bytes.count] {
            try peer.socket.send(.init(kind: .chunk, id: peer.id, bytes: Data(bytes[range])))
        }
        try await eventually { coordinator.activeEditor.displayedText == "中😀尾" }
        XCTAssertFalse(coordinator.activeEditor.isDocumentEditable)
        try peer.socket.send(.init(kind: .eof, id: peer.id))
        let reply = try await peer.socket.receiveAsync(for: peer.id)
        XCTAssertEqual(reply.kind, .finished)
        XCTAssertTrue(coordinator.activeEditor.isDocumentEditable)
        XCTAssertEqual(coordinator.activeEditor.displayedText, "中😀尾")
    }

    func testClosingStreamingTabCancelsAnIdleClient() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let shell = try await activateShell(in: coordinator)
        let peer = try connection(in: shell)
        defer { peer.socket.interrupt() }
        try await requestOpen(peer, .init(stdin: true))
        try peer.socket.send(.init(kind: .chunk, id: peer.id, bytes: Data("begun".utf8)))
        try await eventually { coordinator.activeEditor.displayedText == "begun" }
        let tab = try XCTUnwrap(coordinator.editorLayout.focusedPane.activeTab)
        coordinator.closeCurrentTab()
        let reply = try await peer.socket.receiveAsync(for: peer.id)
        XCTAssertEqual(reply.kind, .failure)
        XCTAssertFalse(coordinator.editorLayout.referencedDocumentIDs.contains(tab.documentID))
    }

    func testDisablingShellFinishesAnActiveInputStream() async throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let shell = try await activateShell(in: coordinator)
        let peer = try connection(in: shell)
        defer { peer.socket.interrupt() }
        try await requestOpen(peer, .init(stdin: true))
        try peer.socket.send(.init(kind: .chunk, id: peer.id, bytes: Data("partial".utf8)))
        try await eventually { coordinator.activeEditor.displayedText == "partial" }

        coordinator.settings.setEnabled(false, for: .shell)
        let reply = try await peer.socket.receiveAsync(for: peer.id)
        XCTAssertEqual(reply.kind, .failure)
        XCTAssertEqual(reply.message, L10n.text("Shell Integration was disabled before standard input finished."))
        XCTAssertTrue(coordinator.activeEditor.isDocumentEditable)
        XCTAssertEqual(coordinator.activeEditor.displayedText, "partial")
        XCTAssertFalse(coordinator.modules.isActive(id: WorkspaceShellPlugin.pluginID))
    }

    func testChangingLanguagePreferencePreservesIMEComposition() throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let editor = coordinator.activeEditor
        editor.focus()
        let input = try XCTUnwrap(coordinator.window?.firstResponder as? NSTextView)
        input.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
                            replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(input.hasMarkedText())
        coordinator.settings.languageMode = .simplifiedChinese
        XCTAssertTrue(coordinator.activeEditor === editor)
        XCTAssertTrue(input.hasMarkedText())
        XCTAssertEqual(ModuleSettingsStore(defaults: defaults).languageMode, .simplifiedChinese)
        input.unmarkText()
    }

    func testInstallerProtectsExistingCommandsAndUpdatesMovedBundleLink() throws {
        let (coordinator, directory, defaults) = try fixture()
        defer { cleanup(coordinator, directory, defaults) }
        let link = directory.appendingPathComponent("lite")
        let helper = directory.appendingPathComponent("Lidelle.app/Contents/Helpers/lite")
        let previous = directory.appendingPathComponent("LiteEdit.app/Contents/Helpers/lite").path
        try "other command".write(to: link, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CLIInstaller.existing(at: link, pointingTo: helper))
        XCTAssertEqual(try String(contentsOf: link, encoding: .utf8), "other command")
        try FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: previous)
        XCTAssertEqual(try CLIInstaller.existing(at: link, pointingTo: helper), .relocated(previous))
        try CLIInstaller.replace(link, previous: previous, pointingTo: helper)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), helper.path)
        XCTAssertEqual(try CLIInstaller.existing(at: link, pointingTo: helper), .current)
    }

    private typealias Peer = (id: UUID, socket: CLISocket)

    private func activateShell(in coordinator: WindowCoordinator) async throws -> WorkspaceShellPlugin {
        let plugin = try await coordinator.modules.activate(id: WorkspaceShellPlugin.pluginID)
        return try XCTUnwrap(plugin as? WorkspaceShellPlugin)
    }

    private func connection(in shell: WorkspaceShellPlugin) throws -> Peer {
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.EIO) }
        let helper = CLISocket(adopting: fds[0])
        let app = CLISocket(adopting: fds[1])
        try helper.setTimeout(seconds: 5)
        try app.setTimeout(seconds: 5)
        let id = UUID()
        Task { await CLIHandoff.serve(app, id: id, in: shell) }
        return (id, helper)
    }

    private func requestOpen(_ peer: Peer, _ request: CLIRequest) async throws {
        let hello = try await peer.socket.receiveAsync(for: peer.id)
        XCTAssertEqual(hello.kind, .hello)
        try peer.socket.send(.init(kind: .request, id: peer.id, request: request))
        let acknowledgement = try await peer.socket.receiveAsync(for: peer.id)
        XCTAssertEqual(acknowledgement.kind, .accepted, acknowledgement.message ?? "")
    }

    private func eventually(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertTrue(condition(), "Timed out waiting for the expected preview or attachment", file: file, line: line)
    }

    private func fixture(confirmClose: WindowCoordinator.CloseConfirmation? = nil) throws -> (WindowCoordinator, URL, UserDefaults) {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: directory.lastPathComponent))
        let coordinator = WindowCoordinator(commands: CommandRegistry(present: L10n.command), defaults: defaults,
                                            confirmClose: confirmClose)
        coordinator.window?.setContentSize(NSSize(width: 1400, height: 800))
        coordinator.window?.contentView?.layoutSubtreeIfNeeded()
        return (coordinator, directory, defaults)
    }

    private func cleanup(_ coordinator: WindowCoordinator, _ directory: URL, _ defaults: UserDefaults) {
        coordinator.window?.close()
        coordinator.deactivateSidebarModules()
        defaults.removePersistentDomain(forName: directory.lastPathComponent)
        try? FileManager.default.removeItem(at: directory)
    }
}
