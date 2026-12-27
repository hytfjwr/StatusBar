import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

/// Removing plugins that are registered as local (`make dev`, or a folder copied into plugins/), and
/// replacing them with their published version.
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

    // MARK: - Update

    /// A local 1.0.0 in `plugins/dev.statusplugin`, and 2.0.0 published as the latest release.
    private func makeUpdatableEnv(confirm: Bool = true, manifest: [PluginsManifestEntry] = []) throws -> Env {
        let env = try Env.make(confirm: confirm)
        try addLocalPlugin(env)
        try publish(env, id: Self.id)
        try env.write(manifest: manifest)
        return env
    }

    @discardableResult
    private func publish(_ env: Env, id: String) throws -> Data {
        let zip = try Zip.makePluginZip(id: id, folder: "x", version: "2.0.0")
        env.client.publish(owner: "alice", repo: "weather", tag: "2.0.0", zip: zip)
        return zip
    }

    private func update(_ env: Env, source: String = Self.source) async throws -> PluginsManager.AddResult {
        try await env.manager.add(source: source, version: "latest", replacingLocal: Self.id)
    }

    /// The local plugin, and plugins.yml and plugins-lock.yml, are as they were before the update.
    private func expectLocalPlugin(_ env: Env, manifest: [PluginsManifestEntry] = [], store: PluginStore? = nil) {
        let record = (store ?? env.store).record(forID: Self.id)
        #expect(record?.isLocal == true)
        #expect(record?.version == "1.0.0")
        #expect(env.installedVersion("dev") == "1.0.0")
        env.manifestStore.load()
        #expect(env.manifestStore.currentManifest.plugins == manifest)
        #expect(env.manifestStore.currentLock.plugins.isEmpty)
        #expect(!PluginUpdateBackups.shared.hasBackup(for: env.bundleURL("dev")))
    }

    @Test("Update replaces a local plugin in its folder and records it as installed from the repository")
    func updateReplacesLocal() async throws {
        let env = try makeUpdatableEnv()
        defer { env.cleanup() }

        let result = try await update(env)
        _ = try PluginUpdateBackups.shared.settle(env.bundleURL("dev")) {}

        #expect(result.action == .updated)
        let record = try #require(env.store.record(forID: Self.id))
        #expect(!record.isLocal)
        #expect(record.version == "2.0.0")
        #expect(env.installedVersion("dev") == "2.0.0")
        env.manifestStore.load()
        #expect(env.manifestStore.currentManifest.plugins == [PluginsManifestEntry(source: Self.source, version: "latest")])
        let lockEntry = try #require(env.manifestStore.currentLock.entry(forSource: Self.source))
        #expect(lockEntry.resolvedVersion == "2.0.0")
        #expect(lockEntry.zipSHA256 != nil)
        let backup = PluginUpdateBackups.backupURL(for: env.bundleURL("dev"))
        #expect(!FileManager.default.fileExists(atPath: backup.path))
        // From here on it is a managed plugin: a sync finds nothing to do.
        #expect(try await env.manager.sync().skipped == [Self.id])
    }

    @Test("Replacing a local plugin asks, naming its folder, even when the lock vouches for the download")
    func replacementAlwaysAsks() async throws {
        let env = try makeUpdatableEnv(confirm: false)
        defer { env.cleanup() }
        let sha = try GitHubPluginInstaller.hexHash(of: publish(env, id: Self.id))
        let entry = PluginsManifestEntry(source: Self.source, version: "2.0.0")
        let lock = Env.lockEntry(source: Self.source, version: "2.0.0", pluginID: Self.id, sha: sha)
        try env.write(manifest: [entry], lock: [lock])
        // The local copy has the locked version, so nothing but its being local calls for asking.
        try env.store.add(#require(env.store.record(forID: Self.id)).updating(version: "2.0.0"))

        await #expect(throws: PluginsManagerError.self) {
            try await update(env)
        }

        #expect(env.confirmer.requests.map(\.replacedLocalBundle) == ["dev.statusplugin"])
        #expect(env.store.record(forID: Self.id)?.isLocal == true)
        #expect(env.installedVersion("dev") == "1.0.0")
        #expect(env.manifestStore.currentManifest.plugins == [entry])
        #expect(env.manifestStore.currentLock.plugins == [lock])
    }

    /// The test bundles never load: their dylib is only a Mach-O header.
    @Test(
        "A published version that does not load gives the local plugin and both files' entries back",
        arguments: [[], [PluginsManifestEntry(source: "github:Alice/Weather", version: "1.0.0")]], [false, true]
    )
    func failedLoadRestoresLocal(manifest: [PluginsManifestEntry], afterRestart: Bool) async throws {
        let env = try makeUpdatableEnv(manifest: manifest)
        defer { env.cleanup() }
        let result = try await update(env)
        #expect(env.store.record(forID: Self.id)?.isLocal == false)

        if afterRestart {
            // A new process: its own stores, and only what is on disk.
            let store = PluginStore(registryURL: env.pluginsDirectory.appendingPathComponent("registry.json"))
            let lockStore = PluginsManifestStore(manifestURL: env.manifestURL, lockURL: env.lockURL)
            lockStore.load()
            DylibPluginLoader.shared.loadAll(
                into: .shared, pluginsDirectory: env.pluginsDirectory, store: store, lockStore: lockStore
            )
            expectLocalPlugin(env, manifest: manifest, store: store)
        } else {
            let activation = await env.manager.activate(result.record)
            guard case .rolledBack = activation else {
                Issue.record("Expected the update to be rolled back, got \(activation)")
                return
            }
            expectLocalPlugin(env, manifest: manifest)
        }
    }

    @Test("Undoing the replacement keeps a plugins.yml entry the user changed meanwhile")
    func undoKeepsEditedManifestEntry() async throws {
        let env = try makeUpdatableEnv()
        defer { env.cleanup() }
        let result = try await update(env)
        let edited = [PluginsManifestEntry(source: Self.source, version: "2.0.0")]
        try env.manifestStore.saveManifest(PluginsManifest(plugins: edited))

        _ = await env.manager.activate(result.record)

        expectLocalPlugin(env, manifest: edited)
    }

    @Test("`sbar plugins install` and a sync do not replace a local plugin, and do not ask")
    func onlyUpdateReplacesLocal() async throws {
        let env = try makeUpdatableEnv()
        defer { env.cleanup() }

        await #expect(throws: IPCError.self) {
            try await PluginsInstallCommandHandler(manager: env.manager)
                .handle(.pluginsInstall(source: Self.source, version: nil))
        }
        expectLocalPlugin(env)

        let declared = [PluginsManifestEntry(source: Self.source, version: "latest")]
        try env.write(manifest: declared)
        let result = try await env.manager.sync()
        #expect(result.errors.map(\.source) == [Self.source])
        expectLocalPlugin(env, manifest: declared)
        #expect(env.confirmer.requests.isEmpty)
    }

    @Test("Update does not replace a local plugin from another repository or with another plugin id")
    func updateNeedsSameRepositoryAndID() async throws {
        let env = try makeUpdatableEnv()
        defer { env.cleanup() }
        try env.client.publish(
            owner: "mallory", repo: "weather", tag: "2.0.0",
            zip: Zip.makePluginZip(id: Self.id, folder: "x", version: "2.0.0")
        )
        await #expect(throws: GitHubPluginError.self) {
            try await update(env, source: "github:mallory/weather")
        }
        try publish(env, id: "com.test.renamed")
        await #expect(throws: GitHubPluginError.self) {
            try await update(env)
        }

        expectLocalPlugin(env)
        #expect(env.store.plugins.count == 1)
        #expect(env.confirmer.requests.isEmpty)
    }

    @Test("Removing a replacement that has not loaded yet moves the local copy to the Trash")
    func removePendingReplacement() async throws {
        let env = try makeUpdatableEnv()
        defer { env.cleanup() }
        _ = try await update(env)

        try await env.manager.remove(pluginID: Self.id)

        #expect(try env.trashed() == ["dev.statusplugin"])
        let trashedManifest = env.dir.appendingPathComponent("trash/dev.statusplugin/manifest.json")
        let manifest = try JSONDecoder().decode(DylibPluginManifest.self, from: Data(contentsOf: trashedManifest))
        #expect(manifest.version == "1.0.0")
        #expect(env.store.plugins.isEmpty)
        #expect(env.manifestStore.currentManifest.plugins.isEmpty)
        #expect(env.manifestStore.currentLock.plugins.isEmpty)
    }

    @Test("A sync that no longer declares a replacement that has not loaded yet puts the local plugin back")
    func driftRestoresLocal() async throws {
        let env = try makeUpdatableEnv()
        defer { env.cleanup() }
        _ = try await update(env)
        try env.manifestStore.saveManifest(PluginsManifest(plugins: []))

        let result = try await env.manager.sync()

        #expect(result.uninstalled.isEmpty)
        #expect(result.errors.isEmpty)
        expectLocalPlugin(env)
    }
}
