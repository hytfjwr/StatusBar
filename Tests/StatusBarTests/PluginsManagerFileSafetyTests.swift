import Foundation
@testable import StatusBar
import Testing

/// plugins.yml and plugins-lock.yml damaged or edited while the app runs.
@MainActor
struct PluginsManagerFileSafetyTests {
    typealias Env = PluginsSyncEnv
    typealias Zip = PluginArchiveTestSupport

    private static let id = "com.test.weather"
    private static let source = "github:alice/weather"
    private static let sha = String(repeating: "a", count: 64)

    /// A started app with one installed, locked plugin.
    private func startedEnv() throws -> Env {
        let env = try Env.make()
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/alice/weather"
        ))
        try Zip.writeInstalledBundle(id: Self.id, named: Self.id, in: env.pluginsDirectory)
        try env.write(
            manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")],
            lock: [Env.lockEntry(source: Self.source, version: "1.0.0", pluginID: Self.id, sha: Self.sha)]
        )
        #expect(env.manifestStore.manifestLoadError == nil)
        return env
    }

    private func expectEveryMutationRefused(_ env: Env) async throws {
        let manifestBefore = try Data(contentsOf: env.manifestURL)
        let lockBefore = try Data(contentsOf: env.lockURL)
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync(frozen: true)
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.add(source: "github:bob/clock", version: "1.0.0")
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.remove(source: Self.source)
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.remove(pluginID: Self.id)
        }
        #expect(try Data(contentsOf: env.manifestURL) == manifestBefore)
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
        #expect(env.store.record(forID: Self.id) != nil)
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(env.client.requests.isEmpty)
    }

    @Test(
        "Damage to either file after startup refuses every mutation",
        arguments: [
            ("plugins.yml", Data("plugins: [not-a-list".utf8)),
            ("plugins.yml", Data([0x70, 0x6C, 0x75, 0x67, 0x69, 0x6E, 0x73, 0x3A, 0x20, 0xFF, 0xFE])),
            ("plugins-lock.yml", Data("plugins: [not-a-list".utf8)),
            ("plugins-lock.yml", Data([0x70, 0x6C, 0x75, 0x67, 0x69, 0x6E, 0x73, 0x3A, 0x20, 0xC3, 0x28])),
        ]
    )
    func damageAfterStartup(file: String, contents: Data) async throws {
        let env = try startedEnv()
        defer { env.cleanup() }
        try contents.write(to: env.dir.appendingPathComponent(file))

        try await expectEveryMutationRefused(env)
    }

    @Test("Invalid UTF-8 is an error, not an empty or altered file")
    func invalidUTF8IsError() throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try Data([0x70, 0x6C, 0x75, 0x67, 0x69, 0x6E, 0x73, 0x3A, 0x20, 0xFF]).write(to: env.manifestURL)

        env.manifestStore.load()
        #expect(env.manifestStore.manifestLoadError != nil)
        #expect(throws: PluginsManifestError.self) {
            try env.manifestStore.ensureReadable()
        }
    }

    @Test("A failed reload after an external edit is recorded and blocks mutations until fixed")
    func failedReloadRecorded() throws {
        let env = try startedEnv()
        defer { env.cleanup() }
        try Data("plugins: [not-a-list".utf8).write(to: env.manifestURL)
        #expect(throws: (any Error).self) {
            try env.manifestStore.reload()
        }
        #expect(env.manifestStore.manifestLoadError != nil)

        try Data("plugins: []".utf8).write(to: env.manifestURL)
        try env.manifestStore.ensureReadable()
        #expect(env.manifestStore.manifestLoadError == nil)
    }

    @Test("Migration with a lock but no plugins.yml keeps the locked checksums")
    func migrationKeepsExistingLock() throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/Alice/Weather"
        ))
        try env.store.add(PluginTestSupport.makeRecord(
            id: "com.test.clock", version: "2.0.0", githubURL: "https://github.com/bob/clock"
        ))
        let pinned = Env.lockEntry(source: Self.source, version: "1.0.0", pluginID: Self.id, sha: Self.sha)
        try env.manifestStore.saveLock(PluginsLock(plugins: [pinned]))
        env.manifestStore.load()

        #expect(try env.manager.migrateIfNeeded())

        env.manifestStore.load()
        #expect(env.manifestStore.currentLock.entry(forSource: Self.source) == pinned)
        #expect(env.manifestStore.currentLock.entry(forSource: "github:bob/clock")?.zipSHA256 == nil)
        #expect(env.manifestStore.currentLock.plugins.count == 2)
        #expect(env.manifestStore.currentManifest.plugins.count == 2)
    }

    @Test("Migration writes nothing while plugins-lock.yml cannot be read")
    func migrationRefusesUnreadableLock() throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/alice/weather"
        ))
        let damaged = Data("plugins: [not-a-list".utf8)
        try damaged.write(to: env.lockURL)
        env.manifestStore.load()

        #expect(throws: PluginsManifestError.self) {
            try env.manager.migrateIfNeeded()
        }
        #expect(try Data(contentsOf: env.lockURL) == damaged)
        #expect(!env.manifestStore.manifestExists)
    }

    @Test("An edit to plugins.yml while a download is in flight stops the sync before anything changes")
    func editDuringDownload() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")])
        let edited = Data("plugins:\n  - source: github:bob/clock\n    version: 1.0.0\n".utf8)
        let manifestURL = env.manifestURL
        let lockBefore = try Data(contentsOf: env.lockURL)
        env.client.onFetch { url in
            if url.absoluteString.hasSuffix(".zip") {
                try? edited.write(to: manifestURL)
            }
        }

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        #expect(env.installedVersion(Self.id) == nil)
        #expect(env.store.plugins.isEmpty)
        #expect(try Data(contentsOf: env.manifestURL) == edited)
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
    }

    @Test("An edit to plugins-lock.yml while a download is in flight stops an install before it is placed")
    func lockEditDuringAdd() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [])
        let pinned = Env.lockEntry(source: Self.source, version: "1.0.0", pluginID: Self.id, sha: Self.sha)
        let lockURL = env.lockURL
        let manifestStore = env.manifestStore
        env.client.onFetch { url in
            if url.absoluteString.hasSuffix(".zip") {
                await MainActor.run {
                    // Another writer of the same file (e.g. a second app instance or the user).
                    let other = PluginsManifestStore(manifestURL: manifestStore.manifestURL, lockURL: lockURL)
                    try? other.saveLock(PluginsLock(plugins: [pinned]))
                }
            }
        }

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.add(source: Self.source, version: "1.0.0")
        }
        #expect(env.installedVersion(Self.id) == nil)
        env.manifestStore.load()
        #expect(env.manifestStore.currentLock.plugins == [pinned])
        #expect(env.manifestStore.currentManifest.plugins.isEmpty)
    }

    @Test("The watcher ignores the app's own writes but not an edit right after one")
    func watcherIgnoresOnlyOwnWrites() throws {
        let env = try Env.make()
        defer { env.cleanup() }
        var edits = 0
        env.manifestStore.onExternalEdit = { edits += 1 }
        try env.write(manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")])

        try env.manifestStore.saveManifest(PluginsManifest(plugins: []))
        env.manifestStore.checkManifestChanged()
        #expect(edits == 0)

        // Within what used to be the grace period after the app's own write.
        try Data("plugins:\n  - source: github:bob/clock\n    version: 1.0.0\n".utf8).write(to: env.manifestURL)
        env.manifestStore.checkManifestChanged()
        #expect(edits == 1)
        env.manifestStore.checkManifestChanged()
        #expect(edits == 1)
    }

    // MARK: - Missing or blank plugins.yml

    @Test("A missing or blank plugins.yml removes nothing while plugins are installed from it", arguments: [nil, "", "  \n"])
    func missingOrBlankManifestRemovesNothing(contents: String?) async throws {
        let env = try startedEnv()
        defer { env.cleanup() }
        if let contents {
            try Data(contents.utf8).write(to: env.manifestURL)
        } else {
            try FileManager.default.removeItem(at: env.manifestURL)
        }
        let lockBefore = try Data(contentsOf: env.lockURL)

        for frozen in [false, true] {
            let error = await #expect(throws: PluginsManagerError.self) {
                try await env.manager.sync(frozen: frozen)
            }
            guard case .manifestNotDeclared = error else {
                Issue.record("Unexpected error: \(String(describing: error))")
                continue
            }
        }
        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.add(source: "github:bob/clock", version: "1.0.0")
        }
        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.remove(pluginID: Self.id)
        }
        #expect(env.store.record(forID: Self.id) != nil)
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
        #expect(env.client.requests.isEmpty)
    }

    @Test("Only an explicit `plugins: []` removes every plugin")
    func explicitEmptyManifestRemovesPlugins() async throws {
        let env = try startedEnv()
        defer { env.cleanup() }
        try Data("plugins: []\n".utf8).write(to: env.manifestURL)

        let result = try await env.manager.sync()

        #expect(result.uninstalled == [Self.id])
        #expect(env.installedVersion(Self.id) == nil)
    }

    @Test("A plugins.yml whose lookup fails is not read as missing")
    func danglingManifestLinkIsUnreadable() async throws {
        let env = try startedEnv()
        defer { env.cleanup() }
        // A dotfiles link whose target moved away.
        try FileManager.default.removeItem(at: env.manifestURL)
        try FileManager.default.createSymbolicLink(
            at: env.manifestURL, withDestinationURL: env.dir.appendingPathComponent("moved/plugins.yml")
        )
        env.manifestStore.load()

        #expect(env.manifestStore.manifestLoadError != nil)
        #expect(env.manifestStore.manifestExists)
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        #expect(env.installedVersion(Self.id) == "1.0.0")
    }
}
