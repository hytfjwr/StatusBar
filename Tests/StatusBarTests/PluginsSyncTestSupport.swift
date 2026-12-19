import Foundation
@testable import StatusBar
import StatusBarKit

/// A `PluginsManager` wired to temp files, a temp plugins directory and a fake GitHub, so whole
/// syncs and installs run without the network or the user's config.
@MainActor
struct PluginsSyncEnv {
    let manager: PluginsManager
    let manifestStore: PluginsManifestStore
    let store: PluginStore
    let installer: GitHubPluginInstaller
    let client: FakePluginHTTPClient
    let dir: URL
    let pluginsDirectory: URL
    let cleanup: @Sendable () -> Void

    static func make() throws -> Self {
        let temp = PluginTestSupport.makeTempDir()
        let pluginsDirectory = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let manifestStore = PluginsManifestStore(
            manifestURL: temp.url.appendingPathComponent("plugins.yml"),
            lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
        )
        let store = PluginStore(registryURL: pluginsDirectory.appendingPathComponent("registry.json"))
        let client = FakePluginHTTPClient()
        let installer = GitHubPluginInstaller(pluginsDirectory: pluginsDirectory, store: store, client: client)
        let manager = PluginsManager(manifestStore: manifestStore, pluginStore: store, installer: installer)
        return Self(
            manager: manager, manifestStore: manifestStore, store: store, installer: installer, client: client,
            dir: temp.url, pluginsDirectory: pluginsDirectory, cleanup: temp.cleanup
        )
    }

    var manifestURL: URL {
        manifestStore.manifestURL
    }

    var lockURL: URL {
        manifestStore.lockURL
    }

    /// Write plugins.yml and plugins-lock.yml as a user would, then load them as at startup.
    func write(manifest: [PluginsManifestEntry], lock: [PluginsLockEntry] = []) throws {
        try manifestStore.saveManifest(PluginsManifest(plugins: manifest))
        try manifestStore.saveLock(PluginsLock(plugins: lock))
        manifestStore.load()
    }

    func bundleURL(_ name: String) -> URL {
        pluginsDirectory.appendingPathComponent("\(name).statusplugin")
    }

    /// Version in the manifest.json of an installed bundle, or nil when it is missing.
    func installedVersion(_ name: String) -> String? {
        let url = bundleURL(name).appendingPathComponent("manifest.json")
        return (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(DylibPluginManifest.self, from: $0) }?
            .version
    }

    static func lockEntry(
        source: String,
        version: String,
        pluginID: String,
        sha: String?,
        assetURL: String? = nil
    ) -> PluginsLockEntry {
        PluginsLockEntry(
            source: source, resolvedVersion: version, pluginID: pluginID, bundleName: pluginID,
            assetURL: assetURL, zipSHA256: sha, resolvedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }
}
