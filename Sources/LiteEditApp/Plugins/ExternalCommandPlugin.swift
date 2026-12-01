import AppKit
import LiteEditCore
import LiteEditEditor
import LiteEditPluginAPI
import LiteEditWorkspaceUI

@MainActor
final class ExternalCommandPlugin: EditorPlugin {
    typealias Command = ExternalPluginManifest.Command

    struct Context: Sendable {
        let revision: PluginDocumentRevision?
        let range: NSRange
        let file: URL?
        let workspace: URL?
        let language: DocumentLanguage?
        let line: Int
        let column: Int
        let stdin: String

        @MainActor
        init?(_ command: Command, in window: WindowCoordinator) {
            guard ExternalCommandPlugin.canRun(command, in: window) else { return nil }
            let editor = window.activeEditor
            let document = window.documents.activeDocument
            let selection = editor.selectedUTF16Range
            let content = (document?.content ?? "") as NSString
            let position = ExternalCommandPlugin.hasTextContext(in: window) ? editor.navigationPosition : (line: 1, column: 1)
            if command.inputMode == .selection || command.outputMode == .replaceSelection {
                guard selection.location <= content.length, selection.length <= content.length - selection.location else {
                    return nil
                }
            }

            revision = document.map(PluginDocumentRevision.init)
            range = command.outputMode == .replaceDocument ? NSRange(location: 0, length: content.length) : selection
            file = document?.fileURL
            workspace = window.workspace.rootURL
            language = document?.language
            line = position.line
            column = position.column
            switch command.inputMode {
            case .none: stdin = ""
            case .selection: stdin = content.substring(with: selection)
            case .document: stdin = document?.content ?? ""
            }
        }
    }

    let id: String
    private let directory: URL
    private weak var window: WindowCoordinator?
    private weak var host: (any PluginHost)?
    private var jobs: [UUID: Task<Void, Never>] = [:]

    init(id: String, directory: URL, window: WindowCoordinator?) {
        self.id = id
        self.directory = directory
        self.window = window
    }

    static func canRun(_ command: Command, in window: WindowCoordinator) -> Bool {
        if let languages = command.languages, !languages.isEmpty {
            guard let language = window.documents.activeDocument?.language, languages.contains(language.rawValue) else { return false }
        }
        if command.inputMode != .none || command.outputMode.editsDocument {
            guard hasTextContext(in: window) else { return false }
        }
        if command.outputMode.editsDocument, !window.activeEditor.acceptsEditorCommands { return false }
        if command.inputMode == .selection || command.outputMode == .replaceSelection {
            return window.activeEditor.selectedUTF16Range.length > 0
        }
        return true
    }

    private static func hasTextContext(in window: WindowCoordinator) -> Bool {
        guard !window.showingDiff, !window.showsMediaPreview, let document = window.documents.activeDocument else { return false }
        return document.isContentLoaded && !document.isAssetPlaceholder && !document.isStreaming &&
            window.activeEditor.presentedDocumentID == document.id
    }

    func activate(in host: any PluginHost) async throws {
        self.host = host
        host.onTeardown { [weak self] in
            guard let self else { return }
            for job in self.jobs.values { job.cancel() }
        }
    }

    func deactivate() async {
        host = nil
        let running = jobs.values
        for job in running { job.cancel() }
        for job in running { await job.value }
    }

    func run(_ command: Command, context: Context) {
        guard host?.isValid == true else { return }
        let job = UUID()
        jobs[job] = Task { [weak self] in
            guard let self else { return }
            defer { self.jobs[job] = nil }
            do {
                let output = try await Self.execute(command, context: context, directory: self.directory)
                guard !Task.isCancelled, self.host?.isValid == true, let window = self.window, !window.isClosing else { return }
                await self.deliver(output, for: command, context: context, in: window)
            } catch {
                guard !Task.isCancelled, self.host?.isValid == true else { return }
                let message: String
                switch error {
                case CommandProcess.Limit.timedOut: message = L10n.text("The plugin command exceeded its time limit.")
                case CommandProcess.Limit.output: message = L10n.text("The plugin command exceeded its 4 MiB output limit.")
                default: message = error.localizedDescription
                }
                self.window?.showExternalPluginOutput("\(command.title) — \(message)")
            }
        }
    }

    nonisolated private static func execute(_ command: Command, context: Context, directory: URL) async throws -> CommandProcess.Output {
        let fm = FileManager.default
        let candidate = try command.localExecutable(in: directory)
        var environment = ProcessInfo.processInfo.environment
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
            + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/local/go/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        environment["PATH"] = path.joined(separator: ":")
        environment["LIDELLE_FILE"] = context.file?.path ?? ""
        environment["LIDELLE_WORKSPACE"] = context.workspace?.path ?? ""
        environment["LIDELLE_LANGUAGE"] = context.language?.rawValue ?? ""
        environment["LIDELLE_LINE"] = String(context.line)
        environment["LIDELLE_COLUMN"] = String(context.column)
        environment["LIDELLE_PLUGIN_DIR"] = directory.path

        func isExecutable(_ url: URL) -> Bool {
            fm.isExecutableFile(atPath: url.path) && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }

        let executable: URL
        if isExecutable(candidate) {
            executable = candidate
        } else if !command.executable.contains("/"), !fm.fileExists(atPath: candidate.path),
                  let resolved = path.lazy.map({ URL(fileURLWithPath: $0, isDirectory: true)
                      .appendingPathComponent(command.executable).resolvingSymlinksInPath() }).first(where: isExecutable) {
            executable = resolved
        } else {
            throw ExternalPluginManifest.ValidationError.executable(command.executable)
        }

        return try await CommandProcess.run(executable: executable, arguments: command.arguments ?? [],
                                            directory: context.workspace ?? context.file?.deletingLastPathComponent() ?? directory,
                                            environment: environment, input: context.stdin, timeout: command.timeout,
                                            outputLimit: 4 * 1024 * 1024)
    }

    private func deliver(_ result: CommandProcess.Output, for command: Command,
                         context: Context, in window: WindowCoordinator) async {
        let stdout = String(decoding: result.stdout, as: UTF8.self)
        let stderr = String(decoding: result.stderr, as: UTF8.self)
        let status = result.status == 0 ? nil : L10n.format("Exited with status %ld.", Int(result.status))
        let details = [status, stderr.isEmpty ? nil : L10n.format("Standard error\n%@", stderr)].compactMap { $0 }

        func showOutput() {
            let output = stdout.isEmpty ? [] : [L10n.format("Standard output\n%@", stdout)]
            window.showExternalPluginOutput(([command.title] + output + details).joined(separator: "\n"))
        }

        switch command.outputMode {
        case .drawer:
            showOutput()
        case .review:
            if window.canShowReviewWindow,
               let review = try? await window.modules.activate(id: ModuleID.reviewWindow.rawValue) as? any ReviewWindowPlugin,
               window.canShowReviewWindow, !Task.isCancelled, host?.isValid == true {
                if !details.isEmpty { window.logActivity(([command.title] + details).joined(separator: "\n")) }
                review.show(.text(title: command.title, contents: stdout), from: nil)
            } else if !Task.isCancelled, host?.isValid == true {
                showOutput()
            }
        case .replaceSelection, .replaceDocument:
            guard result.status == 0 else { showOutput(); return }
            guard String(data: result.stdout, encoding: .utf8) != nil else {
                window.showExternalPluginOutput(L10n.text("The plugin command returned invalid UTF-8."))
                return
            }
            guard let target = context.revision,
                  window.documents.activeDocument.map(PluginDocumentRevision.init) == target,
                  window.documents.hasUncommittedInput?(target.documentID) != true,
                  window.activeEditor.applyTextEdits([EditorTextEdit(range: context.range, newText: stdout)],
                                                     to: target.documentID, revision: target.revision,
                                                     actionName: command.title) else {
                window.showExternalPluginOutput(L10n.text("Plugin edits discarded because the document changed."))
                return
            }
            if !details.isEmpty { window.showExternalPluginOutput(([command.title] + details).joined(separator: "\n")) }
        }
    }
}
