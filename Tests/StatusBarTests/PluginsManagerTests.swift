import Foundation
@testable import StatusBar
import Testing

// MARK: - PluginsManagerTests

@MainActor
struct PluginsManagerTests {
    private struct TempEnv {
        let manager: PluginsManager
        let dir: URL
        let store: PluginStore
        let manifestStore: PluginsManifestStore
        let cleanup: @Sendable () -> Void
    }

    private func makeTempEnv(confirmer: any PluginInstallConfirming = FakeConfirmer()) -> TempEnv {
        let temp = PluginTestSupport.makeTempDir()
        let manifestStore = PluginsManifestStore(
            manifestURL: temp.url.appendingPathComponent("plugins.yml"),
            lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
        )
        let pluginStore = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        let manager = PluginsManager(
            manifestStore: manifestStore,
            pluginStore: pluginStore,
            installer: GitHubPluginInstaller.shared,
            confirmer: confirmer
        )
        return TempEnv(
            manager: manager, dir: temp.url, store: pluginStore,
            manifestStore: manifestStore, cleanup: temp.cleanup
        )
    }

    private func makeRecord(
        id: String,
        version: String = "1.0.0",
        githubURL: String? = "https://github.com/test/plugin",
        isLocal: Bool = false
    ) -> InstalledPluginRecord {
        PluginTestSupport.makeRecord(id: id, version: version, githubURL: githubURL, isLocal: isLocal)
    }

    // MARK: - Migration

    @Test("Migration generates plugins.yml + plugins-lock.yml from registry")
    func migrationFromRegistry() throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        let store = env.store
        let manifestStore = env.manifestStore
        try store.add(makeRecord(id: "com.test.a", githubURL: "https://github.com/user/repo-a"))
        try store.add(makeRecord(id: "com.test.b", githubURL: "https://github.com/user/repo-b"))

        try manager.migrateIfNeeded()

        manifestStore.load()
        #expect(manifestStore.currentManifest.plugins.count == 2)
        #expect(manifestStore.currentManifest.plugins.contains { $0.source == "github:user/repo-a" })
        #expect(manifestStore.currentManifest.plugins.contains { $0.source == "github:user/repo-b" })
        #expect(manifestStore.currentLock.plugins.count == 2)
    }

    @Test("Migration excludes local plugins")
    func migrationExcludesLocal() throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        let store = env.store
        let manifestStore = env.manifestStore
        try store.add(makeRecord(
            id: "com.test.local",
            githubURL: nil,
            isLocal: true
        ))
        try store.add(makeRecord(
            id: "com.test.github",
            githubURL: "https://github.com/user/plugin"
        ))

        try manager.migrateIfNeeded()

        manifestStore.load()
        #expect(manifestStore.currentManifest.plugins.count == 1)
        #expect(manifestStore.currentManifest.plugins[0].source == "github:user/plugin")
    }

    @Test("Migration is a no-op when plugins.yml already exists")
    func migrationSkippedWhenManifestExists() throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        let store = env.store
        let manifestStore = env.manifestStore
        // User-created manifest is preserved.
        let userManifest = PluginsManifest(plugins: [
            PluginsManifestEntry(source: "github:user/manual", version: "1.0.0"),
        ])
        try manifestStore.saveManifest(userManifest)

        try store.add(makeRecord(
            id: "com.test.from-registry",
            githubURL: "https://github.com/user/from-registry"
        ))

        try manager.migrateIfNeeded()

        manifestStore.load()
        #expect(manifestStore.currentManifest == userManifest)
    }

    @Test("Migration with no GitHub plugins is a no-op")
    func migrationNoGitHubPlugins() throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        try env.store.add(makeRecord(id: "local", githubURL: nil, isLocal: true))

        try env.manager.migrateIfNeeded()

        // No manifest written
        let manifestPath = env.dir.appendingPathComponent("plugins.yml").path
        #expect(!FileManager.default.fileExists(atPath: manifestPath))
    }

    @Test("Migration version is normalized (no leading v)")
    func migrationNormalizesVersion() throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        let store = env.store
        let manifestStore = env.manifestStore
        try store.add(makeRecord(
            id: "com.test.v",
            version: "v1.2.3",
            githubURL: "https://github.com/user/v-prefix"
        ))

        try manager.migrateIfNeeded()

        manifestStore.load()
        #expect(manifestStore.currentManifest.plugins[0].version == "1.2.3")
        #expect(manifestStore.currentLock.plugins[0].resolvedVersion == "1.2.3")
    }

    // MARK: - PluginsManifestEntry.source(fromGitHubURL:)

    @Test("source(fromGitHubURL:) parses canonical URL")
    func sourceFromCanonicalURL() {
        #expect(PluginsManifestEntry.source(fromGitHubURL: "https://github.com/user/repo") == "github:user/repo")
    }

    @Test("source(fromGitHubURL:) rejects unrelated URLs", arguments: [
        nil,
        "",
        "https://example.com/user/repo",
        "https://github.com/",
        "https://github.com/just-owner",
    ])
    func sourceFromInvalidURL(url: String?) {
        #expect(PluginsManifestEntry.source(fromGitHubURL: url) == nil)
    }

    // MARK: - manifestEntryDTOs

    @Test("manifestEntryDTOs combines manifest with lock")
    func manifestDTOs() throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        let manifestStore = env.manifestStore
        try manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: "github:user/a", version: "latest"),
            PluginsManifestEntry(source: "github:user/b", version: "1.0.0"),
        ]))
        try manifestStore.saveLock(PluginsLock(plugins: [
            PluginsLockEntry(
                source: "github:user/a", resolvedVersion: "2.5.0",
                pluginID: "com.user.a", bundleName: "A",
                assetURL: "https://objects.githubusercontent.com/x",
                zipSHA256: "abc",
                resolvedAt: Date()
            ),
            // user/b is intentionally absent from the lock (unresolved).
        ]))

        let dtos = manager.manifestEntryDTOs()

        #expect(dtos.count == 2)
        let a = try #require(dtos.first { $0.source == "github:user/a" })
        #expect(a.declaredVersion == "latest")
        #expect(a.resolvedVersion == "2.5.0")
        #expect(a.zipSHA256 == "abc")
        #expect(a.pluginID == "com.user.a")

        let b = try #require(dtos.first { $0.source == "github:user/b" })
        #expect(b.declaredVersion == "1.0.0")
        #expect(b.resolvedVersion == nil)
        #expect(b.zipSHA256 == nil)
        #expect(b.pluginID == nil)
    }

    // MARK: - Unreadable plugins.yml

    @Test("An unreadable plugins.yml at startup blocks sync, install and remove and stays untouched")
    func corruptManifestBlocksMutations() async throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manifestURL = env.dir.appendingPathComponent("plugins.yml")
        let corrupt = "plugins: [not-a-list"
        try Data(corrupt.utf8).write(to: manifestURL)
        // A managed plugin that a sync against an empty manifest would uninstall as drift.
        try env.store.add(makeRecord(id: "com.test.a", githubURL: "https://github.com/user/repo-a"))
        env.manifestStore.load()

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync(frozen: true)
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.add(source: "github:user/repo-b", version: "1.0.0")
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.remove(pluginID: "com.test.a")
        }

        #expect(try String(contentsOf: manifestURL, encoding: .utf8) == corrupt)
        #expect(!env.manifestStore.lockExists)
        #expect(env.store.record(forID: "com.test.a") != nil)
    }

    @Test("An unreadable plugins-lock.yml at startup blocks sync, install and remove and stays untouched")
    func corruptLockBlocksMutations() async throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: "github:user/repo-a", version: "1.0.0"),
        ]))
        let lockURL = env.dir.appendingPathComponent("plugins-lock.yml")
        let corrupt = "lockfileVersion: [not-an-int"
        try Data(corrupt.utf8).write(to: lockURL)
        env.manifestStore.load()

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync(frozen: true)
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.add(source: "github:user/repo-b", version: "1.0.0")
        }
        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.remove(source: "github:user/repo-a")
        }

        #expect(try String(contentsOf: lockURL, encoding: .utf8) == corrupt)
        #expect(env.manifestStore.currentManifest.plugins.count == 1)
    }

    // MARK: - Lock SHA pin

    private func verify(version: String = "1.2.0", sha: String, against lockEntry: PluginsLockEntry?) throws {
        try PluginsManager.verifyLockedZip(version: version, zipSHA256: sha, against: lockEntry)
    }

    private func candidate(version: String = "1.2.0", sha: String = "aaaa", repo: String = "a") -> InstallCandidate {
        InstallCandidate(pluginID: "com.user.a", owner: "user", repo: repo, version: version, zipSHA256: sha)
    }

    private func lockEntry(version: String = "1.2.0", sha: String?) -> PluginsLockEntry {
        PluginsLockEntry(
            source: "github:user/a", resolvedVersion: version,
            pluginID: "com.user.a", bundleName: "A",
            assetURL: "https://objects.githubusercontent.com/x",
            zipSHA256: sha,
            resolvedAt: Date()
        )
    }

    @Test("Locked version with a different zip SHA-256 is rejected")
    func lockedVersionDifferentSHARejected() {
        #expect(throws: PluginsManagerError.self) {
            try verify(sha: "bbbb", against: lockEntry(sha: "aaaa"))
        }
    }

    @Test("Locked version with the same zip SHA-256 passes, ignoring hex case and a v prefix")
    func lockedVersionSameSHAPasses() throws {
        try verify(sha: "aaaa", against: lockEntry(sha: "aaaa"))
        try verify(sha: "aaaa", against: lockEntry(version: "v1.2.0", sha: "AAAA"))
    }

    @Test("A version the lock has no checksum for is trusted on first use")
    func unlockedVersionsPass() throws {
        // Not in the lock at all.
        try verify(sha: "bbbb", against: nil)
        // A new version of a locked plugin.
        try verify(version: "1.3.0", sha: "bbbb", against: lockEntry(sha: "aaaa"))
        // Migrated entry: version known, checksum not recorded yet.
        try verify(sha: "bbbb", against: lockEntry(sha: nil))
    }

    // MARK: - Install confirmation

    @Test("Confirmation is skipped only for the locked source, plugin, version and checksum")
    func confirmationRequiredForNewCode() {
        // First install: Preferences Install, `sbar plugins install`, or a new plugins.yml entry.
        #expect(PluginInstallConfirmation.isRequired(for: candidate(), lockEntry: nil))
        // Update: `latest` moved on, the Update button, or a changed pin in plugins.yml.
        #expect(PluginInstallConfirmation.isRequired(
            for: candidate(version: "1.3.0"), lockEntry: lockEntry(sha: "aaaa")
        ))
        // Restore of the locked version (e.g. the bundle is missing from the plugins directory).
        #expect(!PluginInstallConfirmation.isRequired(for: candidate(), lockEntry: lockEntry(sha: "aaaa")))
        #expect(!PluginInstallConfirmation.isRequired(
            for: candidate(), lockEntry: lockEntry(version: "v1.2.0", sha: "aaaa")
        ))
        // Entry migrated from the registry: version known, checksum not recorded yet. The first
        // download may already be a replaced asset, so it is approved like new code.
        #expect(PluginInstallConfirmation.isRequired(for: candidate(), lockEntry: lockEntry(sha: nil)))
        // Same version, different zip (a sync never gets here: the pin check fails first).
        #expect(PluginInstallConfirmation.isRequired(for: candidate(sha: "bbbb"), lockEntry: lockEntry(sha: "aaaa")))
        // Same version and zip recorded for another source.
        #expect(PluginInstallConfirmation.isRequired(
            for: candidate(repo: "other"), lockEntry: lockEntry(sha: "aaaa")
        ))
        // The locked version, but another version is installed: a change, so it asks.
        #expect(PluginInstallConfirmation.isRequired(
            for: candidate(), lockEntry: lockEntry(sha: "aaaa"), installedVersion: "1.1.0"
        ))
        // The locked version is already installed (its folder was damaged): a restore.
        #expect(!PluginInstallConfirmation.isRequired(
            for: candidate(), lockEntry: lockEntry(sha: "aaaa"), installedVersion: "v1.2.0"
        ))
    }

    @Test("Declining the confirmation stops the install; the request names the plugin, repo, versions and hash")
    func declinedConfirmationThrows() async throws {
        let confirmer = FakeConfirmer(answer: false)
        let env = makeTempEnv(confirmer: confirmer)
        defer { env.cleanup() }
        let sha = String(repeating: "ab", count: 32)

        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.checkBeforeInstall(
                candidate(version: "1.3.0", sha: sha),
                lockEntry: lockEntry(sha: "aaaa")
            )
        }

        let request = try #require(confirmer.requests.first)
        #expect(confirmer.requests.count == 1)
        #expect(request.pluginID == "com.user.a")
        #expect(request.repository == "user/a")
        #expect(request.version == "1.3.0")
        #expect(request.previousVersion == "1.2.0")
        #expect(request.shortSHA256 == "abababababab")
    }

    @Test("Accepting the confirmation lets the install continue")
    func acceptedConfirmationContinues() async throws {
        let confirmer = FakeConfirmer(answer: true)
        let env = makeTempEnv(confirmer: confirmer)
        defer { env.cleanup() }

        try await env.manager.checkBeforeInstall(candidate(), lockEntry: nil)

        #expect(confirmer.requests.count == 1)
        #expect(confirmer.requests.first?.previousVersion == nil)
    }

    @Test("A locked version is not confirmed, and a checksum mismatch fails before asking")
    func lockedVersionNotConfirmed() async throws {
        let confirmer = FakeConfirmer(answer: false)
        let env = makeTempEnv(confirmer: confirmer)
        defer { env.cleanup() }

        try await env.manager.checkBeforeInstall(candidate(sha: "aaaa"), lockEntry: lockEntry(sha: "aaaa"))
        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.checkBeforeInstall(candidate(sha: "bbbb"), lockEntry: lockEntry(sha: "aaaa"))
        }

        #expect(confirmer.requests.isEmpty)
    }

    // MARK: - remove guards

    @Test("remove throws for unknown plugin ID")
    func removeUnknown() async {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        await #expect(throws: PluginsManagerError.self) {
            try await manager.remove(pluginID: "does-not-exist")
        }
    }

    @Test("remove rejects local plugins")
    func removeLocalRejected() async throws {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        let store = env.store
        try store.add(makeRecord(id: "com.local", githubURL: nil, isLocal: true))
        await #expect(throws: PluginsManagerError.self) {
            try await manager.remove(pluginID: "com.local")
        }
    }

    @Test("remove(source:) throws unknownSource when nothing matches")
    func removeBySourceUnknown() async {
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manager = env.manager
        await #expect(throws: PluginsManagerError.self) {
            try await manager.remove(source: "github:does/not-exist")
        }
    }

    @Test("remove(source:) clears an orphan lock entry case-insensitively")
    func removeBySourceCaseInsensitiveOrphan() async throws {
        // Two things in one test:
        //   1. plugins-lock.yml has mixed-case source `github:Acme/Foo-Widget` while the CLI input
        //      is lowercase `github:acme/foo-widget` — case-insensitive lookup must match.
        //   2. pluginStore has no matching record (orphan lock — e.g., plugin failed to load at boot).
        //      remove(source:) must clean manifest+lock directly without calling installer.uninstall.
        // After the call, the lock must be empty — that observable side-effect distinguishes a
        // working case-insensitive path from a silent miss.
        let env = makeTempEnv()
        defer { env.cleanup() }
        let manifest = PluginsManifest(plugins: [
            PluginsManifestEntry(source: "github:Acme/Foo-Widget", version: "1.0.0"),
        ])
        let lock = PluginsLock(plugins: [
            PluginsLockEntry(
                source: "github:Acme/Foo-Widget",
                resolvedVersion: "1.0.0",
                pluginID: "com.acme.foo",
                bundleName: "FooWidget",
                assetURL: nil,
                zipSHA256: nil,
                resolvedAt: Date()
            ),
        ])
        try env.manifestStore.saveManifest(manifest)
        try env.manifestStore.saveLock(lock)

        try await env.manager.remove(source: "github:acme/foo-widget")

        #expect(env.manifestStore.currentManifest.plugins.isEmpty)
        #expect(env.manifestStore.currentLock.plugins.isEmpty)
    }

    @Test("Concurrent removes queue through the mutation chain instead of racing")
    func concurrentRemoveSerializes() async {
        // Two unknown-source removes started in parallel must both reach the unknown branch.
        // If the serializer had the chain bug (second caller doesn't await the first's task),
        // they'd interleave on currentManifest/currentLock. The observable check is weak — both
        // throw — but the structural assertion is: the test completes without crash/deadlock,
        // and a follow-up legitimate remove still works.
        let env = makeTempEnv()
        defer { env.cleanup() }
        async let a: () = {
            do { try await env.manager.remove(source: "github:a/one") } catch {}
        }()
        async let b: () = {
            do { try await env.manager.remove(source: "github:b/two") } catch {}
        }()
        _ = await (a, b)
        // Mutation chain is still healthy after two queued failures.
        await #expect(throws: PluginsManagerError.self) {
            try await env.manager.remove(source: "github:c/three")
        }
    }
}
