import StatusBarKit
import SwiftUI

// MARK: - DevPluginInfo

private struct DevPluginInfo: Identifiable {
    let id: String
    let name: String
    let path: String
}

// MARK: - PluginsSection

struct PluginsSection: View {
    @State
    private var githubURL: String = ""
    @State
    private var isInstalling = false
    @State
    private var installError: String?
    @State
    private var installSuccess: String?
    @State
    private var needsRestart = false
    @State
    private var isCheckingUpdates = false
    @State
    private var availableUpdates: [GitHubPluginInstaller.UpdateInfo] = []
    @State
    private var isSyncing = false
    @State
    private var syncSummary: String?
    @State
    private var devPath: String = ""
    @State
    private var devPlugins: [DevPluginInfo] = []
    @State
    private var devError: String?

    var store: PluginStore = .shared
    var manager: PluginsManager = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SectionHeader(title: "Plugins") {}

            // Installed plugins
            GroupBox {
                if store.plugins.isEmpty {
                    Text("No plugins installed.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 12)
                } else {
                    VStack(spacing: 0) {
                        ForEach(store.plugins, id: \.id) { plugin in
                            pluginRow(plugin)
                            if plugin.id != store.plugins.last?.id {
                                Divider()
                            }
                        }
                    }
                }
            } label: {
                HStack {
                    Text("Installed")
                    Spacer()
                    Button(action: checkForUpdates) {
                        HStack(spacing: 4) {
                            if isCheckingUpdates {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Check for Updates")
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .disabled(isCheckingUpdates || store.plugins.isEmpty)

                    Button(action: syncManifest) {
                        HStack(spacing: 4) {
                            if isSyncing {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                            }
                            Text(manager.isDirty ? "Sync (unsynced)" : "Sync Plugins")
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .tint(manager.isDirty ? .orange : nil)
                    .disabled(isSyncing || isInstalling)
                }
            }

            if let syncSummary {
                Label(syncSummary, systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
            }

            // Add plugin
            GroupBox("Add Plugin") {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        TextField("GitHub URL (e.g. https://github.com/user/repo)", text: $githubURL)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isInstalling)

                        Button(action: installPlugin) {
                            if isInstalling {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Install")
                            }
                        }
                        .disabled(githubURL.isEmpty || isInstalling)
                    }

                    if let error = installError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.caption)
                    }

                    if let success = installSuccess {
                        Label(success, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                    }

                    Label(
                        "Plugins run with full app permissions. Only install from trusted sources.",
                        systemImage: "exclamationmark.shield"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            // Development (visible only in Dev Mode)
            if PreferencesModel.shared.devModeEnabled {
                developmentSection
            }

            // Restart prompt. The loader remembers waiting versions after this view is gone.
            if needsRestart || !DylibPluginLoader.shared.restartPendingIDs.isEmpty {
                restartPrompt
            }

            // Plugin load results
            let failedResults = DylibPluginLoader.shared.loadResults.filter { !$0.isSuccess }
            if !failedResults.isEmpty {
                loadErrorsSection(failedResults)
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private func pluginRow(_ plugin: InstalledPluginRecord) -> some View {
        let update = availableUpdates.first { $0.pluginID == plugin.id }

        HStack {
            pluginInfoColumn(plugin, update: update)

            Spacer()

            if let update {
                Button("Update") {
                    updatePlugin(update)
                }
                .controlSize(.small)
                .disabled(isInstalling)
            }

            Toggle("", isOn: Binding(
                get: { plugin.enabled },
                set: { newValue in
                    togglePlugin(plugin, enabled: newValue)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Button(role: .destructive) {
                uninstallPlugin(plugin)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
    }

    private func pluginInfoColumn(
        _ plugin: InstalledPluginRecord,
        update: GitHubPluginInstaller.UpdateInfo?
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(plugin.name)
                    .fontWeight(.medium)
                if plugin.isLocal {
                    Text("Local")
                        .font(.caption2)
                        .fontWeight(.semibold)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(.purple.opacity(0.15), in: Capsule())
                        .foregroundStyle(.purple)
                }
            }
            HStack(spacing: 8) {
                Text("v\(plugin.version)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let update {
                    Text("v\(update.latestVersion) available")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                if let url = plugin.githubURL, let link = URL(string: url) {
                    Link(destination: link) {
                        Text(url)
                            .font(.caption)
                            .foregroundStyle(.link)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
        }
    }

    private var developmentSection: some View {
        GroupBox("Development") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("Path to .statusplugin bundle", text: $devPath)
                        .textFieldStyle(.roundedBorder)

                    Button("Browse...") {
                        browseForPlugin()
                    }

                    Button("Load") {
                        loadDevPlugin()
                    }
                    .disabled(devPath.isEmpty)
                }

                if let devError {
                    Label(devError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption)
                }

                if !devPlugins.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(devPlugins, id: \.id) { plugin in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(plugin.name)
                                        .fontWeight(.medium)
                                    Text(plugin.path)
                                        .font(.caption)
                                        .foregroundStyle(.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer()
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Label(
                    "Load plugins directly from a build directory for development."
                        + " Use `make bundle` then point to the .statusplugin output.",
                    systemImage: "hammer"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
    }

    private var restartPrompt: some View {
        HStack {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(.orange)
            Text("Restart required for changes to take effect.")
                .font(.callout)
            Spacer()
            Button("Restart Now") {
                AppUpdateService.relaunchApp()
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }

    private func loadErrorsSection(_ failedResults: [PluginLoadResult]) -> some View {
        GroupBox("Load Errors") {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(failedResults, id: \.manifest.id) { result in
                    Label {
                        Text("\(result.manifest.name): \(result.error?.localizedDescription ?? "Unknown error")")
                            .font(.caption)
                    } icon: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

// MARK: - Actions

extension PluginsSection {
    private func checkForUpdates() {
        isCheckingUpdates = true
        availableUpdates = []

        Task {
            availableUpdates = await GitHubPluginInstaller.shared.checkForUpdates()
            isCheckingUpdates = false
        }
    }

    private func updatePlugin(_ update: GitHubPluginInstaller.UpdateInfo) {
        isInstalling = true
        installError = nil
        installSuccess = nil

        Task {
            do {
                guard let source = PluginsManifestEntry.source(fromGitHubURL: update.githubURL) else {
                    throw PluginsManagerError.unknownPlugin(update.pluginID)
                }
                // Pressing Update on a local plugin is the one way a download may replace it.
                let isLocal = store.record(forID: update.pluginID)?.isLocal == true
                let result = try await manager.add(
                    source: source, version: "latest", replacingLocal: isLocal ? update.pluginID : nil
                )
                availableUpdates.removeAll { $0.pluginID == update.pluginID }
                let record = result.record
                guard result.action != .skipped else {
                    installSuccess = "\(record.name) is already at v\(record.version)."
                    isInstalling = false
                    return
                }
                let activation = await manager.activate(record)
                if let message = activation.restartMessage(name: record.name, newVersion: record.version) {
                    needsRestart = true
                    installSuccess = message
                } else if let problem = failureMessage(activation, record: record) {
                    installError = "Update failed: \(problem)"
                } else if case .disabled = activation {
                    installSuccess = "\(record.name) updated to v\(record.version). It is turned off, so it was not loaded."
                } else {
                    installSuccess = "\(record.name) updated to v\(record.version)."
                }
            } catch PluginsManagerError.installDeclined {
                // The user said no in the confirmation dialog; nothing went wrong.
            } catch {
                installError = "Update failed: \(error.localizedDescription)"
            }
            isInstalling = false
        }
    }

    private func installPlugin() {
        guard !githubURL.isEmpty else {
            return
        }
        isInstalling = true
        installError = nil
        installSuccess = nil

        Task {
            do {
                let (owner, repo) = try GitHubPluginInstaller.shared.parseGitHubURL(githubURL)
                let source = "github:\(owner)/\(repo)"
                let result = try await manager.add(source: source, version: "latest")
                let record = result.record
                githubURL = ""

                guard result.action != .skipped else {
                    installSuccess = "\(record.name) v\(record.version) is already installed."
                    isInstalling = false
                    return
                }
                // Load it now; when an older version's code is in the process, it loads after a restart.
                let activation = await manager.activate(record)
                if let message = activation.restartMessage(name: record.name, newVersion: record.version) {
                    needsRestart = true
                    installSuccess = message
                } else if let problem = failureMessage(activation, record: record) {
                    installError = problem
                } else if case .disabled = activation {
                    installSuccess = "\(record.name) v\(record.version) installed. It is turned off, so it was not loaded."
                } else {
                    installSuccess = "\(record.name) v\(record.version) installed and loaded."
                }
            } catch PluginsManagerError.installDeclined {
                // The user said no in the confirmation dialog; nothing went wrong.
            } catch {
                installError = error.localizedDescription
            }
            isInstalling = false
        }
    }

    private func syncManifest() {
        isSyncing = true
        installError = nil
        installSuccess = nil
        syncSummary = nil

        Task {
            do {
                var result = try await manager.sync(frozen: false)

                // Load newly installed plugins so the bar shows them without a restart. One that
                // fails to load counts as failed, not as installed or updated; one that waits for
                // a restart still counts.
                for pluginID in result.installed + result.updated {
                    guard let record = store.record(forID: pluginID) else {
                        continue
                    }
                    let activation = await manager.activate(record)
                    if case .restartRequired = activation {
                        needsRestart = true
                    } else if let problem = failureMessage(activation, record: record) {
                        result.recordActivationFailure(pluginID: pluginID, message: problem)
                    }
                }

                if !result.uninstalled.isEmpty {
                    needsRestart = true
                }

                syncSummary = "\(result.summary)."
                let errors = result.errors.map { "\($0.source): \($0.message)" }
                if !errors.isEmpty {
                    installError = errors.joined(separator: "\n")
                }
            } catch {
                installError = "Sync failed: \(error.localizedDescription)"
            }
            isSyncing = false
        }
    }

    /// What went wrong when `record`'s new version is not running, naming the version the
    /// registry holds after an update was undone.
    private func failureMessage(_ activation: PluginActivation, record: InstalledPluginRecord) -> String? {
        activation.failureMessage(
            name: record.name, newVersion: record.version, previousVersion: store.record(forID: record.id)?.version
        )
    }

    /// Turning a plugin on or off waits for a sync or install in progress (the manager's queue),
    /// so it never loads, or keeps, an update whose files are not recorded yet.
    private func togglePlugin(_ plugin: InstalledPluginRecord, enabled: Bool) {
        let loader = DylibPluginLoader.shared
        let registry = WidgetRegistry.shared

        Task {
            let activation: PluginActivation?
            do {
                activation = try await manager.setEnabled(enabled, pluginID: plugin.id)
            } catch {
                installError = "Could not turn \(plugin.name) \(enabled ? "on" : "off"): \(error.localizedDescription)"
                return
            }
            if let activation, let problem = failureMessage(activation, record: plugin) {
                installError = problem
                return
            }
            if case .restartRequired = activation {
                needsRestart = true
                return
            }
            let allWidgets = registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
            for widgetID in loader.widgetIDs(for: plugin.id) {
                if enabled {
                    // Show and start widgets
                    registry.setVisible(true, for: widgetID)
                    allWidgets.first { $0.id == widgetID }?.start()
                } else {
                    // Stop and hide widgets
                    allWidgets.first { $0.id == widgetID }?.stop()
                    registry.setVisible(false, for: widgetID)
                }
            }
        }
    }

    private func uninstallPlugin(_ plugin: InstalledPluginRecord) {
        // Nothing to lose when the folder is already gone: only the registry record is dropped.
        if plugin.isLocal, manager.installer.hasBundle(plugin), !confirmMoveToTrash(plugin) {
            return
        }
        Task {
            do {
                try await manager.remove(pluginID: plugin.id)
                needsRestart = true
            } catch {
                installError = "Failed to uninstall: \(error.localizedDescription)"
            }
        }
    }

    /// Ask before a local plugin goes to the Trash. Cancel is the default button.
    private func confirmMoveToTrash(_ plugin: InstalledPluginRecord) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Move local plugin \(plugin.name) to the Trash?"
        alert.informativeText = "plugins/\(plugin.bundleName).statusplugin is a local copy, so StatusBar cannot"
            + " download it again. You can put it back from the Trash."
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let approve = alert.addButton(withTitle: "Move to Trash")
        approve.keyEquivalent = ""
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - Dev Mode

    private func browseForPlugin() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.message = "Select a .statusplugin bundle"

        if panel.runModal() == .OK, let url = panel.url {
            devPath = url.path
        }
    }

    private func loadDevPlugin() {
        guard !devPath.isEmpty else {
            return
        }
        devError = nil

        let bundleURL = URL(fileURLWithPath: devPath)
        let registry = WidgetRegistry.shared
        let existingIDs = Set(registry.layout.map(\.id))

        do {
            let manifest = try DylibPluginLoader.shared.loadDev(
                bundleURL: bundleURL, into: registry
            )
            registry.finalizeRegistration()

            // Start new widgets
            let allWidgets = registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
            for widget in allWidgets where !existingIDs.contains(widget.id) {
                widget.start()
            }

            devPlugins.append(DevPluginInfo(id: manifest.id, name: manifest.name, path: devPath))
            devPath = ""
        } catch {
            devError = error.localizedDescription
        }
    }
}
