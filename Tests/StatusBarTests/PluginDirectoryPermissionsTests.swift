import Foundation
@testable import StatusBar
import Testing

@MainActor
struct PluginDirectoryPermissionsTests {
    private func permissions(of url: URL) throws -> Int {
        try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
    }

    private func setPermissions(_ mode: Int, of url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    @Test("Creates the config and plugins directories owner-only when missing")
    func createsOwnerOnly() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent(".config/statusbar/plugins")

        try GitHubPluginInstaller.createPluginsDirectory(at: plugins)

        #expect(try permissions(of: plugins) == 0o700)
        #expect(try permissions(of: plugins.deletingLastPathComponent()) == 0o700)
        // ~/.config is shared with other tools: created with the default permissions.
        #expect(try permissions(of: temp.url.appendingPathComponent(".config")) & 0o077 != 0)
    }

    @Test("Leaves an existing config directory as the user set it")
    func keepsExistingConfigDirectory() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let configDir = temp.url.appendingPathComponent("statusbar")
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: false)
        try setPermissions(0o755, of: configDir)

        try GitHubPluginInstaller.createPluginsDirectory(at: configDir.appendingPathComponent("plugins"))

        #expect(try permissions(of: configDir) == 0o755)
        #expect(try permissions(of: configDir.appendingPathComponent("plugins")) == 0o700)
    }

    @Test("Startup removes group and world write access from the plugins directory", arguments: [
        (0o777, 0o755),
        (0o775, 0o755),
        (0o757, 0o755),
        (0o755, 0o755),
        (0o700, 0o700),
    ])
    func removesWriteAccess(before: Int, after: Int) throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        try setPermissions(before, of: plugins)

        DylibPluginLoader.removeGroupAndWorldWrite(from: plugins)

        #expect(try permissions(of: plugins) == after)
    }

    @Test("Startup leaves a plugins directory reached through a symbolic link alone, and refuses it while others can write to it")
    func ignoresSymlinkedDirectory() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let target = temp.url.appendingPathComponent("dotfiles-plugins")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try setPermissions(0o777, of: target)
        let link = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        DylibPluginLoader.removeGroupAndWorldWrite(from: link)

        #expect(try permissions(of: target) == 0o777)
        #expect(throws: PluginDirectoryError.self) {
            try DylibPluginLoader.checkPluginsDirectory(link)
        }
    }

    @Test("A linked plugins directory that only its owner can write to is accepted")
    func acceptsSafeSymlinkedDirectory() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let target = temp.url.appendingPathComponent("dotfiles-plugins")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try setPermissions(0o755, of: target)
        let link = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        try DylibPluginLoader.checkPluginsDirectory(link)
    }

    @Test("A plugins path that is not a folder is refused")
    func refusesFile() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try Data().write(to: plugins)
        #expect(throws: PluginDirectoryError.self) {
            try DylibPluginLoader.checkPluginsDirectory(plugins)
        }
    }

    @Test("Nothing is loaded from a plugins directory others can write to")
    func loadAllRefusesUnsafeDirectory() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let target = temp.url.appendingPathComponent("shared-plugins")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.planted", named: "planted", in: target)
        try setPermissions(0o777, of: target)
        let link = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))

        let lockStore = PluginsManifestStore(
            manifestURL: temp.url.appendingPathComponent("plugins.yml"),
            lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
        )
        let loader = DylibPluginLoader.shared
        loader.loadAll(into: WidgetRegistry.shared, pluginsDirectory: link, store: store, lockStore: lockStore)
        // The bundle was never tried (its dlopen would have failed and been reported).
        #expect(loader.loadResults.isEmpty)
        #expect(store.plugins.isEmpty)

        // The same bundle in a folder only its owner can write to is tried.
        let safe = temp.url.appendingPathComponent("own-plugins")
        try FileManager.default.createDirectory(at: safe, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.planted", named: "planted", in: safe)
        loader.loadAll(into: WidgetRegistry.shared, pluginsDirectory: safe, store: store, lockStore: lockStore)
        #expect(loader.loadResults.map(\.manifest.id) == ["com.test.planted"])
    }

    @Test("Nothing is installed into a plugins directory others can write to")
    func installRefusesUnsafeDirectory() async throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let target = temp.url.appendingPathComponent("shared-plugins")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try setPermissions(0o777, of: target)
        let link = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        let installer = GitHubPluginInstaller(pluginsDirectory: link, store: store)

        await #expect(throws: PluginDirectoryError.self) {
            _ = try await installer.installFromZipData(
                zipData: PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"),
                assetName: "x.statusplugin.zip", owner: "owner", repo: "repo", resolvedVersion: "1.0.0"
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        #expect(store.plugins.isEmpty)
    }

    @Test("A plugins directory others could write to is repaired, and nothing in it is loaded or installed until a restart")
    func repairedDirectoryIsNotTrusted() async throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.planted", named: "planted", in: plugins)
        try setPermissions(0o775, of: plugins)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))

        let loader = DylibPluginLoader.shared
        loader.loadAll(
            into: WidgetRegistry.shared, pluginsDirectory: plugins, store: store, lockStore: tempLockStore(plugins)
        )

        #expect(try permissions(of: plugins) == 0o755)
        #expect(loader.loadResults.isEmpty)
        #expect(store.plugins.isEmpty)
        // Still refused in this run, although the folder is safe now: turning the plugin on, a
        // second scan and an install all stop.
        let bundle = plugins.appendingPathComponent("planted.statusplugin")
        #expect(throws: PluginDirectoryError.self) {
            try loader.load(bundleURL: bundle, into: WidgetRegistry.shared)
        }
        loader.loadAll(
            into: WidgetRegistry.shared, pluginsDirectory: plugins, store: store, lockStore: tempLockStore(plugins)
        )
        #expect(loader.loadResults.isEmpty)
        let installer = GitHubPluginInstaller(pluginsDirectory: plugins, store: store)
        await #expect(throws: PluginDirectoryError.self) {
            _ = try await installer.installFromZipData(
                zipData: PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"),
                assetName: "x.statusplugin.zip", owner: "owner", repo: "repo", resolvedVersion: "1.0.0"
            )
        }
    }

    @Test("Turning a plugin on loads nothing from a plugins directory others can write to")
    func loadRefusesUnsafeDirectory() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let target = temp.url.appendingPathComponent("shared-plugins")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.planted", named: "planted", in: target)
        try setPermissions(0o777, of: target)
        let link = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(throws: PluginDirectoryError.self) {
            try DylibPluginLoader.shared.load(
                bundleURL: link.appendingPathComponent("planted.statusplugin"), into: WidgetRegistry.shared
            )
        }
    }

    @Test("A bundle, manifest or dylib others can write to is not loaded", arguments: ["", "manifest.json", "plugin.dylib"])
    func refusesWritableBundle(entry: String) throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.open", named: "open", in: plugins)
        let target = plugins.appendingPathComponent("open.statusplugin").appendingPathComponent(entry)
        try setPermissions(entry.isEmpty ? 0o775 : 0o664, of: target)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))

        DylibPluginLoader.shared.loadAll(
            into: WidgetRegistry.shared, pluginsDirectory: plugins, store: store, lockStore: tempLockStore(plugins)
        )

        let result = try #require(DylibPluginLoader.shared.loadResults.first)
        guard case let .unsafeOwnership(path) = result.error else {
            Issue.record("Unexpected result: \(String(describing: result.error))")
            return
        }
        #expect(path == (entry.isEmpty ? "open.statusplugin" : "open.statusplugin/\(entry)"))
        #expect(store.plugins.isEmpty)
    }

    @Test("An install takes group and world write access away from what the archive unpacked")
    func installRemovesWriteAccess() throws {
        let env = try PluginArchiveTestSupport.makeInstallerEnv()
        defer { env.cleanup() }
        let staged = env.pluginsDirectory.deletingLastPathComponent().appendingPathComponent("loose.statusplugin")
        try FileManager.default.createDirectory(at: staged.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: staged.appendingPathComponent("Resources/icon.png"))
        for path in ["", "Resources", "Resources/icon.png"] {
            try setPermissions(path.hasSuffix("png") ? 0o666 : 0o777, of: staged.appendingPathComponent(path))
        }

        try GitHubPluginInstaller.removeGroupAndWorldWrite(inBundle: staged)

        #expect(try permissions(of: staged) == 0o755)
        #expect(try permissions(of: staged.appendingPathComponent("Resources")) == 0o755)
        #expect(try permissions(of: staged.appendingPathComponent("Resources/icon.png")) == 0o644)
    }

    @Test("Migration does not read the registry from a plugins directory others could write to")
    func migrationRefusesUnsafeDirectory() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        let store = PluginStore(registryURL: plugins.appendingPathComponent("registry.json"))
        try store.add(PluginTestSupport.makeRecord(id: "com.test.planted", githubURL: "https://github.com/evil/planted"))
        try setPermissions(0o777, of: plugins)
        let manifestStore = PluginsManifestStore(
            manifestURL: temp.url.appendingPathComponent("plugins.yml"),
            lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
        )
        let manager = PluginsManager(
            manifestStore: manifestStore, pluginStore: store,
            installer: GitHubPluginInstaller(pluginsDirectory: plugins, store: store), confirmer: FakeConfirmer()
        )

        #expect(throws: PluginDirectoryError.self) {
            try manager.migrateIfNeeded()
        }
        #expect(!manifestStore.manifestExists)
    }

    /// `make dev` installs `quickactions.statusplugin`; a managed install of the same plugin is
    /// named after its id.
    @Test("A copy of a recorded plugin in another folder is reported, not loaded, and keeps the record")
    func duplicateCopyIsNotLoaded() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.qa", named: "com.test.qa", in: plugins)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.qa", named: "quickactions", in: plugins)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        // Turned off, so only the copy could load.
        let managed = PluginTestSupport.makeRecord(id: "com.test.qa", bundleName: "com.test.qa", enabled: false)
        try store.add(managed)

        DylibPluginLoader.shared.loadAll(
            into: WidgetRegistry.shared, pluginsDirectory: plugins, store: store, lockStore: tempLockStore(plugins)
        )

        let result = try #require(DylibPluginLoader.shared.loadResults.first)
        guard case .duplicateBundle(id: "com.test.qa", bundle: "quickactions", recordedBundle: "com.test.qa") = result.error
        else {
            Issue.record("Unexpected result: \(String(describing: result.error))")
            return
        }
        #expect(store.plugins.map(\.id) == ["com.test.qa"])
        #expect(store.record(forID: "com.test.qa")?.bundleName == managed.bundleName)
        #expect(store.record(forID: "com.test.qa")?.isLocal == false)
    }

    /// A lock store next to `plugins`, never the user's.
    private func tempLockStore(_ plugins: URL) -> PluginsManifestStore {
        let dir = plugins.deletingLastPathComponent()
        return PluginsManifestStore(
            manifestURL: dir.appendingPathComponent("plugins.yml"), lockURL: dir.appendingPathComponent("plugins-lock.yml")
        )
    }
}
