import LiteEditPluginSourceControl
import LiteEditPluginAPI
import LiteEditWorkspaceUI
import AppKit
import LiteEditCore
import LiteEditGit
import XCTest

@MainActor
final class N7GitWorkflowTests: XCTestCase {
    func testFloatingBranchPickerFiltersAndSwitchesOrCreatesOnReturn() async throws {
        try await withRepository { root, repository in
            try await repository.createBranch(name: "feature/checkout")
            try self.write("feature\n", at: root)
            try await repository.stageAll()
            try await repository.commit(message: "Feature")
            try await repository.checkout(branch: "main")
            let fixture = try self.makeContext(at: root)
            let window = self.makeWindow()
            defer { window.close() }
            var panel: QuickOpenPanel?
            let module = SourceControlModule(presentDiff: { _, _ in }, dismissDiff: { _ in },
                                             presentBranchPicker: { source in
                let picker = QuickOpenPanel(relativeTo: window, source: source)
                panel = picker
                picker.present(in: window)
            })
            try await module.activate(context: fixture)
            defer {
                panel?.dismiss()
                module.deactivate()
            }

            module.runWhenReady(.gitSwitchBranch)
            try await self.waitUntil { panel?.isVisible == true }
            let firstPicker = try XCTUnwrap(panel)
            XCTAssertEqual(firstPicker.resultTitles.first, "main")
            try self.search("fch", in: firstPicker)
            XCTAssertEqual(firstPicker.resultTitles.first, "feature/checkout")
            try self.pressReturn(in: firstPicker)
            try await self.waitUntil { fixture.documents.activeDocument?.content == "feature\n" }
            let checkedOut = try await repository.status()
            XCTAssertEqual(checkedOut.branch.head, "feature/checkout")

            // Wait for the mutation's UI state to settle before reopening its picker.
            let sidebar = try self.sidebar(in: fixture)
            try await self.waitUntil {
                self.descendants(of: sidebar.view).compactMap { $0 as? NSButton }
                    .contains { $0.title == "feature/checkout" && $0.isEnabled }
            }
            module.runWhenReady(.gitSwitchBranch)
            try await self.waitUntil { panel?.isVisible == true }
            let secondPicker = try XCTUnwrap(panel)
            try self.search("review/new-branch", in: secondPicker)
            XCTAssertEqual(secondPicker.resultTitles, [L10n.format("Create branch '%@'", "review/new-branch")])
            try self.pressReturn(in: secondPicker)
            try await self.waitUntil {
                self.descendants(of: sidebar.view).compactMap { $0 as? NSButton }
                    .contains { $0.title == "review/new-branch" }
            }
            let created = try await repository.status()
            XCTAssertEqual(created.branch.head, "review/new-branch")
            XCTAssertEqual(fixture.documents.activeDocument?.content, "feature\n")
        }
    }

    func testStashSidebarPreviewsPopsAndConfirmsDropWithBufferRefresh() async throws {
        try await withRepository { root, repository in
            try self.write("to drop\n", at: root)
            try await repository.createStash(message: "Drop candidate", includeUntracked: false)
            try self.write("to pop\n", at: root)
            try await repository.createStash(message: "Pop candidate", includeUntracked: false)
            let fixture = try self.makeContext(at: root)
            let window = self.makeWindow()
            defer { window.close() }
            var diff: DiffViewerViewController?
            var diffTitle: String?
            var worktreeChanges = 0
            fixture.events.subscribe { event in
                if event == .repositoryWorktreeChanged { worktreeChanges += 1 }
            }
            let module = SourceControlModule(presentDiff: { title, viewer in diffTitle = title; diff = viewer },
                                             dismissDiff: { _ in diff = nil })
            try await module.activate(context: fixture)
            defer { module.deactivate() }
            let sidebar = try self.sidebar(in: fixture)
            window.contentViewController = sidebar
            window.contentView?.layoutSubtreeIfNeeded()
            module.runWhenReady(.gitViewStashes)
            let table = try XCTUnwrap(self.descendants(of: sidebar.view).compactMap { $0 as? NSTableView }.first)
            try await self.waitUntil { table.numberOfRows == 3 }
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            _ = table.sendAction(table.action, to: table.target)
            try await self.waitUntil { diff?.changedFilePaths == ["tracked.txt"] }
            XCTAssertEqual(diffTitle, L10n.format("%@ · %@", "stash@{0}", "Pop candidate"))

            let pop = try self.button(L10n.text("Pop Stash"), in: table, row: 1)
            pop.performClick(nil)
            try await self.waitUntil { worktreeChanges == 1 && table.numberOfRows == 4 }
            XCTAssertEqual(fixture.documents.activeDocument?.content, "to pop\n")
            let remaining = try await repository.listStashes()
            XCTAssertEqual(remaining.map(\.message), ["Drop candidate"])

            var confirmation: ((Bool) -> Void)?
            sidebar.confirmDropStash = { entry, _, completion in
                XCTAssertEqual(entry.message, "Drop candidate")
                confirmation = completion
            }
            // A changed-file group and its row precede the Stashes section.
            let drop = try self.button(L10n.text("Drop Stash"), in: table, row: 3)
            drop.performClick(nil)
            let cancel = try XCTUnwrap(confirmation)
            cancel(false)
            let stashesAfterCancel = try await repository.listStashes()
            XCTAssertEqual(stashesAfterCancel.count, 1)
            confirmation = nil
            drop.performClick(nil)
            let accept = try XCTUnwrap(confirmation)
            accept(true)
            try await self.waitUntil { table.numberOfRows == 3 }
            let stashesAfterDrop = try await repository.listStashes()
            XCTAssertTrue(stashesAfterDrop.isEmpty)
            XCTAssertEqual(fixture.documents.activeDocument?.content, "to pop\n")

            // The command must use the newest entry even if the sidebar has
            // not received a refresh for a stash created outside the app.
            try await repository.createStash(message: "Created externally", includeUntracked: false)
            module.runWhenReady(.gitPopLatestStash)
            try await self.waitUntil { worktreeChanges == 2 && table.numberOfRows == 3 }
            let stashesAfterPopLatest = try await repository.listStashes()
            XCTAssertTrue(stashesAfterPopLatest.isEmpty)
            XCTAssertEqual(fixture.documents.activeDocument?.content, "to pop\n")
        }
    }

    private func withRepository(_ test: (URL, GitRepository) async throws -> Void) async throws {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("LiteEditQuickGit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let runner = GitCommandRunner(environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"])
        _ = try await runner.run(["init", "-b", "main"], cwd: root)
        _ = try await runner.run(["config", "user.name", "LiteEdit Test"], cwd: root)
        _ = try await runner.run(["config", "user.email", "liteedit@example.com"], cwd: root)
        let found = try await GitRepository.discover(at: root, runner: runner)
        let repository = try XCTUnwrap(found)
        try write("baseline\n", at: root)
        try await repository.stageAll()
        try await repository.commit(message: "Baseline")
        try await test(root, repository)
    }

    private func write(_ text: String, at root: URL) throws {
        try Data(text.utf8).write(to: root.appendingPathComponent("tracked.txt"))
    }

    private func makeContext(at root: URL) throws -> ModuleContext {
        let events = EventBus()
        let documents = DocumentStore(events: events)
        let workspace = WorkspaceService(events: events)
        workspace.openFolder(root)
        try documents.openFile(url: root.appendingPathComponent("tracked.txt"), inNewTab: true)
        return ModuleContext(workspace: workspace, documents: documents, commands: CommandRegistry(),
                             panels: PanelRegistry(), events: events)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        return window
    }

    private func sidebar(in context: ModuleContext) throws -> SourceControlViewController {
        try XCTUnwrap(context.panels.descriptors.first?.makeView() as? SourceControlViewController)
    }

    private func searchField(in panel: QuickOpenPanel) throws -> NSTextField {
        let content = try XCTUnwrap(panel.contentView)
        return try XCTUnwrap(descendants(of: content).compactMap { $0 as? NSTextField }.first {
            $0.placeholderString == L10n.text("Search branches…")
        })
    }

    private func search(_ query: String, in panel: QuickOpenPanel) throws {
        let field = try searchField(in: panel)
        field.stringValue = query
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    private func pressReturn(in panel: QuickOpenPanel) throws {
        XCTAssertTrue(panel.control(try searchField(in: panel), textView: NSTextView(),
                                    doCommandBy: #selector(NSResponder.insertNewline(_:))))
    }

    private func button(_ title: String, in table: NSTableView, row: Int) throws -> NSButton {
        let cell = try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: true))
        return try XCTUnwrap(descendants(of: cell).compactMap { $0 as? NSButton }.first { $0.toolTip == title })
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while clock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure.timedOutWaitingForUI
    }

    private enum Failure: Error { case timedOutWaitingForUI }
}
