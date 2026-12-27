import StatusBarKit

@MainActor
struct PluginsSyncCommandHandler: CommandHandling {
    let commandKey = "pluginsSync"
    var manager: PluginsManager = .shared

    func handle(_ command: IPCCommand) async throws -> IPCPayload {
        guard case let .pluginsSync(frozen) = command else {
            throw IPCError.unknownCommand
        }
        // Sync is long-running (network + downloads). Run it in a detached task and
        // acknowledge immediately; surface the outcome through toast notifications.
        Task { @MainActor in
            do {
                let result = try await manager.sync(frozen: frozen)
                postResultToast(result, frozen: frozen)
            } catch {
                ToastManager.shared.post(ToastRequest(
                    title: "Plugin sync failed",
                    message: error.localizedDescription,
                    icon: "xmark.circle",
                    level: .error,
                    duration: 6
                ))
            }
        }
        return .ok
    }

    @MainActor
    private func postResultToast(_ result: PluginsSyncResult, frozen: Bool) {
        let title = frozen ? "Plugin sync (frozen)" : "Plugin sync"
        ToastManager.shared.post(ToastRequest(
            title: title,
            message: Self.resultMessage(result),
            icon: result.hasErrors ? "exclamationmark.triangle" : "checkmark.circle",
            level: result.hasErrors ? .warning : .success,
            duration: result.hasErrors ? 8 : 4
        ))
    }

    /// This sync places new versions without loading them, so the toast says when they load.
    static func resultMessage(_ result: PluginsSyncResult) -> String {
        let message = result.summaryWithFirstError
        guard !result.installed.isEmpty || !result.updated.isEmpty else {
            return message
        }
        let separator = message.hasSuffix(".") ? " " : ". "
        return message + separator + "Installed and updated plugins load when StatusBar restarts."
    }
}
