import AppKit
import LiteEditCore
@testable import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI
@testable import LiteEditApp
import XCTest

@MainActor
final class ExternalPluginTests: XCTestCase {
    private let pluginID = "com.example.tools"

    func testManifestVersionDuplicateIDsAndEscapingExecutables() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try writePlugin(at: root, commands: [command("sort", executable: "scripts/sort.sh", timeout: 80)])
        let manifest = try ExternalPluginManifest.load(from: folder)
        XCTAssertEqual(manifest.id, pluginID)
        XCTAssertEqual(manifest.commands.first?.timeout, 60)
        XCTAssertEqual(manifest.commands.first?.registryID(pluginID: pluginID), CommandID("ext.com.example.tools.sort"))

        try writeManifest(in: folder, schema: 2, commands: [command("sort")])
        XCTAssertThrowsError(try ExternalPluginManifest.load(from: folder))
        try writeManifest(in: folder, commands: [command("one"), command("one")])
        XCTAssertThrowsError(try ExternalPluginManifest.load(from: folder))
        try writeManifest(in: folder, commands: [command("sort", executable: "../sort.sh")])
        XCTAssertThrowsError(try ExternalPluginManifest.load(from: folder))

        let link = folder.appendingPathComponent("outside")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/usr/bin/sort"))
        try writeManifest(in: folder, commands: [command("sort", executable: "./outside")])
        XCTAssertThrowsError(try ExternalPluginManifest.load(from: folder))

        try writeManifest(in: folder, id: ModuleID.explorer.rawValue, commands: [command("sort")])
        XCTAssertThrowsError(try ExternalPluginManifest.load(from: folder))
    }

    func testDiscoveryStaysColdAndReloadDiffsCommands() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try writePlugin(at: root, commands: [command("first", executable: "./mark.sh")])
        try script("touch executed\n", name: "mark.sh", in: folder)
        let marker = folder.appendingPathComponent("executed")
        let (window, defaults, suite) = try makeWindow(plugins: root)
        defer {
            window.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }

        let first = commandID("first")
        XCTAssertEqual(window.modules.snapshot(for: pluginID)?.state, .cold)
        XCTAssertNotNil(window.commands.descriptor(for: first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertTrue(window.commands.execute(first))
        try await eventually { FileManager.default.fileExists(atPath: marker.path) }
        let active = try XCTUnwrap(window.modules.activePlugin(id: pluginID))
        window.reloadExternalPlugins()
        XCTAssertTrue(window.modules.activePlugin(id: pluginID) === active)

        try writeManifest(in: folder, commands: [command("second", title: "Second")])
        window.reloadExternalPlugins()
        XCTAssertNil(window.commands.descriptor(for: first))
        XCTAssertEqual(window.commands.descriptor(for: commandID("second"))?.title, "Second")
        XCTAssertEqual(window.modules.snapshot(for: pluginID)?.state, .cold)

        let duplicate = root.appendingPathComponent("duplicate")
        try FileManager.default.createDirectory(at: duplicate, withIntermediateDirectories: false)
        try writeManifest(in: duplicate, commands: [command("duplicate")])
        window.reloadExternalPlugins()
        XCTAssertNil(window.modules.snapshot(for: pluginID))
        XCTAssertNil(window.commands.descriptor(for: commandID("second")))
        XCTAssertNil(window.commands.descriptor(for: commandID("duplicate")))

        try FileManager.default.removeItem(at: duplicate)
        window.reloadExternalPlugins()
        XCTAssertNotNil(window.commands.descriptor(for: commandID("second")))
        try FileManager.default.removeItem(at: folder)
        window.reloadExternalPlugins()
        XCTAssertNil(window.modules.snapshot(for: pluginID))
        XCTAssertNil(window.commands.descriptor(for: commandID("second")))
    }

    func testSelectionReplacementIsUndoableAndDiscardsStaleResult() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try writePlugin(at: root, commands: [
            command("sort", executable: "./sort.sh", input: "selection", output: "replaceSelection"),
            command("slow", executable: "./slow.sh", input: "selection", output: "replaceSelection"),
        ])
        try script("exec /usr/bin/sort\n", name: "sort.sh", in: folder)
        try script("touch started\nwhile [ ! -f proceed ]; do /bin/sleep 0.02; done\nprintf 'stale text'\n",
                   name: "slow.sh", in: folder)
        let (window, defaults, suite) = try makeWindow(plugins: root)
        defer {
            window.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }

        let editor = window.activeEditor
        let initial = "header\nb\na\nfooter"
        editor.textView.insertText(initial, replacementRange: NSRange(location: 0, length: 0))
        editor.selectUTF16Range(NSRange(location: 7, length: 4))
        XCTAssertTrue(window.commands.execute(commandID("sort")))
        try await eventually { window.documents.activeDocument?.content == "header\na\nb\nfooter" }
        let undo = try XCTUnwrap(editor.textView.undoManager)
        undo.undo()
        XCTAssertEqual(window.documents.activeDocument?.content, initial)

        editor.selectUTF16Range(NSRange(location: 7, length: 4))
        XCTAssertTrue(window.commands.execute(commandID("slow")))
        try await eventually { FileManager.default.fileExists(atPath: folder.appendingPathComponent("started").path) }
        editor.textView.insertText("changed ", replacementRange: NSRange(location: 7, length: 0))
        let updated = window.documents.activeDocument?.content
        try Data().write(to: folder.appendingPathComponent("proceed"))
        try await eventually {
            window.drawerActivityMessages.contains(L10n.text("Plugin edits discarded because the document changed."))
        }
        XCTAssertEqual(window.documents.activeDocument?.content, updated)
    }

    func testDocumentInputAndContextAreCapturedAtInvocation() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var spec = command("context", executable: "./context.sh", input: "document", output: "replaceDocument")
        spec["languages"] = ["go"]
        let folder = try writePlugin(at: root, commands: [spec])
        try script(#"""
            printf '%s\n' "$LIDELLE_FILE" "$LIDELLE_WORKSPACE" "$LIDELLE_LANGUAGE" "$LIDELLE_LINE" "$LIDELLE_COLUMN" "$LIDELLE_PLUGIN_DIR" "$PWD"
            /bin/cat
            """#, name: "context.sh", in: folder)
        let workspace = root.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        let file = workspace.appendingPathComponent("main.go")
        let initial = "package main\n// demo\n"
        try initial.write(to: file, atomically: true, encoding: .utf8)
        let (window, defaults, suite) = try makeWindow(plugins: root)
        defer {
            window.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertFalse(window.commands.isEnabled(commandID("context")))
        window.openFolderDirect(workspace)
        window.openFile(file)
        window.activeEditor.selectUTF16Range(NSRange(location: 15, length: 0))
        let openedWorkspace = try XCTUnwrap(window.workspace.rootURL)
        let environment = [
            try XCTUnwrap(window.documents.activeDocument?.fileURL?.path), openedWorkspace.path, "go", "2", "3",
            folder.resolvingSymlinksInPath().path,
        ]
        XCTAssertTrue(window.commands.execute(commandID("context")))
        try await eventually { window.documents.activeDocument?.content != initial }
        let result = try XCTUnwrap(window.documents.activeDocument?.content)
        let lines = result.split(separator: "\n", maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
        guard lines.count == 8 else { return XCTFail("Expected the environment, working directory, and document") }
        XCTAssertEqual(Array(lines.prefix(6)), environment)
        XCTAssertEqual(URL(fileURLWithPath: lines[6]).resolvingSymlinksInPath().path, openedWorkspace.resolvingSymlinksInPath().path)
        XCTAssertEqual(lines[7], initial)
        window.activeEditor.textView.undoManager?.undo()
        XCTAssertEqual(window.documents.activeDocument?.content, initial)
    }

    func testOutputCapAndUnloadCancelTheProcess() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try writePlugin(at: root, commands: [
            command("overflow", executable: "/bin/dd", arguments: ["if=/dev/zero", "bs=1048576", "count=5"]),
            command("wait", executable: "./wait.sh"),
        ])
        try script("echo $$ > pid\nexec /bin/sleep 30\n", name: "wait.sh", in: folder)
        let (window, defaults, suite) = try makeWindow(plugins: root)
        defer {
            window.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(window.commands.execute(commandID("overflow")))
        try await eventually {
            let limit = L10n.text("The plugin command exceeded its 4 MiB output limit.")
            return window.drawerActivityMessages.contains { $0.contains(limit) }
        }
        XCTAssertTrue(window.commands.execute(commandID("wait")))
        let pidFile = folder.appendingPathComponent("pid")
        var pid: pid_t?
        try await eventually {
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            return pid != nil
        }
        let process = try XCTUnwrap(pid)
        XCTAssertEqual(kill(process, 0), 0)
        XCTAssertEqual(window.unloadIdlePlugins(), [pluginID])
        try await eventually { kill(process, 0) == -1 && errno == ESRCH }
        XCTAssertEqual(window.modules.snapshot(for: pluginID)?.state, .cold)
    }

    func testDrawerReviewAndTimeout() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try writePlugin(at: root, commands: [
            command("drawer", executable: "echo", arguments: ["drawer text"]),
            command("review", executable: "./review.sh", output: "review"),
            command("timeout", executable: "./timeout.sh", timeout: 1),
        ])
        try script("printf 'review text'\nprintf 'review stderr' >&2\nexit 2\n", name: "review.sh", in: folder)
        try script("sleep 5 &\nexit 0\n", name: "timeout.sh", in: folder)
        let (window, defaults, suite) = try makeWindow(plugins: root)
        defer {
            window.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        XCTAssertTrue(window.commands.execute(commandID("drawer")))
        try await eventually { window.isDrawerVisible && window.drawerActivityMessages.contains { $0.contains("drawer text") } }
        XCTAssertTrue(window.commands.execute(commandID("review")))
        try await eventually {
            NSApp.windows.contains { window.reviewWindow?.editor(in: $0)?.displayedText == "review text" }
        }
        XCTAssertTrue(window.drawerActivityMessages.contains { $0.contains("review stderr") })
        window.handleMemoryPressure(critical: true)
        XCTAssertTrue(window.modules.isActive(id: ModuleID.reviewWindow.rawValue))
        window.settings.setEnabled(false, for: .reviewWindow)
        XCTAssertTrue(window.commands.execute(commandID("review")))
        try await eventually { window.drawerActivityMessages.contains { $0.contains("review text") } }

        let started = ContinuousClock.now
        XCTAssertTrue(window.commands.execute(commandID("timeout")))
        try await eventually {
            window.drawerActivityMessages.contains { $0.contains(L10n.text("The plugin command exceeded its time limit.")) }
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))
    }

    func testSettingsDisplaysBuiltInsAndTracksExternalActivationAndEnablement() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writePlugin(at: root, commands: [command("toggle")])
        let (window, defaults, suite) = try makeWindow(plugins: root)
        defer {
            window.settingsWindow?.close()
            window.window?.close()
            defaults.removePersistentDomain(forName: suite)
        }
        window.showSettings()
        let content = try XCTUnwrap(window.settingsWindow?.window?.contentView)
        func controls<T: NSView>(_ type: T.Type, _ view: NSView) -> [T] {
            (view as? T).map { [$0] } ?? view.subviews.flatMap { controls(type, $0) }
        }
        XCTAssertTrue(controls(NSButton.self, content).contains { $0.title == L10n.text("Explorer") && $0.state == .on })
        let toggle = try XCTUnwrap(controls(NSButton.self, content).first { $0.title == "Example Tools" })
        let row = try XCTUnwrap(toggle.superview)
        let status = try XCTUnwrap(controls(NSTextField.self, row).first { $0.stringValue == L10n.text("Cold") })
        XCTAssertTrue(controls(NSTextField.self, content).contains { $0.stringValue == "Example summary." })
        _ = try await window.modules.activate(id: pluginID)
        guard case let .active(milliseconds)? = window.modules.snapshot(for: pluginID)?.state else {
            return XCTFail("Expected an active external plugin")
        }
        XCTAssertEqual(status.stringValue, L10n.format("Active (%.1f ms)", milliseconds))
        let unload = try XCTUnwrap(controls(NSButton.self, content).first { $0.title == L10n.text("Unload Idle") })
        unload.performClick(nil)
        XCTAssertEqual(status.stringValue, L10n.text("Cold"))

        toggle.performClick(nil)
        XCTAssertEqual(status.stringValue, L10n.text("Disabled"))
        XCTAssertEqual(defaults.object(forKey: "LiteEdit.Plugin.External.\(pluginID)") as? Bool, false)
        XCTAssertFalse(window.commands.isEnabled(commandID("toggle")))
    }

    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func makeWindow(plugins: URL) throws -> (WindowCoordinator, UserDefaults, String) {
        _ = NSApplication.shared
        let suite = "ExternalPluginTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        return (WindowCoordinator(commands: CommandRegistry(), defaults: defaults, externalPluginDirectory: plugins), defaults, suite)
    }

    @discardableResult
    private func writePlugin(at root: URL, commands: [[String: Any]]) throws -> URL {
        let dir = root.appendingPathComponent("plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        try writeManifest(in: dir, commands: commands)
        return dir
    }

    private func writeManifest(in dir: URL, id: String? = nil, schema: Int = 1, commands: [[String: Any]]) throws {
        let json: [String: Any] = ["schemaVersion": schema, "id": id ?? pluginID, "title": "Example Tools",
                                   "version": "1.2.0", "summary": "Example summary.", "commands": commands]
        try JSONSerialization.data(withJSONObject: json).write(to: dir.appendingPathComponent("plugin.json"), options: .atomic)
    }

    private func command(_ id: String, title: String? = nil, executable: String = "/usr/bin/true",
                         arguments: [String] = [], input: String = "none", output: String = "drawer",
                         timeout: Int = 10) -> [String: Any] {
        ["id": id, "title": title ?? id, "executable": executable, "arguments": arguments, "input": input,
         "output": output, "timeoutSeconds": timeout]
    }

    private func commandID(_ id: String) -> CommandID { CommandID("ext.\(pluginID).\(id)") }

    private func script(_ body: String, name: String, in folder: URL) throws {
        let url = folder.appendingPathComponent(name)
        try ("#!/bin/sh\nset -eu\n" + body).write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private func eventually(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while !condition() {
            guard ContinuousClock.now < deadline else { return XCTFail("Condition did not become true", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
