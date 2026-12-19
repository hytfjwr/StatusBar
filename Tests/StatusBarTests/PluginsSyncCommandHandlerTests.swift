@testable import StatusBar
import StatusBarKit
import Testing

@MainActor
struct PluginsSyncCommandHandlerTests {
    private let handler = PluginsSyncCommandHandler()

    @Test("Sync command returns .ok immediately (work runs detached)")
    func returnsOk() async throws {
        // The detached sync runs against an empty plugins.yml in a temp folder: never the
        // user's own config, which a real sync would download into and rewrite the lock of.
        let temp = PluginTestSupport.makeTempDir()
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        let manager = PluginsManager(
            manifestStore: PluginsManifestStore(
                manifestURL: temp.url.appendingPathComponent("plugins.yml"),
                lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
            ),
            pluginStore: store,
            installer: GitHubPluginInstaller.shared,
            confirmer: FakeConfirmer()
        )
        let handler = PluginsSyncCommandHandler(manager: manager)
        let payload = try await handler.handle(.pluginsSync(frozen: false))
        guard case .ok = payload else {
            Issue.record("Expected .ok payload, got \(payload)")
            return
        }
    }

    @Test("Wrong command case throws unknownCommand")
    func wrongCommandCase() async {
        await #expect(throws: IPCError.self) {
            try await handler.handle(.list)
        }
    }
}
