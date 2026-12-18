import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

/// Whole syncs against plugins-lock.yml's checksum pins.
@MainActor
struct PluginsManagerLockPinTests {
    typealias Env = PluginsSyncEnv
    typealias Zip = PluginArchiveTestSupport

    private static let id = "com.test.weather"

    private func lockedSHA(_ env: Env) -> String? {
        env.manifestStore.load()
        return env.manifestStore.currentLock.plugins.first?.zipSHA256
    }

    @Test("A case-only change of the source keeps the pin through a rejected download and a second sync")
    func caseOnlySourceChangeKeepsPin() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let pinned = try Zip.makePluginZip(id: Self.id, folder: "x")
        let replaced = try Zip.makePluginZip(id: Self.id, folder: "x", version: "1.0.0-evil")
        let pinnedSHA = GitHubPluginInstaller.hexHash(of: pinned)
        try env.write(
            manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")],
            lock: [Env.lockEntry(source: "github:Alice/Weather", version: "1.0.0", pluginID: Self.id, sha: pinnedSHA)]
        )
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: replaced)

        for _ in 0 ..< 2 {
            let result = try await env.manager.sync()
            #expect(result.installed.isEmpty && result.updated.isEmpty)
            #expect(result.errors.count == 1)
            #expect(lockedSHA(env) == pinnedSHA)
        }
        #expect(env.installedVersion(Self.id) == nil)
        #expect(env.store.plugins.isEmpty)
    }

    @Test("A replaced release asset is refused before it is extracted")
    func pinCheckedBeforeExtraction() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let pinnedSHA = String(repeating: "a", count: 64)
        try env.write(
            manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")],
            lock: [Env.lockEntry(source: "github:alice/weather", version: "1.0.0", pluginID: Self.id, sha: pinnedSHA)]
        )
        // Not even a zip: extracting it would fail with a different error.
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Data("not a zip".utf8))

        let result = try await env.manager.sync()
        let message = try #require(result.errors.first?.message)
        #expect(message == PluginsManagerError.lockedZipChanged(
            version: "1.0.0", expected: pinnedSHA,
            actual: GitHubPluginInstaller.hexHash(of: Data("not a zip".utf8))
        ).localizedDescription)
    }

    @Test("Sources listed twice, differing only in case, are refused before anything changes")
    func duplicateSourcesRefused() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.write(manifest: [
            PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0"),
            PluginsManifestEntry(source: "github:Alice/Weather", version: "2.0.0"),
        ])
        let lockBefore = try Data(contentsOf: env.lockURL)

        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.sync()
        }
        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.add(source: "github:bob/clock", version: "1.0.0")
        }
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
        #expect(env.client.requests.isEmpty)
    }

    @Test("A bundle deleted while its record stays is restored from the pinned download", arguments: [false, true])
    func deletedBundleRestored(frozen: Bool) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")])
        _ = try await env.manager.sync()
        #expect(env.installedVersion(Self.id) == "1.0.0")

        try FileManager.default.removeItem(at: env.bundleURL(Self.id))
        let result = try await env.manager.sync(frozen: frozen)

        #expect(result.skipped.isEmpty)
        #expect(result.errors.isEmpty)
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(lockedSHA(env) == GitHubPluginInstaller.hexHash(of: zip))
    }

    @Test("A record of the same id and version from another source is not taken as up to date")
    func recordFromOtherSourceNotSkipped() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/mallory/weather"
        ))
        try Zip.writeInstalledBundle(id: Self.id, named: Self.id, in: env.pluginsDirectory)
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(
            manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")],
            lock: [Env.lockEntry(
                source: "github:alice/weather", version: "1.0.0", pluginID: Self.id,
                sha: GitHubPluginInstaller.hexHash(of: zip),
                assetURL: FakePluginHTTPClient.assetURL(owner: "alice", repo: "weather", tag: "1.0.0")
            )]
        )

        let result = try await env.manager.sync()
        #expect(result.skipped.isEmpty)
        // The plugin id belongs to the other source, so the install is refused rather than
        // replacing it.
        #expect(result.errors.first?.source == "github:alice/weather")
    }

    // MARK: - One repository identity

    @Test("Sources are compared as one parsed repository: case and a .git suffix do not matter")
    func sourceKeyIsCanonical() {
        let key = PluginsManifestEntry.sourceKey("github:alice/weather")
        #expect(PluginsManifestEntry.sourceKey("github:Alice/Weather") == key)
        #expect(PluginsManifestEntry.sourceKey("github:alice/weather.git") == key)
        #expect(PluginsManifestEntry.source(fromGitHubURL: "https://github.com/alice/weather.git") == "github:alice/weather")
        #expect(PluginsManifestEntry(source: "github:alice/weather.git", version: "latest").parseGitHubSource()?
            .repo == "weather")
        #expect(PluginsManifestEntry(source: "github:alice/.git", version: "latest").parseGitHubSource() == nil)
    }

    /// Dropping `.git` once in one path and twice in another read `alice/weather.git.git` as two
    /// repositories, and the sync then removed the plugin it had just updated.
    @Test("A name that still ends in .git after one is dropped is refused everywhere")
    func repeatedGitSuffixRefused() {
        #expect(GitHubRepository(source: "github:alice/weather.git.git") == nil)
        #expect(GitHubRepository(source: "github:alice/weather.GIT.git") == nil)
        #expect(GitHubRepository(url: "https://github.com/alice/weather.git.git") == nil)
        #expect(GitHubRepository(owner: "alice", repo: "weather.git.git") == nil)
        #expect(PluginsManifestEntry(source: "github:alice/weather.git.git", version: "1.0.0").parseGitHubSource() == nil)
        #expect(PluginsManifestEntry.source(fromGitHubURL: "https://github.com/alice/weather.git.git") == nil)
    }

    @Test("Parsing a canonical source or key gives it back unchanged", arguments: [
        "github:alice/weather", "github:Alice/Weather.git", "github:alice/weather.GIT", "github:a-co/foo.bar_baz",
    ])
    func canonicalFormIsStable(source: String) throws {
        let repository = try #require(GitHubRepository(source: source))
        #expect(GitHubRepository(source: repository.source) == repository)
        #expect(GitHubRepository(source: repository.key)?.key == repository.key)
        #expect(GitHubRepository(url: repository.url) == repository)
        #expect(PluginsManifestEntry.sourceKey(repository.key) == repository.key)
    }

    @Test("Adding .git to a source keeps the pin and the installed plugin")
    func gitSuffixKeepsPinAndPlugin() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")])
        _ = try await env.manager.sync()

        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: "github:alice/weather.git", version: "1.0.0"),
        ]))
        let result = try await env.manager.sync()

        #expect(result.skipped == [Self.id])
        #expect(result.uninstalled.isEmpty)
        #expect(result.errors.isEmpty)
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(lockedSHA(env) == GitHubPluginInstaller.hexHash(of: zip))
    }

    @Test("A malformed declaration stops the sync before anything is removed", arguments: [
        "github:alice/weather/", "github:alice/weather.git.git",
    ])
    func malformedSourceStopsSync(source: String) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x"))
        try env.write(manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")])
        _ = try await env.manager.sync()
        let lockBefore = try Data(contentsOf: env.lockURL)

        // A typo: the plugin is still meant to be installed.
        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: source, version: "1.0.0"),
        ]))
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }

        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(env.store.record(forID: Self.id) != nil)
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
    }

    @Test("A malformed plugins-lock.yml source stops the sync before anything is installed")
    func malformedLockSourceStopsSync() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x"))
        try env.write(
            manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")],
            lock: [Env.lockEntry(
                source: "github:alice/weather.git.git", version: "1.0.0", pluginID: Self.id, sha: nil
            )]
        )

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        #expect(env.store.plugins.isEmpty)
    }

    @Test("A local plugin never counts as the locked managed plugin", arguments: [false, true])
    func localPluginNotTakenAsLocked(frozen: Bool) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        // A development copy with the same homepage, id and version as the locked release.
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/alice/weather", isLocal: true
        ))
        try Zip.writeInstalledBundle(id: Self.id, named: Self.id, in: env.pluginsDirectory)
        try env.write(
            manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")],
            lock: [Env.lockEntry(
                source: "github:alice/weather", version: "1.0.0", pluginID: Self.id,
                sha: GitHubPluginInstaller.hexHash(of: zip),
                assetURL: FakePluginHTTPClient.assetURL(owner: "alice", repo: "weather", tag: "1.0.0")
            )]
        )

        let result = try await env.manager.sync(frozen: frozen)

        #expect(result.skipped.isEmpty)
        // The install is refused: the id belongs to the local copy.
        #expect(result.errors.first?.message.contains("local copy") == true)
        #expect(env.store.record(forID: Self.id)?.isLocal == true)
    }

    @Test("An installed bundle the loader would refuse is not taken as up to date", arguments: [false, true])
    func incompatibleBundleNotSkipped(frozen: Bool) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")])
        _ = try await env.manager.sync()
        // The installed copy now asks for a StatusBarKit this app does not have.
        let manifestURL = env.bundleURL(Self.id).appendingPathComponent("manifest.json")
        try JSONEncoder().encode(DylibPluginManifest(
            id: Self.id, name: "Test Plugin", version: "1.0.0", statusBarKitVersion: "99.0.0", swiftVersion: "6.2"
        )).write(to: manifestURL)

        let result = try await env.manager.sync(frozen: frozen)

        #expect(result.skipped.isEmpty)
        #expect(result.errors.isEmpty)
        let restored = try JSONDecoder().decode(DylibPluginManifest.self, from: Data(contentsOf: manifestURL))
        #expect(restored.statusBarKitVersion == statusBarKitVersion)
    }
}
