import AppKit
import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

/// Whole syncs and installs through the confirmation dialog.
@MainActor
struct PluginsInstallConfirmationTests {
    typealias Env = PluginsSyncEnv
    typealias Zip = PluginArchiveTestSupport

    private static let id = "com.test.weather"
    private static let source = "github:alice/weather"

    /// An app migrated from an older version: the plugin is installed and recorded, and the lock
    /// entry has no checksum yet.
    private func migratedEnv(confirm: Bool) throws -> Env {
        let env = try Env.make(confirm: confirm)
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/alice/weather"
        ))
        try Zip.writeInstalledBundle(id: Self.id, named: Self.id, in: env.pluginsDirectory)
        try env.write(
            manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")],
            lock: [Env.lockEntry(source: Self.source, version: "1.0.0", pluginID: Self.id, sha: nil)]
        )
        return env
    }

    private func bundleIdentity(_ env: Env) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: env.bundleURL(Self.id).path)[.systemFileNumber] as? Int
    }

    @Test("A migrated entry's first download is confirmed; declining changes nothing")
    func migratedEntryDeclined() async throws {
        let env = try migratedEnv(confirm: false)
        defer { env.cleanup() }
        // The release asset may have been replaced since the plugin was installed.
        let replaced = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: replaced)
        let lockBefore = try Data(contentsOf: env.lockURL)
        let registryBefore = try Data(contentsOf: env.pluginsDirectory.appendingPathComponent("registry.json"))
        let bundleBefore = try bundleIdentity(env)

        let result = try await env.manager.sync()

        #expect(env.confirmer.requests.map(\.pluginID) == [Self.id])
        #expect(env.confirmer.requests.first?.zipSHA256 == GitHubPluginInstaller.hexHash(of: replaced))
        #expect(result.declined == [Self.source])
        #expect(result.errors.isEmpty)
        #expect(result.summary == "1 declined")
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
        #expect(try Data(contentsOf: env.pluginsDirectory.appendingPathComponent("registry.json")) == registryBefore)
        #expect(try bundleIdentity(env) == bundleBefore)
    }

    @Test("Once approved, the recorded checksum lets the next sync go ahead without asking")
    func approvedThenSkipped() async throws {
        let env = try migratedEnv(confirm: true)
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)

        let first = try await env.manager.sync()
        #expect(first.updated == [Self.id])
        env.manifestStore.load()
        #expect(env.manifestStore.currentLock.plugins.first?.zipSHA256 == GitHubPluginInstaller.hexHash(of: zip))

        let second = try await env.manager.sync()
        #expect(second.skipped == [Self.id])
        #expect(env.confirmer.requests.count == 1)
    }

    @Test("A reinstall of the locked checksum is not confirmed; a deleted bundle comes back silently")
    func lockedReinstallNotConfirmed() async throws {
        let env = try Env.make(confirm: true)
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")])
        _ = try await env.manager.sync()
        #expect(env.confirmer.requests.count == 1)

        try FileManager.default.removeItem(at: env.bundleURL(Self.id))
        env.confirmer.answer = false
        let result = try await env.manager.sync()

        // Nothing was in its folder, so it counts as installed again.
        #expect(result.installed == [Self.id])
        #expect(env.confirmer.requests.count == 1)
        #expect(env.installedVersion(Self.id) == "1.0.0")
    }

    @Test("An edit to plugins.yml while the dialog is open stops the install after it")
    func editWhileDialogOpen() async throws {
        let env = try Env.make(confirm: true)
        defer { env.cleanup() }
        try env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x"))
        try env.write(manifest: [])
        let edited = Data("plugins: []\n# edited\n".utf8)
        let manifestURL = env.manifestURL
        env.confirmer.whileOpen = { try edited.write(to: manifestURL) }

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.add(source: Self.source, version: "1.0.0")
        }
        #expect(env.installedVersion(Self.id) == nil)
        #expect(env.store.plugins.isEmpty)
        #expect(try Data(contentsOf: env.manifestURL) == edited)
    }

    @Test("A local plugin with the same id appearing while the dialog is open is not replaced")
    func ownershipCheckedAfterDialog() async throws {
        let env = try Env.make(confirm: true)
        defer { env.cleanup() }
        try env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x"))
        try env.write(manifest: [])
        let store = env.store
        env.confirmer.whileOpen = {
            try store.add(PluginTestSupport.makeRecord(id: Self.id, version: "9.9.9", githubURL: nil, isLocal: true))
        }

        await #expect(throws: GitHubPluginError.self) {
            try await env.manager.add(source: Self.source, version: "1.0.0")
        }
        #expect(env.installedVersion(Self.id) == nil)
        #expect(env.store.record(forID: Self.id)?.isLocal == true)
    }

    @Test("`sbar plugins install` of a new repository asks in the app; declining places nothing")
    func ipcInstallDeclined() async throws {
        let env = try Env.make(confirm: false)
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(manifest: [])
        let manifestBefore = try Data(contentsOf: env.manifestURL)
        let lockBefore = try Data(contentsOf: env.lockURL)
        let handler = PluginsInstallCommandHandler(manager: env.manager)

        await #expect(throws: IPCError.self) {
            _ = try await handler.handle(.pluginsInstall(source: Self.source, version: nil))
        }

        let request = try #require(env.confirmer.requests.first)
        #expect(env.confirmer.requests.count == 1)
        #expect(request.pluginID == Self.id)
        #expect(request.repository == "alice/weather")
        #expect(request.zipSHA256 == GitHubPluginInstaller.hexHash(of: zip))
        #expect(try FileManager.default.contentsOfDirectory(atPath: env.pluginsDirectory.path)
            .filter { $0.hasSuffix(".statusplugin") }.isEmpty)
        #expect(env.store.plugins.isEmpty)
        #expect(try Data(contentsOf: env.manifestURL) == manifestBefore)
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
    }

    @Test("`sbar plugins sync` of a new plugins.yml entry asks in the app; declining places nothing")
    func ipcSyncDeclined() async throws {
        let env = try Env.make(confirm: false)
        defer { env.cleanup() }
        try env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x"))
        try env.write(manifest: [PluginsManifestEntry(source: Self.source, version: "latest")])

        let result = try await env.manager.sync()

        #expect(env.confirmer.requests.map(\.pluginID) == [Self.id])
        #expect(result.declined == [Self.source])
        #expect(env.installedVersion(Self.id) == nil)
        #expect(env.store.plugins.isEmpty)
    }

    @Test("The sync summary counts failures and declines and carries the first failure")
    func summaryIncludesFailures() {
        var result = PluginsSyncResult()
        #expect(result.summary == "Already up to date")
        result.installed = ["a"]
        result.errors = [
            (source: "github:x/y", message: "checksum differs"),
            (source: "github:x/z", message: "offline"),
        ]
        result.declined = ["github:x/w"]
        #expect(result.summary == "1 installed, 2 failed, 1 declined")
        #expect(result.summaryWithFirstError == "1 installed, 2 failed, 1 declined. github:x/y: checksum differs")
    }

    // MARK: - Restore and version changes

    /// A complete lock for weather 1.0.0, as plugins.yml and plugins-lock.yml copied to a new machine.
    private func lockedEnv(confirm: Bool, version: String = "1.0.0") throws -> (env: Env, zip: Data) {
        let env = try Env.make(confirm: confirm)
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x", version: version)
        env.client.publish(owner: "alice", repo: "weather", tag: version, zip: zip)
        try env.write(
            manifest: [PluginsManifestEntry(source: Self.source, version: version)],
            lock: [Env.lockEntry(
                source: Self.source, version: version, pluginID: Self.id,
                sha: GitHubPluginInstaller.hexHash(of: zip),
                assetURL: FakePluginHTTPClient.assetURL(owner: "alice", repo: "weather", tag: version)
            )]
        )
        return (env, zip)
    }

    @Test("A complete lock restores onto a machine with nothing installed without asking", arguments: [false, true])
    func freshMachineRestore(frozen: Bool) async throws {
        let (env, _) = try lockedEnv(confirm: false)
        defer { env.cleanup() }

        let result = try await env.manager.sync(frozen: frozen)

        #expect(result.installed == [Self.id])
        #expect(result.errors.isEmpty)
        #expect(env.confirmer.requests.isEmpty)
        #expect(env.installedVersion(Self.id) == "1.0.0")
    }

    @Test("Changing the installed version asks, even to a version the lock records", arguments: [false, true])
    func lockedVersionChangeAsks(frozen: Bool) async throws {
        let (env, _) = try lockedEnv(confirm: false, version: "2.0.0")
        defer { env.cleanup() }
        // 1.0.0 is installed; the lock (from another machine) records 2.0.0.
        try env.store.add(PluginTestSupport.makeRecord(
            id: Self.id, version: "1.0.0", githubURL: "https://github.com/alice/weather"
        ))
        try Zip.writeInstalledBundle(id: Self.id, named: Self.id, in: env.pluginsDirectory)
        let lockBefore = try Data(contentsOf: env.lockURL)

        let result = try await env.manager.sync(frozen: frozen)

        #expect(env.confirmer.requests.map(\.pluginID) == [Self.id])
        #expect(env.confirmer.requests.first?.previousVersion == "1.0.0")
        #expect(env.confirmer.requests.first?.version == "2.0.0")
        #expect(result.declined == [Self.source])
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(env.store.record(forID: Self.id)?.version == "1.0.0")
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
    }

    @Test("A frozen restore refuses a download that is not the locked plugin id")
    func frozenRefusesOtherPluginID() async throws {
        let env = try Env.make(confirm: true)
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: "com.test.other", folder: "x")
        env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(
            manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")],
            lock: [Env.lockEntry(
                source: Self.source, version: "1.0.0", pluginID: Self.id,
                sha: GitHubPluginInstaller.hexHash(of: zip),
                assetURL: FakePluginHTTPClient.assetURL(owner: "alice", repo: "weather", tag: "1.0.0")
            )]
        )

        let result = try await env.manager.sync(frozen: true)

        #expect(result.installed.isEmpty)
        #expect(result.errors.first?.message.contains("com.test.other") == true)
        #expect(env.store.plugins.isEmpty)
        #expect(env.confirmer.requests.isEmpty)
    }

    @Test("A frozen restore refuses an asset URL from another repository before downloading")
    func frozenRefusesForeignAssetURL() async throws {
        let env = try Env.make(confirm: true)
        defer { env.cleanup() }
        let zip = try Zip.makePluginZip(id: Self.id, folder: "x")
        env.client.publish(owner: "mallory", repo: "weather", tag: "1.0.0", zip: zip)
        try env.write(
            manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")],
            lock: [Env.lockEntry(
                source: Self.source, version: "1.0.0", pluginID: Self.id,
                sha: GitHubPluginInstaller.hexHash(of: zip),
                assetURL: FakePluginHTTPClient.assetURL(owner: "mallory", repo: "weather", tag: "1.0.0")
            )]
        )

        let result = try await env.manager.sync(frozen: true)

        #expect(result.errors.count == 1)
        #expect(env.client.requests.isEmpty)
        #expect(env.store.plugins.isEmpty)
    }

    // MARK: - Declines

    @Test("Declining a replacement keeps the plugin it replaces and its pin")
    func declinedReplacementKeepsOldPlugin() async throws {
        let (env, _) = try lockedEnv(confirm: true)
        defer { env.cleanup() }
        _ = try await env.manager.sync()
        // The source now points at a fork; the user declines it.
        env.confirmer.answer = false
        try env.client.publish(
            owner: "bob",
            repo: "weather",
            tag: "1.0.0",
            zip: Zip.makePluginZip(id: "com.bob.weather", folder: "x")
        )
        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: "github:bob/weather", version: "1.0.0"),
        ]))
        let lockBefore = try Data(contentsOf: env.lockURL)

        let result = try await env.manager.sync()

        #expect(result.declined == ["github:bob/weather"])
        #expect(result.uninstalled.isEmpty)
        #expect(result.postponedRemovals == [Self.id])
        #expect(result.summary == "1 declined, 1 removal(s) postponed")
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(env.store.record(forID: Self.id) != nil)
        #expect(try Data(contentsOf: env.lockURL) == lockBefore)
    }

    @Test("A sync that only declines does not create plugins-lock.yml")
    func declineOnlyWritesNoLock() async throws {
        let env = try Env.make(confirm: false)
        defer { env.cleanup() }
        try env.client.publish(owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x"))
        try env.write(manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")])
        try? FileManager.default.removeItem(at: env.lockURL)

        let result = try await env.manager.sync()

        #expect(result.declined == [Self.source])
        #expect(!FileManager.default.fileExists(atPath: env.lockURL.path))
    }

    // MARK: - Dialog

    @Test("The dialog says when it replaces a local plugin, which folder, and from which version")
    func dialogNamesReplacedLocalPlugin() {
        let candidate = InstallCandidate(
            pluginID: Self.id, owner: "alice", repo: "weather", version: "2.0.0", zipSHA256: String(repeating: "a", count: 64)
        )
        let replace = PluginInstallConfirmation(
            candidate: candidate, lockEntry: nil, installedVersion: "1.0.0", replacedLocalBundle: "dev.statusplugin"
        )
        #expect(replace.action == "Replace")
        #expect(replace.title == "Replace local plugin \(Self.id)?")
        #expect(replace.details.contains("Replaces: plugins/dev.statusplugin (local copy)"))
        #expect(replace.details.contains("Version: 1.0.0 (local) → 2.0.0"))

        let update = PluginInstallConfirmation(candidate: candidate, lockEntry: nil, installedVersion: "1.0.0")
        #expect(update.title == "Update plugin \(Self.id)?")
        #expect(update.details.contains("Version: 1.0.0 → 2.0.0"))
        #expect(!update.details.contains("local"))
    }

    @Test("Only the approve button within the time limit approves; Cancel is first and the default")
    func approvalNeedsSecondButtonInTime() {
        typealias Confirmer = AlertPluginInstallConfirmer
        #expect(Confirmer.isApproval(.alertSecondButtonReturn, elapsed: .seconds(5), timeout: 120))
        #expect(!Confirmer.isApproval(.alertFirstButtonReturn, elapsed: .seconds(5), timeout: 120))
        // The alert was closed by the timer (abortModal), or answered after the limit.
        #expect(!Confirmer.isApproval(.abort, elapsed: .seconds(120), timeout: 120))
        #expect(!Confirmer.isApproval(.alertSecondButtonReturn, elapsed: .seconds(121), timeout: 120))
    }
}
