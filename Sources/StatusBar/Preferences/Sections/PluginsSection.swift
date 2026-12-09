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

            // Restart prompt
            if needsRestart {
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
                    store.setEnabled(newValue, for: plugin.id)
                    togglePlugin(plugin, enabled: newValue)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)

            Button(role: .destructive) {
                uninstallPlugin(id: plugin.id)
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
                let record = try await manager.add(source: source, version: "latest").record
                availableUpdates.removeAll { $0.pluginID == update.pluginID }

                // Attempt hot-reload if the old plugin is loaded, otherwise cold-load
                let loader = DylibPluginLoader.shared
                let registry = WidgetRegistry.shared
                var reloaded = false
                if loader.isLoaded(update.pluginID) {
                    do {
                        try loader.reload(
                            pluginID: update.pluginID,
                            bundleURL: pluginBundleURL(for: record),
                            into: registry
                        )
                        registry.finalizeRegistration()
                        startNewWidgets(for: record.id)
                        reloaded = true
                    } catch {
                        print("[PluginsSection] Hot-reload failed: \(error.localizedDescription)")
                    }
                } else {
                    reloaded = hotLoadPlugin(record)
                }
                installSuccess = "\(record.name) updated to v\(record.version)."
                if !reloaded {
                    needsRestart = true
                }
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
                let record = try await manager.add(source: source, version: "latest").record
                githubURL = ""

                // Try hot-loading the plugin immediately
                if hotLoadPlugin(record) {
                    installSuccess = "\(record.name) v\(record.version) installed and loaded."
                } else {
                    installSuccess = "\(record.name) v\(record.version) installed."
                    showRestartDialog(pluginName: record.name)
                }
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
                let result = try await manager.sync(frozen: false)

                // Hot-load any newly installed plugins so the bar updates without restart.
                var anyHotLoadFailed = false
                for pluginID in result.installed + result.updated {
                    guard let record = store.record(forID: pluginID) else {
                        anyHotLoadFailed = true
                        continue
                    }
                    if DylibPluginLoader.shared.isLoaded(pluginID) {
                        let bundleURL = pluginBundleURL(for: record)
                        do {
                            try DylibPluginLoader.shared.reload(
                                pluginID: pluginID, bundleURL: bundleURL, into: WidgetRegistry.shared
                            )
                            WidgetRegistry.shared.finalizeRegistration()
                            startNewWidgets(for: pluginID)
                        } catch {
                            anyHotLoadFailed = true
                        }
                    } else if !hotLoadPlugin(record) {
                        anyHotLoadFailed = true
                    }
                }

                if !result.uninstalled.isEmpty || anyHotLoadFailed {
                    needsRestart = true
                }

                syncSummary = "\(result.summary)."
                if result.hasErrors {
                    installError = result.errors.map { "\($0.source): \($0.message)" }.joined(separator: "\n")
                }
            } catch {
                installError = "Sync failed: \(error.localizedDescription)"
            }
            isSyncing = false
        }
    }

    private func pluginBundleURL(for record: InstalledPluginRecord) -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/statusbar/plugins")
            .appendingPathComponent("\(record.bundleName).statusplugin")
    }

    private func startNewWidgets(for pluginID: String) {
        let registry = WidgetRegistry.shared
        let allWidgets = registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
        let pluginWidgetIDs = Set(DylibPluginLoader.shared.widgetIDs(for: pluginID))
        for widget in allWidgets where pluginWidgetIDs.contains(widget.id) {
            widget.start()
        }
    }

    /// Attempt to load the plugin without restart. Returns true on success.
    private func hotLoadPlugin(_ record: InstalledPluginRecord) -> Bool {
        let registry = WidgetRegistry.shared
        let existingIDs = Set(registry.layout.map(\.id))

        do {
            try DylibPluginLoader.shared.load(bundleURL: pluginBundleURL(for: record), into: registry)
            registry.finalizeRegistration()

            // Start only the newly added widgets
            let allWidgets = registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
            for widget in allWidgets where !existingIDs.contains(widget.id) {
                widget.start()
            }
            return true
        } catch {
            print("[PluginsSection] Hot-load failed: \(error.localizedDescription)")
            return false
        }
    }

    private func showRestartDialog(pluginName: String) {
        let alert = NSAlert()
        alert.messageText = "Restart Required"
        alert.informativeText = "\(pluginName) was installed but could not be loaded at runtime. Restart to activate the plugin."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Restart Now")
        alert.addButton(withTitle: "Later")

        if alert.runModal() == .alertFirstButtonReturn {
            AppUpdateService.relaunchApp()
        }
    }

    private func togglePlugin(_ plugin: InstalledPluginRecord, enabled: Bool) {
        let loader = DylibPluginLoader.shared
        let registry = WidgetRegistry.shared

        if enabled {
            // If not loaded yet, load from disk
            if !loader.isLoaded(plugin.id) {
                do {
                    try loader.load(bundleURL: pluginBundleURL(for: plugin), into: registry)
                    registry.finalizeRegistration()
                } catch {
                    print("[PluginsSection] Failed to load plugin: \(error.localizedDescription)")
                    needsRestart = true
                    return
                }
            }
            // Show and start widgets
            let allWidgets = registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
            for widgetID in loader.widgetIDs(for: plugin.id) {
                registry.setVisible(true, for: widgetID)
                allWidgets.first { $0.id == widgetID }?.start()
            }
        } else {
            // Stop and hide widgets
            let allWidgets = registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
            for widgetID in loader.widgetIDs(for: plugin.id) {
                allWidgets.first { $0.id == widgetID }?.stop()
                registry.setVisible(false, for: widgetID)
            }
        }
    }

    private func uninstallPlugin(id: String) {
        Task {
            do {
                try await manager.remove(pluginID: id)
                needsRestart = true
            } catch {
                installError = "Failed to uninstall: \(error.localizedDescription)"
            }
        }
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
