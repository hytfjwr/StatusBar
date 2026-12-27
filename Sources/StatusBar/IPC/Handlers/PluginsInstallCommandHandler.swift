import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar", category: "PluginsInstallCommandHandler")

// MARK: - PluginsInstallCommandHandler

@MainActor
struct PluginsInstallCommandHandler: CommandHandling {
    let commandKey = "pluginsInstall"
    /// Installs through the manager, so the request waits for the same confirmation dialog as
    /// Preferences before any plugin code is placed or loaded.
    var manager: PluginsManager = .shared
    var postToast: @MainActor (ToastRequest) -> Void = { ToastManager.shared.post($0) }

    func handle(_ command: IPCCommand) async throws -> IPCPayload {
        guard case let .pluginsInstall(source, version) = command else {
            throw IPCError.unknownCommand
        }
        // When the CLI omits --version, preserve any pre-existing pin in plugins.yml.
        // Otherwise `add()` would overwrite `version: 1.2.0` with `version: latest`,
        // silently undoing the user's pin on a routine reinstall.
        let resolvedVersion: String = if let version {
            version
        } else if let existing = manager.manifestStore.currentManifest.plugins.first(
            where: { $0.sourceKey == PluginsManifestEntry.sourceKey(source) }
        ) {
            existing.version
        } else {
            "latest"
        }

        let result: PluginsManager.AddResult
        do {
            result = try await manager.add(source: source, version: resolvedVersion)
        } catch {
            throw IPCError.internalError(error.localizedDescription)
        }
        let record = result.record

        // Only hot-load when something on disk actually changed. Calling `reload()` on an
        // already-loaded plugin at the same version tears down its widgets and rebuilds them
        // from disk, throwing away graph buffers, popup state, and other in-memory state —
        // surprising behavior for an idempotent `sbar plugins install` re-run.
        if result.action != .skipped {
            let activation = await manager.activate(record)
            // After an undone update the registry holds the version that was put back; the
            // message says so instead of reporting the new one.
            let previous = manager.pluginStore.record(forID: record.id)?.version
            if let message = activation.failureMessage(
                name: record.name, newVersion: record.version, previousVersion: previous
            ) {
                logger.warning("\(record.id) did not load after the install: \(message)")
                throw IPCError.internalError(message)
            }
            // The install succeeded. sbar prints this too, from `restartRequired` in the reply.
            if let message = activation.restartMessage(name: record.name, newVersion: record.version) {
                postToast(ToastRequest(
                    title: "Restart StatusBar",
                    message: message,
                    icon: "arrow.clockwise.circle",
                    level: .warning,
                    duration: 12
                ))
            }
        }

        return .pluginInstalled(InstalledPluginDTO(
            id: record.id,
            name: record.name,
            version: record.version,
            bundleName: record.bundleName,
            source: source,
            installedAt: record.installedAt,
            // Also asked when the install was skipped: that version may still wait for a restart.
            restartRequired: manager.isWaitingForRestart(pluginID: record.id)
        ))
    }
}
