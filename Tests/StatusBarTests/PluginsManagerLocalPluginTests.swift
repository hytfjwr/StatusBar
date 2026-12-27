import Foundation
@testable import StatusBar
import Testing

/// Removing plugins that are registered as local (`make dev`, or a folder copied into plugins/).
@MainActor
struct PluginsManagerLocalPluginTests {
    typealias Env = PluginsSyncEnv
    typealias Zip = PluginArchiveTestSupport

    private static let id = "com.test.weather"
    private static let source = "github:alice/weather"

    /// A local copy in `plugins/dev.statusplugin` whose homepage is alice/weather.
    private func addLocalPlugin(_ env: Env, id: String = Self.id, folder: String = "dev") throws {
        try env.store.add(PluginTestSupport.makeRecord(
            id: id, githubURL: "https://github.com/alice/weather", bundleName: folder, isLocal: true
        ))
        try Zip.writeInstalledBundle(id: id, named: folder, in: env.pluginsDirectory)
    }

    // MARK: - Remove

    @Test("A removed local plugin goes to the Trash; plugins.yml and plugins-lock.yml keep their entries")
    func removeMovesToTrash() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try addLocalPlugin(env)
        try env.write(
            manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")],
            lock: [Env.lockEntry(source: Self.source, version: "1.0.0", pluginID: Self.id, sha: "aa")]
        )
        let files = try [env.manifestURL, env.lockURL].map { try Data(contentsOf: $0) }

        try await env.manager.remove(pluginID: Self.id)

        #expect(try env.trashed() == ["dev.statusplugin"])
        #expect(!FileManager.default.fileExists(atPath: env.bundleURL("dev").path))
        #expect(env.store.plugins.isEmpty)
        #expect(try [env.manifestURL, env.lockURL].map { try Data(contentsOf: $0) } == files)
    }

    @Test("After its local copy is removed, the published plugin installs")
    func installAfterRemove() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try addLocalPlugin(env)
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "2.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x", version: "2.0.0")
        )

        try await env.manager.remove(source: Self.source)
        let result = try await env.manager.add(source: Self.source, version: "latest")

        #expect(result.action == .installed)
        #expect(env.store.record(forID: Self.id)?.isLocal == false)
    }

    @Test("A local plugin whose folder was deleted by hand can still be removed")
    func removeWithoutBundle() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try addLocalPlugin(env)
        try FileManager.default.removeItem(at: env.bundleURL("dev"))

        try await env.manager.remove(pluginID: Self.id)

        #expect(env.store.plugins.isEmpty)
        #expect(try env.trashed().isEmpty)
    }

    @Test("A local plugin that cannot be moved to the Trash stays installed")
    func trashFailureKeepsPlugin() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try addLocalPlugin(env)
        // The Trash already holds that name, so the test's move fails.
        try FileManager.default.createDirectory(
            at: env.dir.appendingPathComponent("trash/dev.statusplugin"), withIntermediateDirectories: true
        )

        await #expect(throws: (any Error).self) {
            try await env.manager.remove(pluginID: Self.id)
        }

        #expect(env.store.record(forID: Self.id)?.isLocal == true)
        #expect(env.installedVersion("dev") == "1.0.0")
    }

    @Test("Uninstalling a source removes the plugin installed from it, not a local one that names it as homepage")
    func removeBySourcePrefersInstalledPlugin() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try addLocalPlugin(env, id: "com.test.fork")
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x")
        )
        _ = try await env.manager.add(source: Self.source, version: "latest")

        try await env.manager.remove(source: Self.source)

        #expect(env.store.plugins.map(\.id) == ["com.test.fork"])
        #expect(try env.trashed().isEmpty)
    }
}
