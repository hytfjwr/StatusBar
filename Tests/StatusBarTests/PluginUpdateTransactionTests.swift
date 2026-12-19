import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

// MARK: - PluginUpdateTransactionTests

/// An install or update is kept only once its metadata is recorded and its new version loads.
/// Until then the previous bundle, registry record and lock entry can be put back, also after a
/// restart or a crash at any step, and also when recording the update fails. (The test bundles
/// never load: their dylib is only a Mach-O header.)
@MainActor
struct PluginUpdateTransactionTests {
    typealias Env = PluginsSyncEnv
    typealias Zip = PluginArchiveTestSupport

    private static let id = "com.test.weather"
    private static let source = "github:alice/weather"

    private struct Installed {
        let lockEntry: PluginsLockEntry
    }

    private struct LoadFailed: Error {}

    /// Install 1.0.0 through a sync, publish 2.0.0, and point plugins.yml at it.
    private func installVersion1(_ env: Env) async throws -> Installed {
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x")
        )
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "2.0.0",
            zip: Zip.makePluginZip(id: Self.id, folder: "x", version: "2.0.0")
        )
        try env.write(manifest: [PluginsManifestEntry(source: Self.source, version: "1.0.0")])
        _ = try await env.manager.sync()
        PluginUpdateBackups.shared.finishLoaded(env.bundleURL(Self.id))
        env.manifestStore.load()
        let entry = try #require(env.manifestStore.currentLock.entry(forSource: Self.source))
        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: Self.source, version: "2.0.0"),
        ]))
        return Installed(lockEntry: entry)
    }

    private static func lockEntry(configDirectory: URL) -> PluginsLockEntry? {
        let store = PluginsManifestStore(
            manifestURL: configDirectory.appendingPathComponent("plugins.yml"),
            lockURL: configDirectory.appendingPathComponent("plugins-lock.yml")
        )
        store.load()
        return store.currentLock.entry(forSource: source)
    }

    private func lockEntry(_ env: Env) -> PluginsLockEntry? {
        Self.lockEntry(configDirectory: env.dir)
    }

    private static func hiddenEntries(in pluginsDirectory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: pluginsDirectory.path)
            .filter { $0.hasPrefix(".") }
            .sorted()
    }

    private func hiddenEntries(_ env: Env) throws -> [String] {
        try Self.hiddenEntries(in: env.pluginsDirectory)
    }

    private func expectVersion1(_ env: Env, _ installed: Installed, store: PluginStore? = nil) throws {
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect((store ?? env.store).record(forID: Self.id)?.version == "1.0.0")
        #expect(PluginsLockEntry.sameResolution(lockEntry(env), installed.lockEntry))
        #expect(try hiddenEntries(env).isEmpty)
    }

    /// A new process: its own stores, and only what is on disk.
    private func restart(_ env: Env) -> PluginStore {
        let store = PluginStore(registryURL: env.pluginsDirectory.appendingPathComponent("registry.json"))
        let lockStore = PluginsManifestStore(manifestURL: env.manifestURL, lockURL: env.lockURL)
        lockStore.load()
        DylibPluginLoader.shared.loadAll(
            into: .shared, pluginsDirectory: env.pluginsDirectory, store: store, lockStore: lockStore
        )
        return store
    }

    // MARK: - Restart

    @Test("`sbar plugins sync`, then a restart: an update that does not load is undone at startup")
    func restartUndoesUpdateThatDoesNotLoad() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)

        // `sbar plugins sync` installs without loading.
        let result = try await env.manager.sync()
        #expect(result.updated == [Self.id])
        #expect(env.installedVersion(Self.id) == "2.0.0")
        #expect(lockEntry(env)?.resolvedVersion == "2.0.0")
        #expect(PluginUpdateBackups.shared.phase(for: env.bundleURL(Self.id)) == .metadataCommitted)
        let backup = PluginUpdateBackups.backupURL(for: env.bundleURL(Self.id))
        #expect(try hiddenEntries(env) == [backup.lastPathComponent, PendingPluginUpdateFile.name].sorted())
        let mode = try FileManager.default.attributesOfItem(
            atPath: PendingPluginUpdateFile.url(in: env.pluginsDirectory).path
        )[.posixPermissions]
        #expect(mode as? Int == 0o600)

        let store = restart(env)

        try expectVersion1(env, installed, store: store)
    }

    @Test("A record whose swap never happened is dropped, and cleanup keeps the backups still needed")
    func recoveryDropsUnswappedRecord() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        _ = try await env.manager.sync()
        let backup = PluginUpdateBackups.backupURL(for: env.bundleURL(Self.id))
        let unrelated = env.pluginsDirectory.appendingPathComponent(".other.statusplugin.previous")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)

        let store = PluginStore(registryURL: env.pluginsDirectory.appendingPathComponent("registry.json"))
        let lockStore = PluginsManifestStore(manifestURL: env.manifestURL, lockURL: env.lockURL)
        let kept = try #require(PluginUpdateBackups.shared.recoverPending(
            in: env.pluginsDirectory, store: store, lockStore: lockStore
        ))
        PluginUpdateBackups.removeLeftovers(in: env.pluginsDirectory, keeping: kept)
        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(!FileManager.default.fileExists(atPath: unrelated.path))

        // A crash after the record was written but before the swap: the backup was never made,
        // and the previous version is still in place.
        var pending = try PendingPluginUpdateFile.read(in: env.pluginsDirectory)
        pending[0].phase = .staged
        try PendingPluginUpdateFile.write(pending, in: env.pluginsDirectory)
        _ = try FileManager.default.replaceItemAt(env.bundleURL(Self.id), withItemAt: backup)
        _ = PluginUpdateBackups.shared.recoverPending(in: env.pluginsDirectory, store: store, lockStore: lockStore)
        #expect(try hiddenEntries(env).isEmpty)
        #expect(!PluginUpdateBackups.shared.hasBackup(for: env.bundleURL(Self.id)))
        #expect(env.installedVersion(Self.id) == "1.0.0")
    }

    @Test("An unreadable record keeps every backup, pauses changes and refuses to load the plugin")
    func unreadableJournalBlocks() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        _ = try await env.manager.sync()
        let journal = PendingPluginUpdateFile.url(in: env.pluginsDirectory)
        try Data("{ not json".utf8).write(to: journal)
        let backup = PluginUpdateBackups.backupURL(for: env.bundleURL(Self.id))

        let store = restart(env)

        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(try Data(contentsOf: journal) == Data("{ not json".utf8))
        #expect(DylibPluginLoader.shared.loadResults.first?.isSuccess == false)
        #expect(throws: PluginTransactionError.self) {
            try DylibPluginLoader.shared.load(bundleURL: env.bundleURL(Self.id), into: .shared)
        }
        await #expect(throws: PluginTransactionError.self) {
            try await env.manager.sync()
        }
        await #expect(throws: PluginTransactionError.self) {
            try await env.manager.remove(pluginID: Self.id)
        }
        #expect(store.record(forID: Self.id) != nil)
        #expect(env.installedVersion(Self.id) == "2.0.0")
        #expect(FileManager.default.fileExists(atPath: backup.path))
    }

    @Test("An install into a folder whose record an earlier run left is refused until recovery")
    func unrecoveredJournalRefusesInstall() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        _ = try await env.manager.sync()
        // The same files as seen by a process that has not run the startup recovery.
        let journal = try Data(contentsOf: PendingPluginUpdateFile.url(in: env.pluginsDirectory))
        let other = try Env.make()
        defer { other.cleanup() }
        try FileManager.default.createDirectory(at: other.pluginsDirectory, withIntermediateDirectories: true)
        try journal.write(to: PendingPluginUpdateFile.url(in: other.pluginsDirectory))
        try other.client.publish(
            owner: "bob",
            repo: "clock",
            tag: "1.0.0",
            zip: Zip.makePluginZip(id: "com.bob.clock", folder: "x")
        )
        try other.write(manifest: [])

        await #expect(throws: PluginTransactionError.self) {
            try await other.manager.add(source: "github:bob/clock", version: "1.0.0")
        }
        #expect(other.store.record(forID: "com.bob.clock") == nil)
    }

    // MARK: - Settling

    @Test("An approved update that fails to load gets its previous bundle, record and lock entry back")
    func approvedUpdateFailsToLoad() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        let result = try await env.manager.add(source: Self.source, version: "2.0.0")
        #expect(result.action == .updated)
        #expect(env.confirmer.requests.count == 2)

        let outcome = await env.manager.activate(result.record)

        guard case .rolledBack = outcome else {
            Issue.record("Expected the update to be rolled back, got \(outcome)")
            return
        }
        try expectVersion1(env, installed)
    }

    @Test("A loaded update is kept: the backup and the pending record go, the new lock entry stays")
    func loadedUpdateIsCommitted() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        _ = try await env.manager.sync()

        _ = try PluginUpdateBackups.shared.settle(env.bundleURL(Self.id)) {}

        #expect(env.installedVersion(Self.id) == "2.0.0")
        #expect(lockEntry(env)?.resolvedVersion == "2.0.0")
        #expect(try hiddenEntries(env).isEmpty)
    }

    @Test("A plain load never settles an update; one not recorded yet is refused")
    func plainLoadDoesNotSettle() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        let bundle = env.bundleURL(Self.id)
        var phases: [PluginTransactionPhase] = []
        PluginUpdateBackups.shared.setCheckpoint({ point in
            guard case let .recorded(phase?) = point, phase == .swapped else {
                return
            }
            // Mid-sync: the new bundle is in place, plugins-lock.yml does not have it yet.
            #expect(throws: PluginTransactionError.self) {
                try DylibPluginLoader.shared.load(bundleURL: bundle, into: .shared)
            }
            phases.append(phase)
        }, for: env.pluginsDirectory)
        defer { PluginUpdateBackups.shared.setCheckpoint(nil, for: env.pluginsDirectory) }

        _ = try await env.manager.sync()

        #expect(phases == [.swapped])
        // A failed plain load leaves the committed update pending.
        #expect(throws: (any Error).self) {
            try DylibPluginLoader.shared.load(bundleURL: bundle, into: .shared)
        }
        #expect(PluginUpdateBackups.shared.phase(for: bundle) == .metadataCommitted)
        #expect(env.installedVersion(Self.id) == "2.0.0")
    }

    @Test("Undoing an update keeps a lock entry the user changed meanwhile, and says so")
    func undoKeepsEditedLockEntry() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        _ = try await env.manager.sync()
        // The user pins 3.0.0 by hand before the update is tried.
        var lock = try #require(PluginsManifestStore.loadedLock(env))
        lock.plugins[0].resolvedVersion = "3.0.0"
        lock.plugins[0].zipSHA256 = String(repeating: "c", count: 64)
        try env.manifestStore.saveLock(lock)

        let outcome = PluginUpdateBackups.shared.rollBack(env.bundleURL(Self.id))

        guard case .restored(_, lockConflict: true) = outcome else {
            Issue.record("Unexpected outcome: \(outcome)")
            return
        }
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(env.store.record(forID: Self.id)?.version == "1.0.0")
        #expect(lockEntry(env)?.resolvedVersion == "3.0.0")
    }

    @Test("A restore whose metadata keeps failing stays pending and blocks the plugin until it finishes")
    func repeatedRestoreFailureBlocks() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        _ = try await env.manager.sync()
        let bundle = env.bundleURL(Self.id)
        // plugins-lock.yml cannot be read, so its entry cannot be put back.
        let lockData = try Data(contentsOf: env.lockURL)
        try Data("plugins: [not-a-list".utf8).write(to: env.lockURL)
        env.manifestStore.load()

        for _ in 0 ..< 2 {
            guard case .failed = PluginUpdateBackups.shared.rollBack(bundle) else {
                Issue.record("The restore should fail while the lock cannot be read")
                return
            }
            #expect(PluginUpdateBackups.shared.phase(for: bundle) == .rollingBack)
            #expect(throws: PluginTransactionError.self) {
                try DylibPluginLoader.shared.load(bundleURL: bundle, into: .shared)
            }
        }
        #expect(env.installedVersion(Self.id) == "1.0.0")

        try lockData.write(to: env.lockURL)
        guard case .restored = PluginUpdateBackups.shared.rollBack(bundle) else {
            Issue.record("The restore did not finish once the lock could be read")
            return
        }
        try expectVersion1(env, installed)
    }

    @Test("An update whose bundle went missing is put back from its backup when it does not load")
    func missingDestinationIsRestored() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        _ = try await env.manager.sync()
        try FileManager.default.removeItem(at: env.bundleURL(Self.id))

        let store = restart(env)

        try expectVersion1(env, installed, store: store)
    }

    /// Rewrite the phase in `.pending-updates.json`, as a crash after writing it would leave it.
    private func setJournalPhase(_ phase: PluginTransactionPhase, _ env: Env) throws {
        var pending = try PendingPluginUpdateFile.read(in: env.pluginsDirectory)
        pending[0].phase = phase
        try PendingPluginUpdateFile.write(pending, in: env.pluginsDirectory)
    }

    @Test("A loaded update whose bundle went missing before its backup was deleted gets the backup back")
    func loadedReplayRestoresMissingDestination() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        _ = try await env.manager.sync()
        try setJournalPhase(.loaded, env)
        try FileManager.default.removeItem(at: env.bundleURL(Self.id))

        let store = restart(env)

        try expectVersion1(env, installed, store: store)
    }

    @Test("A loaded update whose bundle is missing keeps its record and backup when the restore fails")
    func loadedReplayKeepsBackupWhenRestoreFails() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        _ = try await env.manager.sync()
        try setJournalPhase(.loaded, env)
        try FileManager.default.removeItem(at: env.bundleURL(Self.id))
        let backup = PluginUpdateBackups.backupURL(for: env.bundleURL(Self.id))
        let fm = FileManager.default
        // Nothing in the plugins folder can be moved or written.
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: env.pluginsDirectory.path)
        let kept: Set<String>?
        do {
            defer { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: env.pluginsDirectory.path) }
            kept = PluginUpdateBackups.shared.recoverPending(
                in: env.pluginsDirectory,
                store: PluginStore(registryURL: env.pluginsDirectory.appendingPathComponent("registry.json")),
                lockStore: PluginsManifestStore(manifestURL: env.manifestURL, lockURL: env.lockURL)
            )
        }

        #expect(kept == [backup.lastPathComponent])
        #expect(fm.fileExists(atPath: backup.path))
        #expect(try PendingPluginUpdateFile.read(in: env.pluginsDirectory).map(\.phase) == [.loaded])
        #expect(PluginUpdateBackups.shared.recoveryFailures(in: env.pluginsDirectory).count == 1)

        // Once the folder can be written again, the next startup puts the previous version back.
        let store = restart(env)
        try expectVersion1(env, installed, store: store)
    }

    /// The first attempt records that it is undoing the update, then finds no backup. Before, the
    /// second attempt took the missing backup as already moved back and restored the previous
    /// record and lock entry around the new bundle.
    @Test(
        "An update whose backup is gone is never taken as undone while the new version is in place",
        arguments: [PluginTransactionPhase.swapped, .rollingBack, .staged]
    )
    func missingBackupBlocksPlugin(phase: PluginTransactionPhase) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        _ = try await env.manager.sync()
        try setJournalPhase(phase, env)
        let bundle = env.bundleURL(Self.id)
        try FileManager.default.removeItem(at: PluginUpdateBackups.backupURL(for: bundle))

        for _ in 0 ..< 2 {
            let store = restart(env)

            #expect(env.installedVersion(Self.id) == "2.0.0")
            #expect(store.record(forID: Self.id)?.version == "2.0.0")
            #expect(lockEntry(env)?.resolvedVersion == "2.0.0")
            #expect(try PendingPluginUpdateFile.read(in: env.pluginsDirectory).map(\.pluginID) == [Self.id])
            let failures = PluginUpdateBackups.shared.recoveryFailures(in: env.pluginsDirectory)
            #expect(failures == [
                "\(Self.id): \(PluginTransactionError.previousVersionMissing(Self.id).localizedDescription)",
            ])
            #expect(throws: PluginTransactionError.self) {
                try DylibPluginLoader.shared.load(bundleURL: bundle, into: .shared)
            }
        }
    }

    // MARK: - Recording failures

    @Test("When plugins-lock.yml cannot be written, an approved update is undone", arguments: [false, true])
    func lockSaveFailureUndoesUpdate(viaAdd: Bool) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        // The config folder turns read-only during the download: the lock cannot be replaced.
        let dir = env.dir
        env.client.onFetch { url in
            if url.absoluteString.hasSuffix(".zip") {
                try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
            }
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        await #expect(throws: (any Error).self) {
            if viaAdd {
                try await env.manager.add(source: Self.source, version: "2.0.0")
            } else {
                _ = try await env.manager.sync()
            }
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try expectVersion1(env, installed)
    }

    @Test("When plugins-lock.yml cannot be written, a first install is removed")
    func lockSaveFailureRemovesFirstInstall() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x")
        )
        try env.write(manifest: [])
        let dir = env.dir
        env.client.onFetch { url in
            if url.absoluteString.hasSuffix(".zip") {
                try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
            }
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }

        await #expect(throws: (any Error).self) {
            try await env.manager.add(source: Self.source, version: "1.0.0")
        }

        #expect(env.installedVersion(Self.id) == nil)
        #expect(env.store.record(forID: Self.id) == nil)
        #expect(lockEntry(env) == nil)
        #expect(try hiddenEntries(env).isEmpty)
    }

    @Test("Installed or updated follows what was placed, not whether the lock had an entry")
    func outcomeFollowsPlacement() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: Self.source, version: "1.0.0"),
        ]))
        // The lock has an entry, the bundle is gone: a first placement.
        try FileManager.default.removeItem(at: env.bundleURL(Self.id))
        let restored = try await env.manager.sync()
        #expect(restored.installed == [Self.id])
        #expect(restored.updated.isEmpty)

        // The bundle is there, the lock has no entry: it replaces the bundle.
        try env.manifestStore.saveLock(.empty)
        let replaced = try await env.manager.sync()
        #expect(replaced.updated == [Self.id])
        #expect(replaced.installed.isEmpty)
    }

    // MARK: - The mutation queue

    @Test("Turning a plugin on waits for a sync in progress, which then fails to record its install")
    func enableWaitsForSync() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let installed = try await installVersion1(env)
        // weather 2.0.0 is placed but not loaded while the plugin is turned off.
        _ = try await env.manager.setEnabled(false, pluginID: Self.id)
        _ = try await env.manager.sync()
        #expect(PluginUpdateBackups.shared.phase(for: env.bundleURL(Self.id)) == .metadataCommitted)

        // A second plugin is added; the user turns weather on while its dialog is open.
        try env.client.publish(
            owner: "bob",
            repo: "clock",
            tag: "1.0.0",
            zip: Zip.makePluginZip(id: "com.bob.clock", folder: "x")
        )
        var enable: Task<PluginActivation?, any Error>?
        env.confirmer.whileOpen = {
            enable = Task { try await env.manager.setEnabled(true, pluginID: Self.id) }
        }
        var enabledDuringSync: [Bool] = []
        var syncDone = false
        let lockURL = env.lockURL
        let store = env.store
        PluginUpdateBackups.shared.setCheckpoint({ point in
            if !syncDone {
                enabledDuringSync.append(store.record(forID: Self.id)?.enabled ?? true)
            }
            // The clock's entry is dropped when the failed sync has undone it; what follows is
            // weather being turned on.
            if case .recorded(nil) = point {
                syncDone = true
            }
            // The user edits plugins-lock.yml once the clock is placed: recording it fails.
            if case .recorded(.swapped) = point, let handle = try? FileHandle(forWritingTo: lockURL) {
                handle.seekToEndOfFile()
                handle.write(Data("# edited\n".utf8))
                try? handle.close()
            }
        }, for: env.pluginsDirectory)
        defer { PluginUpdateBackups.shared.setCheckpoint(nil, for: env.pluginsDirectory) }
        try env.manifestStore.saveManifest(PluginsManifest(plugins: [
            PluginsManifestEntry(source: Self.source, version: "2.0.0"),
            PluginsManifestEntry(source: "github:bob/clock", version: "1.0.0"),
        ]))

        await #expect(throws: PluginsManifestError.self) {
            try await env.manager.sync()
        }
        let activation = try await #require(enable).value

        #expect(!enabledDuringSync.isEmpty)
        #expect(!enabledDuringSync.contains(true))
        // The clock's install was undone before weather was loaded, whose update then failed to
        // load and was undone too.
        #expect(env.store.record(forID: "com.bob.clock") == nil)
        #expect(!FileManager.default.fileExists(atPath: env.bundleURL("com.bob.clock").path))
        guard case .rolledBack = activation else {
            Issue.record("Unexpected activation: \(String(describing: activation))")
            return
        }
        #expect(env.store.record(forID: Self.id)?.enabled == true)
        #expect(env.installedVersion(Self.id) == "1.0.0")
        #expect(PluginsLockEntry.sameResolution(lockEntry(env), installed.lockEntry))
    }

    // MARK: - Crashes

    /// What a copy of the files taken at a checkpoint should recover to.
    private struct Snapshot {
        let directory: URL
        /// The phase on disk when it was taken (nil: no entry).
        let phase: PluginTransactionPhase?
        /// Taken after the entry was dropped by a finished (true) or an undone (false) update.
        let afterFinish: Bool
        /// A first install, which is kept when its metadata is committed even if it does not load.
        let firstInstall: Bool

        func expectsNew(whenLoading loads: Bool) -> Bool {
            switch phase {
            case nil:
                afterFinish
            case .loaded:
                true
            case .metadataCommitted:
                loads || firstInstall
            case .restored?,
                 .rollingBack?,
                 .staged?,
                 .swapped?:
                false
            }
        }
    }

    /// Copy the whole config folder (plugins, registry, plugins.yml, lock) at every checkpoint.
    private func recordSnapshots(
        _ env: Env,
        into root: URL,
        finishing: Bool,
        firstInstall: Bool = false
    ) -> () -> [Snapshot] {
        var snapshots: [Snapshot] = []
        var phase: PluginTransactionPhase? = PluginUpdateBackups.shared.phase(for: env.bundleURL(Self.id))
        let dir = env.dir
        PluginUpdateBackups.shared.setCheckpoint({ point in
            switch point {
            case let .recorded(recorded):
                phase = recorded
            case .bundleMoved,
                 .willRecord:
                break
            }
            for copy in ["loads", "fails"] {
                let target = root.appendingPathComponent("\(snapshots.count)-\(copy)")
                try? FileManager.default.copyItem(at: dir, to: target)
            }
            snapshots.append(Snapshot(
                directory: root.appendingPathComponent("\(snapshots.count)"), phase: phase,
                afterFinish: finishing, firstInstall: firstInstall
            ))
        }, for: env.pluginsDirectory)
        return { snapshots }
    }

    /// Start a new process on the copy: recover, then load the plugin (succeeding or not).
    private func recover(_ configDirectory: URL, loads: Bool) throws -> (bundle: String?, record: String?, lock: String?) {
        let plugins = configDirectory.appendingPathComponent("plugins")
        let store = PluginStore(registryURL: plugins.appendingPathComponent("registry.json"))
        try store.load()
        let lockStore = PluginsManifestStore(
            manifestURL: configDirectory.appendingPathComponent("plugins.yml"),
            lockURL: configDirectory.appendingPathComponent("plugins-lock.yml")
        )
        lockStore.load()
        let backups = PluginUpdateBackups.shared
        let kept = try #require(backups.recoverPending(in: plugins, store: store, lockStore: lockStore))
        PluginUpdateBackups.removeLeftovers(in: plugins, keeping: kept)
        let bundle = plugins.appendingPathComponent("\(Self.id).statusplugin")
        _ = try? backups.settle(bundle) {
            if !loads {
                throw LoadFailed()
            }
        }
        // Running the recovery again changes nothing.
        _ = backups.recoverPending(in: plugins, store: store, lockStore: lockStore)
        #expect(try Self.hiddenEntries(in: plugins).isEmpty)
        let version = (try? Data(contentsOf: bundle.appendingPathComponent("manifest.json")))
            .flatMap { try? JSONDecoder().decode(DylibPluginManifest.self, from: $0) }?.version
        return (version, store.record(forID: Self.id)?.version, Self.lockEntry(configDirectory: configDirectory)?.resolvedVersion)
    }

    private func expectRecoveries(_ snapshots: [Snapshot], old: String?, new: String) throws {
        #expect(snapshots.count > 5)
        for snapshot in snapshots {
            for loads in [true, false] {
                let copy = URL(fileURLWithPath: snapshot.directory.path + (loads ? "-loads" : "-fails"))
                let state = try recover(copy, loads: loads)
                let expected = snapshot.expectsNew(whenLoading: loads) ? new : old
                #expect(
                    state.bundle == expected && state.record == expected && state.lock == expected,
                    "\(snapshot.directory.lastPathComponent) at \(String(describing: snapshot.phase)): \(state)"
                )
            }
        }
    }

    @Test("A crash at any step of an update and of its settling recovers to one whole version", arguments: [false, true])
    func crashDuringUpdate(finishing: Bool) async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        _ = try await installVersion1(env)
        let root = env.dir.deletingLastPathComponent().appendingPathComponent("snapshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshots = recordSnapshots(env, into: root, finishing: finishing)
        defer { PluginUpdateBackups.shared.setCheckpoint(nil, for: env.pluginsDirectory) }
        _ = try await env.manager.sync()
        if finishing {
            _ = try PluginUpdateBackups.shared.settle(env.bundleURL(Self.id)) {}
        } else {
            _ = PluginUpdateBackups.shared.rollBack(env.bundleURL(Self.id))
        }
        PluginUpdateBackups.shared.setCheckpoint(nil, for: env.pluginsDirectory)

        try expectRecoveries(snapshots(), old: "1.0.0", new: "2.0.0")
    }

    @Test("A crash at any step of a first install recovers to the plugin installed or not at all")
    func crashDuringFirstInstall() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "1.0.0", zip: Zip.makePluginZip(id: Self.id, folder: "x")
        )
        try env.write(manifest: [])
        let root = env.dir.deletingLastPathComponent().appendingPathComponent("snapshots-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let snapshots = recordSnapshots(env, into: root, finishing: false, firstInstall: true)
        defer { PluginUpdateBackups.shared.setCheckpoint(nil, for: env.pluginsDirectory) }
        _ = try await env.manager.add(source: Self.source, version: "1.0.0")
        _ = PluginUpdateBackups.shared.rollBack(env.bundleURL(Self.id))
        PluginUpdateBackups.shared.setCheckpoint(nil, for: env.pluginsDirectory)

        try expectRecoveries(snapshots(), old: nil, new: "1.0.0")
    }
}

private extension PluginsManifestStore {
    /// plugins-lock.yml of a test environment, read from disk.
    static func loadedLock(_ env: PluginsSyncEnv) -> PluginsLock? {
        let store = PluginsManifestStore(manifestURL: env.manifestURL, lockURL: env.lockURL)
        store.load()
        return store.currentLock
    }
}
