import Foundation
@testable import StatusBar
import StatusBarKit

// MARK: - PluginsSyncEnv

/// A `PluginsManager` wired to temp files, a temp plugins directory and a fake GitHub, so whole
/// syncs and installs run without the network or the user's config.
@MainActor
struct PluginsSyncEnv {
    let manager: PluginsManager
    let manifestStore: PluginsManifestStore
    let store: PluginStore
    let installer: GitHubPluginInstaller
    let client: FakePluginHTTPClient
    let confirmer: FakeConfirmer
    let dir: URL
    let pluginsDirectory: URL
    let cleanup: @Sendable () -> Void

    /// `confirm`: how the fake confirmation dialog answers (accepts by default).
    static func make(confirm: Bool = true) throws -> Self {
        let temp = PluginTestSupport.makeTempDir()
        let pluginsDirectory = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let manifestStore = PluginsManifestStore(
            manifestURL: temp.url.appendingPathComponent("plugins.yml"),
            lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
        )
        let store = PluginStore(registryURL: pluginsDirectory.appendingPathComponent("registry.json"))
        let client = FakePluginHTTPClient()
        let trash = temp.url.appendingPathComponent("trash")
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let installer = GitHubPluginInstaller(
            pluginsDirectory: pluginsDirectory, store: store, client: client,
            moveToTrash: { try FileManager.default.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent)) }
        )
        let confirmer = FakeConfirmer(answer: confirm)
        let manager = PluginsManager(
            manifestStore: manifestStore, pluginStore: store, installer: installer, confirmer: confirmer
        )
        return Self(
            manager: manager, manifestStore: manifestStore, store: store, installer: installer, client: client,
            confirmer: confirmer, dir: temp.url, pluginsDirectory: pluginsDirectory, cleanup: temp.cleanup
        )
    }

    var manifestURL: URL {
        manifestStore.manifestURL
    }

    var lockURL: URL {
        manifestStore.lockURL
    }

    /// Names of what was moved to the (temporary) Trash.
    func trashed() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("trash").path).sorted()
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

// MARK: - FakeConfirmer

/// Answers install confirmations without UI and records what it was asked.
@MainActor
final class FakeConfirmer: PluginInstallConfirming {
    var answer: Bool
    private(set) var requests: [PluginInstallConfirmation] = []
    /// Runs while the "dialog" is open, e.g. to change files meanwhile.
    var whileOpen: (@MainActor () throws -> Void)?

    init(answer: Bool = false) {
        self.answer = answer
    }

    func confirm(_ request: PluginInstallConfirmation) async -> Bool {
        requests.append(request)
        try? whileOpen?()
        return answer
    }
}
