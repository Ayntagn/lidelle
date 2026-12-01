import AppKit
import LiteEditCore
import LiteEditPluginAPI

enum ExternalPluginLoader {
    static let defaultDirectory = URL.applicationSupportDirectory.appendingPathComponent("Lidelle/Plugins", isDirectory: true)

    struct Entry: Equatable {
        let directory: URL
        let manifest: ExternalPluginManifest

        @MainActor
        func descriptor(for window: WindowCoordinator) -> PluginDescriptor {
            let id = manifest.id
            let commandSpecs = Dictionary(uniqueKeysWithValues: manifest.commands.map { ($0.registryID(pluginID: id), $0) })
            let commands = manifest.commands.map { command in
                CommandDescriptor(id: command.registryID(pluginID: id), title: command.title,
                                  category: "Plugins", keywords: command.keywords ?? [])
            }
            let directory = self.directory
            return PluginDescriptor(id: id, title: manifest.title, version: manifest.version, summary: manifest.summary ?? "",
                                    kind: .external(directory), requires: manifest.requires ?? [],
                                    supportsIdleUnload: manifest.supportsIdleUnload ?? true,
                                    menuCommands: commands, enabledByDefault: manifest.enabledByDefault ?? true,
                                    commandAvailability: { [weak window] command in
                guard let window, let spec = commandSpecs[command] else { return false }
                return ExternalCommandPlugin.canRun(spec, in: window)
            }, commandDispatch: { [weak window] command in
                guard let window, let spec = commandSpecs[command],
                      let capture = ExternalCommandPlugin.Context(spec, in: window) else { return }
                window.requestPlugin(id: id) { [weak window] in
                    guard let window, window.externalPlugins[id] == self,
                          let plugin = window.modules.activePlugin(id: id) as? ExternalCommandPlugin else { return }
                    plugin.run(spec, context: capture)
                }
            }) { [weak window] in
                ExternalCommandPlugin(id: id, directory: directory, window: window)
            }
        }
    }

    static func discover(in directory: URL, report: (String) -> Void) -> [String: Entry] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [:] }
        let root = directory.resolvingSymlinksInPath()
        let folders: [URL]
        do {
            folders = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)
        } catch {
            report(error.localizedDescription)
            return [:]
        }

        var plugins: [String: Entry] = [:]
        var duplicates: Set<String> = []
        for folder in folders {
            let resolved = folder.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(root.path + "/"),
                  (try? resolved.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  fm.fileExists(atPath: resolved.appendingPathComponent("plugin.json").path) else { continue }
            do {
                let manifest = try ExternalPluginManifest.load(from: resolved)
                if duplicates.contains(manifest.id) || plugins.removeValue(forKey: manifest.id) != nil {
                    duplicates.insert(manifest.id)
                    throw ExternalPluginManifest.ValidationError.pluginID(manifest.id)
                }
                plugins[manifest.id] = Entry(directory: resolved, manifest: manifest)
            } catch {
                report("\(folder.lastPathComponent) — \(error.localizedDescription)")
            }
        }
        return plugins
    }
}

extension CommandID {
    static let unloadIdlePlugins = CommandID("plugins.unloadIdle")
    static let reloadExternalPlugins = CommandID("plugins.reloadExternal")
    static let openPluginsFolder = CommandID("plugins.openFolder")
}

extension WindowCoordinator {
    func installPluginManagementCommands() {
        let actions: [(CommandID, String, (WindowCoordinator) -> Void)] = [
            (.unloadIdlePlugins, "Unload Idle Plugins", { $0.unloadIdlePlugins() }),
            (.reloadExternalPlugins, "Reload External Plugins", { $0.reloadExternalPlugins() }),
            (.openPluginsFolder, "Open Plugins Folder…", { $0.openPluginsFolder() }),
        ]
        for (id, title, perform) in actions {
            commands.register(.init(id: id, title: title, category: "Plugins")) { [weak self] in
                if let self, !self.isClosing { perform(self) }
            }
        }
    }

    func reloadExternalPlugins(reportIssues: Bool = true) {
        guard !isClosing else { return }
        var issues: [String] = []
        let discovered = ExternalPluginLoader.discover(in: externalPluginDirectory) { if reportIssues { issues.append($0) } }
        guard discovered != externalPlugins || !issues.isEmpty else { return }

        for (id, existing) in externalPlugins where discovered[id] != existing {
            modules.unregister(id: id)
            for command in existing.manifest.commands { commands.unregisterFallback(command.registryID(pluginID: id)) }
            externalPlugins[id] = nil
        }

        for id in discovered.keys.sorted() where externalPlugins[id] == nil {
            guard let entry = discovered[id] else { continue }
            let descriptor = entry.descriptor(for: self)
            guard commands.descriptor(for: CommandID(id)) == nil,
                  descriptor.menuCommands.allSatisfy({ commands.descriptor(for: $0.id) == nil }),
                  installPlugin(descriptor) else {
                if reportIssues { issues.append(ExternalPluginManifest.ValidationError.pluginID(id).localizedDescription) }
                continue
            }
            externalPlugins[id] = entry
        }

        if !issues.isEmpty { showExternalPluginOutput(issues.joined(separator: "\n")) }
        settingsWindow?.refreshPlugins()
        refreshCommands()
    }

    private func openPluginsFolder() {
        do {
            try FileManager.default.createDirectory(at: externalPluginDirectory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(externalPluginDirectory)
        } catch {
            showExternalPluginOutput(error.localizedDescription)
        }
    }

    func showExternalPluginOutput(_ message: String) {
        logActivity(message)
        setDrawerVisible(true)
        drawerVC?.showOutput()
    }
}
