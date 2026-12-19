import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

@MainActor
struct GitHubPluginInstallerUpdateTests {
    typealias Support = PluginArchiveTestSupport

    private static let pluginID = "com.test.alpha"

    private func bundleURL(in env: Support.InstallerEnv) -> URL {
        env.pluginsDirectory.appendingPathComponent("\(Self.pluginID).statusplugin")
    }

    private func installedVersion(at bundleURL: URL) throws -> String {
        let data = try Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
        return try JSONDecoder().decode(DylibPluginManifest.self, from: data).version
    }

    private func hiddenEntries(in env: Support.InstallerEnv) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: env.pluginsDirectory.path)
            .filter { $0.hasPrefix(".") }
            .sorted()
    }

    /// Install 1.0.0 and settle it, as if it had loaded.
    private func installVersion1(_ env: Support.InstallerEnv) async throws {
        _ = try await env.install(Support.makePluginZip(id: Self.pluginID, folder: "x"), version: "1.0.0")
        PluginUpdateBackups.shared.finishLoaded(bundleURL(in: env))
    }

    /// Install 1.0.0, then update to `version`.
    private func installThenUpdate(_ env: Support.InstallerEnv, to version: String = "2.0.0") async throws {
        try await installVersion1(env)
        _ = try await env.install(
            Support.makePluginZip(id: Self.pluginID, folder: "x", version: version), version: version
        )
    }

    @Test("An update swaps the new bundle in and keeps the old one until it loads")
    func updateKeepsBackup() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)

        let bundle = bundleURL(in: env)
        #expect(try installedVersion(at: bundle) == "2.0.0")
        let backup = PluginUpdateBackups.backupURL(for: bundle)
        #expect(try installedVersion(at: backup) == "1.0.0")
        // The backup is recorded on disk too, so a restart cannot lose it.
        #expect(try hiddenEntries(in: env) == [backup.lastPathComponent, PendingPluginUpdateFile.name].sorted())

        PluginUpdateBackups.shared.finishLoaded(bundle)
        #expect(try hiddenEntries(in: env).isEmpty)
        #expect(try installedVersion(at: bundle) == "2.0.0")
    }

    @Test("An update keeps the plugin's own data files from the old bundle, as private as they were")
    func updateCarriesDataFiles() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        let fm = FileManager.default
        try await installVersion1(env)
        let old = bundleURL(in: env)
        func write(_ data: Data, _ name: String, mode: Int) throws {
            try data.write(to: old.appendingPathComponent(name))
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: old.appendingPathComponent(name).path)
        }
        let config = Data(#"{"actions":["lock"]}"#.utf8)
        try write(config, "config.json", mode: 0o600)
        try write(Data("#!/bin/sh\n".utf8), "run.sh", mode: 0o755)
        try write(Support.machOHeader, "extra.dylib", mode: 0o644)
        try write(Support.machOHeader + Data("x".utf8), "blob.bin", mode: 0o644)
        try write(Data(count: GitHubPluginInstaller.maxCarriedFileBytes), "large.json", mode: 0o644)
        try fm.createSymbolicLink(atPath: old.appendingPathComponent("link.json").path, withDestinationPath: "/etc/hosts")
        try fm.createDirectory(at: old.appendingPathComponent("cache"), withIntermediateDirectories: false)

        _ = try await env.install(
            Support.makePluginZip(id: Self.pluginID, folder: "x", version: "2.0.0"), version: "2.0.0"
        )

        let new = bundleURL(in: env)
        #expect(try installedVersion(at: new) == "2.0.0")
        #expect(try Data(contentsOf: new.appendingPathComponent("config.json")) == config)
        let mode = try fm.attributesOfItem(atPath: new.appendingPathComponent("config.json").path)[.posixPermissions]
        #expect(mode as? Int == 0o600)
        #expect(try fm.contentsOfDirectory(atPath: new.path).sorted()
            == ["config.json", "large.json", "manifest.json", "plugin.dylib"])
    }

    @Test("Entries that are not data files are named as left behind")
    func carryOverNamesWhatItLeaves() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let fm = FileManager.default
        let old = temp.url.appendingPathComponent("old")
        let new = temp.url.appendingPathComponent("new")
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try fm.createDirectory(at: new, withIntermediateDirectories: false)
        try Data("{}".utf8).write(to: old.appendingPathComponent("config.json"))
        try Data("#!/bin/sh\n".utf8).write(to: old.appendingPathComponent("run.sh"))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: old.appendingPathComponent("run.sh").path)
        try fm.createDirectory(at: old.appendingPathComponent("cache"), withIntermediateDirectories: false)
        try fm.createSymbolicLink(atPath: old.appendingPathComponent("link.json").path, withDestinationPath: "/etc/hosts")

        let left = try GitHubPluginInstaller.carryOverDataFiles(from: old, into: new)

        #expect(left == ["cache", "link.json", "run.sh"])
        #expect(try fm.contentsOfDirectory(atPath: new.path) == ["config.json"])
    }

    @Test("A data file over the limit fails the update instead of being dropped")
    func tooLargeDataFileFailsUpdate() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installVersion1(env)
        let big = bundleURL(in: env).appendingPathComponent("config.json")
        try Data(count: GitHubPluginInstaller.maxCarriedFileBytes + 1).write(to: big)

        let error = await #expect(throws: PluginUpdateError.self) {
            try await env.install(
                Support.makePluginZip(id: Self.pluginID, folder: "x", version: "2.0.0"), version: "2.0.0"
            )
        }

        guard case .dataFileTooLarge(name: "config.json", limit: _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try installedVersion(at: bundleURL(in: env)) == "1.0.0")
        #expect(FileManager.default.fileExists(atPath: big.path))
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
    }

    @Test("An installed bundle that is a symbolic link is not read through")
    func carryOverRefusesLinkedBundle() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let fm = FileManager.default
        let elsewhere = temp.url.appendingPathComponent("elsewhere")
        let new = temp.url.appendingPathComponent("new")
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        try fm.createDirectory(at: new, withIntermediateDirectories: false)
        try Data("secret".utf8).write(to: elsewhere.appendingPathComponent("config.json"))
        let linked = temp.url.appendingPathComponent("old.statusplugin")
        try fm.createSymbolicLink(at: linked, withDestinationURL: elsewhere)

        #expect(throws: PluginLoadError.self) {
            try GitHubPluginInstaller.carryOverDataFiles(from: linked, into: new)
        }
        #expect(try fm.contentsOfDirectory(atPath: new.path).isEmpty)
    }

    @Test("A data file the new bundle ships itself is not replaced by the old one")
    func updateKeepsNewBundleFiles() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let old = temp.url.appendingPathComponent("old")
        let new = temp.url.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false)
        try Data("old".utf8).write(to: old.appendingPathComponent("defaults.json"))
        try Data("new".utf8).write(to: new.appendingPathComponent("defaults.json"))

        let left = try GitHubPluginInstaller.carryOverDataFiles(from: old, into: new)

        #expect(left.isEmpty)
        #expect(try Data(contentsOf: new.appendingPathComponent("defaults.json")) == Data("new".utf8))
    }

    @Test("An update that fails validation leaves the installed version untouched")
    func invalidUpdateKeepsOldVersion() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installVersion1(env)

        let badZip = try Support.makeZip(files: [
            "x.statusplugin/manifest.json": Support.manifestData(id: Self.pluginID, version: "2.0.0"),
            "x.statusplugin/plugin.dylib": Support.machOHeader,
            "x.statusplugin/extra.dylib": Support.machOHeader,
        ])
        await #expect(throws: PluginLoadError.self) { _ = try await env.install(badZip, version: "2.0.0") }

        #expect(try installedVersion(at: bundleURL(in: env)) == "1.0.0")
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        #expect(try hiddenEntries(in: env).isEmpty)
    }

    @Test("An update whose StatusBarKit version does not parse leaves the installed version untouched")
    func unparseableKitVersionKeepsOldVersion() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installVersion1(env)
        let manifest = try JSONEncoder().encode(DylibPluginManifest(
            id: Self.pluginID, name: "Test Plugin", version: "2.0.0",
            statusBarKitVersion: "1.0.0-beta", swiftVersion: "6.2"
        ))
        let update = try Support.makeZip(files: [
            "x.statusplugin/manifest.json": manifest,
            "x.statusplugin/plugin.dylib": Support.machOHeader,
        ])

        await #expect(throws: PluginCompatibilityError.unreadablePluginVersion("1.0.0-beta")) {
            _ = try await env.install(update, version: "2.0.0")
        }

        #expect(try installedVersion(at: bundleURL(in: env)) == "1.0.0")
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        #expect(try hiddenEntries(in: env).isEmpty)
    }

    @Test("When the updated bundle fails to load, the old bundle and record come back")
    func failedLoadRestoresOldVersion() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)
        #expect(env.store.record(forID: Self.pluginID)?.version == "2.0.0")

        // The fixture's plugin.dylib is only a Mach-O header, so dlopen fails.
        let bundle = bundleURL(in: env)
        let error = #expect(throws: PluginUpdateError.self) {
            try DylibPluginLoader.shared.loadSettlingUpdate(bundleURL: bundle, into: WidgetRegistry.shared)
        }
        guard case .rolledBack(pluginID: Self.pluginID, reason: _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }

        #expect(try installedVersion(at: bundle) == "1.0.0")
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        #expect(!PluginUpdateBackups.shared.hasBackup(for: bundle))
        #expect(try hiddenEntries(in: env).isEmpty)
    }

    @Test("A failed hot reload restores the old version")
    func failedReloadRestoresOldVersion() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)

        let bundle = bundleURL(in: env)
        #expect(throws: PluginUpdateError.self) {
            try DylibPluginLoader.shared.reload(pluginID: Self.pluginID, bundleURL: bundle, into: WidgetRegistry.shared)
        }

        #expect(try installedVersion(at: bundle) == "1.0.0")
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        #expect(try hiddenEntries(in: env).isEmpty)
    }

    @Test("A second update before a load keeps the first backup, the version that last ran")
    func secondUpdateKeepsFirstBackup() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)
        _ = try await env.install(Support.makePluginZip(id: Self.pluginID, folder: "x", version: "3.0.0"), version: "3.0.0")

        let bundle = bundleURL(in: env)
        #expect(try installedVersion(at: bundle) == "3.0.0")
        #expect(try installedVersion(at: PluginUpdateBackups.backupURL(for: bundle)) == "1.0.0")

        guard case .restored = PluginUpdateBackups.shared.rollBack(bundle) else {
            Issue.record("The first backup was not restored")
            return
        }
        #expect(try installedVersion(at: bundle) == "1.0.0")
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
    }

    @Test("When the registry cannot be written, the update is undone")
    func registryFailureRestoresOldVersion() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installVersion1(env)

        // Turn registry.json into a non-empty directory so saving the new record fails.
        let fm = FileManager.default
        let registry = env.pluginsDirectory.appendingPathComponent("registry.json")
        try fm.removeItem(at: registry)
        try fm.createDirectory(at: registry, withIntermediateDirectories: false)
        try Data().write(to: registry.appendingPathComponent("blocker"))

        // Putting the old record back cannot be saved either, so the failure says so.
        await #expect(throws: PluginUpdateError.self) {
            _ = try await env.install(
                Support.makePluginZip(id: Self.pluginID, folder: "x", version: "2.0.0"), version: "2.0.0"
            )
        }
        let bundle = bundleURL(in: env)
        #expect(try installedVersion(at: bundle) == "1.0.0")
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        // Until the record is saved, the restore is still pending, on disk as well.
        #expect(try hiddenEntries(in: env) == [PendingPluginUpdateFile.name])
        #expect(PluginUpdateBackups.shared.hasBackup(for: bundle))
        try fm.removeItem(at: registry)
        guard case .restored = PluginUpdateBackups.shared.rollBack(bundle) else {
            Issue.record("The restore did not finish once the registry could be written")
            return
        }
        #expect(!PluginUpdateBackups.shared.hasBackup(for: bundle))
        #expect(try hiddenEntries(in: env).isEmpty)
    }

    @Test("Activating an update that does not load reports the rollback and the version kept")
    func activateReportsRollback() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)

        let outcome = DylibPluginLoader.shared.activate(
            pluginID: Self.pluginID, bundleURL: bundleURL(in: env), enabled: true, into: WidgetRegistry.shared
        )
        // It was not running before, so the restored version is on disk but not loaded.
        guard case .rolledBack(_, previousRunning: false) = outcome else {
            Issue.record("Unexpected outcome: \(outcome)")
            return
        }
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        #expect(try installedVersion(at: bundleURL(in: env)) == "1.0.0")
        let message = outcome.failureMessage(name: "Weather", newVersion: "2.0.0", previousVersion: "1.0.0")
        #expect(message?.hasSuffix("Weather v1.0.0 is installed but not running.") == true)
    }

    @Test("A plugin that is turned off is not loaded after an update, and the update stays pending")
    func activateLeavesDisabledPluginUnloaded() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)

        let outcome = DylibPluginLoader.shared.activate(
            pluginID: Self.pluginID, bundleURL: bundleURL(in: env), enabled: false, into: WidgetRegistry.shared
        )

        guard case .disabled = outcome else {
            Issue.record("Unexpected outcome: \(outcome)")
            return
        }
        #expect(outcome.failureMessage(name: "Weather", newVersion: "2.0.0", previousVersion: nil) == nil)
        #expect(try installedVersion(at: bundleURL(in: env)) == "2.0.0")
        #expect(PluginUpdateBackups.shared.hasBackup(for: bundleURL(in: env)))
    }

    @Test("Activating a first install that does not load reports a failure and keeps it")
    func activateReportsFailedFirstInstall() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        _ = try await env.install(Support.makePluginZip(id: Self.pluginID, folder: "x"), version: "1.0.0")

        let outcome = DylibPluginLoader.shared.activate(
            pluginID: Self.pluginID, bundleURL: bundleURL(in: env), enabled: true, into: WidgetRegistry.shared
        )
        guard case .failed = outcome else {
            Issue.record("Unexpected outcome: \(outcome)")
            return
        }
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        // Kept and settled: there is no earlier version to go back to.
        #expect(try installedVersion(at: bundleURL(in: env)) == "1.0.0")
        #expect(!PluginUpdateBackups.shared.hasBackup(for: bundleURL(in: env)))
        let message = outcome.failureMessage(name: "Weather", newVersion: "1.0.0", previousVersion: "1.0.0")
        #expect(message?.hasPrefix("Weather v1.0.0 was installed but could not be loaded: ") == true)
    }

    @Test("A restore that fails keeps the backup until a later attempt finishes it")
    func failedRestoreKeepsBackup() async throws {
        let env = try Support.makeInstallerEnv()
        defer { env.cleanup() }
        try await installThenUpdate(env)
        let bundle = bundleURL(in: env)

        // Registry writes fail while registry.json is a non-empty directory.
        let fm = FileManager.default
        let registry = env.pluginsDirectory.appendingPathComponent("registry.json")
        let saved = try Data(contentsOf: registry)
        try fm.removeItem(at: registry)
        try fm.createDirectory(at: registry, withIntermediateDirectories: false)
        try Data().write(to: registry.appendingPathComponent("blocker"))

        let error = #expect(throws: PluginUpdateError.self) {
            try DylibPluginLoader.shared.loadSettlingUpdate(bundleURL: bundle, into: WidgetRegistry.shared)
        }
        guard case .restoreFailed(pluginID: Self.pluginID, reason: _, restoreError: _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(PluginUpdateBackups.shared.hasBackup(for: bundle))
        // The old bundle is already back; only its record is missing.
        #expect(try installedVersion(at: bundle) == "1.0.0")

        try fm.removeItem(at: registry)
        try saved.write(to: registry)
        guard case .restored = PluginUpdateBackups.shared.rollBack(bundle) else {
            Issue.record("The second attempt did not restore")
            return
        }
        #expect(env.store.record(forID: Self.pluginID)?.version == "1.0.0")
        #expect(!PluginUpdateBackups.shared.hasBackup(for: bundle))
    }

    @Test("Startup removes the installer's staging folders and backups, and nothing else")
    func removesLeftovers() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let fm = FileManager.default
        let staging = ".staging-\(UUID().uuidString)"
        let folders = [
            staging, ".com.test.alpha.statusplugin.previous", "com.test.alpha.statusplugin",
            ".staging-weather.statusplugin", "registry.json",
        ]
        for name in folders {
            try fm.createDirectory(at: temp.url.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        // A user's file that merely starts like a staging folder, and a link named like a backup.
        try Data().write(to: temp.url.appendingPathComponent(".staging-notes"))
        try fm.createSymbolicLink(
            at: temp.url.appendingPathComponent(".other.statusplugin.previous"),
            withDestinationURL: temp.url.appendingPathComponent("com.test.alpha.statusplugin")
        )

        PluginUpdateBackups.removeLeftovers(in: temp.url)
        #expect(try Set(fm.contentsOfDirectory(atPath: temp.url.path)) == [
            "com.test.alpha.statusplugin", ".staging-weather.statusplugin", "registry.json",
            ".staging-notes", ".other.statusplugin.previous",
        ])
    }
}
