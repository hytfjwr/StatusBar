import Foundation
@testable import StatusBar
import Testing

@MainActor
struct GitHubPluginInstallerBundleNameTests {
    typealias Env = PluginArchiveTestSupport.InstallerEnv

    private func makeEnv() throws -> Env {
        try PluginArchiveTestSupport.makeInstallerEnv()
    }

    private func install(_ zip: Data, in env: Env, repo: String = "repo") async throws -> InstalledPluginRecord {
        try await env.install(zip, repo: repo)
    }

    private func bundleNames(in env: Env) throws -> Set<String> {
        try Set(
            FileManager.default.contentsOfDirectory(atPath: env.pluginsDirectory.path)
                .filter { $0.hasSuffix(".statusplugin") }
        )
    }

    @Test("A new install is named after the manifest id, not the archive's folder")
    func namesBundleAfterID() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        let record = try await install(
            PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "myplugin"), in: env
        )
        #expect(record.bundleName == "com.test.alpha")
        #expect(try bundleNames(in: env) == ["com.test.alpha.statusplugin"])
        #expect(env.store.record(forID: "com.test.alpha")?.bundleName == "com.test.alpha")
    }

    /// Two plugins built from the template share the archive folder name. The second used to
    /// replace the first one's bundle and take over its record.
    @Test("Two plugins whose archives use the same folder name install side by side")
    func sameFolderNameDifferentIDs() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        _ = try await install(PluginArchiveTestSupport.makePluginZip(id: "com.a.plugin", folder: "myplugin"), in: env)
        _ = try await install(
            PluginArchiveTestSupport.makePluginZip(id: "com.b.plugin", folder: "myplugin"), in: env, repo: "other"
        )
        #expect(try bundleNames(in: env) == ["com.a.plugin.statusplugin", "com.b.plugin.statusplugin"])
        #expect(env.store.plugins.map(\.id).sorted() == ["com.a.plugin", "com.b.plugin"])
    }

    @Test("Refuses a name recorded for a different plugin id")
    func refusesNameRecordedForOtherID() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        // A legacy install whose folder name happens to equal the new plugin's id.
        try env.store.add(PluginTestSupport.makeRecord(id: "com.other", bundleName: "com.test.alpha"))
        try PluginArchiveTestSupport.writeInstalledBundle(
            id: "com.other", named: "com.test.alpha", in: env.pluginsDirectory
        )

        let error = await #expect(throws: GitHubPluginError.self) {
            try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)
        }
        guard case .bundleNameTaken(name: "com.test.alpha", owner: "com.other") = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try PluginArchiveTestSupport.installedManifestID(
            named: "com.test.alpha", in: env.pluginsDirectory
        ) == "com.other")
        #expect(env.store.record(forID: "com.test.alpha") == nil)
    }

    @Test("Refuses to replace an unregistered folder that holds another plugin, ignoring case")
    func refusesFolderOnDiskWithOtherID() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        try PluginArchiveTestSupport.writeInstalledBundle(
            id: "com.dev.plugin", named: "COM.TEST.ALPHA", in: env.pluginsDirectory
        )

        let error = await #expect(throws: GitHubPluginError.self) {
            try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)
        }
        guard case .bundleNameTaken(name: "com.test.alpha", owner: "com.dev.plugin") = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try PluginArchiveTestSupport.installedManifestID(
            named: "COM.TEST.ALPHA", in: env.pluginsDirectory
        ) == "com.dev.plugin")
    }

    @Test("Refuses to replace an unregistered folder that already holds the same plugin")
    func refusesUnregisteredSameID() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        try PluginArchiveTestSupport.writeInstalledBundle(
            id: "com.test.alpha", named: "com.test.alpha", in: env.pluginsDirectory
        )
        let error = await #expect(throws: GitHubPluginError.self) {
            try await install(
                PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x", version: "2.0.0"), in: env
            )
        }
        guard case .pluginIDTaken(id: "com.test.alpha", source: _, installedFrom: _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try String(
            contentsOf: env.pluginsDirectory.appendingPathComponent("com.test.alpha.statusplugin/manifest.json"),
            encoding: .utf8
        ).contains("1.0.0"))
        #expect(env.store.record(forID: "com.test.alpha") == nil)
    }

    /// `make dev` copies a plugin under its short folder name (quickactions.statusplugin holds
    /// com.statusbar.quick-actions), and older installs used the archive's folder name.
    @Test("Refuses to install next to an unregistered folder of another name that holds the same id")
    func refusesUnregisteredCopyUnderOtherName() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        try PluginArchiveTestSupport.writeInstalledBundle(
            id: "com.test.alpha", named: "alpha", in: env.pluginsDirectory
        )
        let error = await #expect(throws: GitHubPluginError.self) {
            try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)
        }
        guard case .pluginIDTaken(id: "com.test.alpha", source: _, installedFrom: "a local copy (plugins/alpha.statusplugin)")
            = error
        else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(try bundleNames(in: env) == ["alpha.statusplugin"])
        #expect(env.store.record(forID: "com.test.alpha") == nil)
    }

    @Test("An update is refused while a development copy of the installed plugin sits next to it")
    func refusesUpdateWithDevelopmentCopy() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        _ = try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)
        try PluginArchiveTestSupport.writeInstalledBundle(
            id: "com.test.alpha", named: "alpha-dev", in: env.pluginsDirectory
        )
        let error = await #expect(throws: GitHubPluginError.self) {
            try await env.install(
                PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x", version: "2.0.0"),
                version: "2.0.0"
            )
        }
        guard case .pluginIDTaken(id: "com.test.alpha", source: _, installedFrom: _) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(env.store.record(forID: "com.test.alpha")?.version == "1.0.0")
        #expect(env.store.record(forID: "com.test.alpha")?.isLocal == false)
    }

    // MARK: - Source ownership

    @Test("Another repository cannot replace a plugin by publishing the same id")
    func refusesSameIDFromOtherRepository() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        _ = try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)

        let error = await #expect(throws: GitHubPluginError.self) {
            try await env.install(
                PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x", version: "2.0.0"),
                repo: "impostor", version: "2.0.0"
            )
        }
        guard case .pluginIDTaken(
            id: "com.test.alpha",
            source: "github.com/owner/impostor",
            installedFrom: "github.com/owner/repo"
        ) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        let record = try #require(env.store.record(forID: "com.test.alpha"))
        #expect(record.githubURL == "https://github.com/owner/repo")
        #expect(record.version == "1.0.0")
        #expect(try String(
            contentsOf: env.pluginsDirectory.appendingPathComponent("com.test.alpha.statusplugin/manifest.json"),
            encoding: .utf8
        ).contains("1.0.0"))
    }

    /// The old plugin would keep running next to the new one, and the repository's lock entry
    /// would pin only the new id.
    @Test("A release that changes the plugin id of an installed repository is refused")
    func refusesChangedID() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        _ = try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.old", folder: "x"), in: env)

        let error = await #expect(throws: GitHubPluginError.self) {
            try await env.install(
                PluginArchiveTestSupport.makePluginZip(id: "com.test.new", folder: "x", version: "2.0.0"),
                repo: "Repo", version: "2.0.0"
            )
        }
        guard case .pluginIDChanged(source: "github.com/owner/Repo", from: "com.test.old", to: "com.test.new") = error
        else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(error?.localizedDescription.contains("uninstall the plugin and install it again") == true)
        #expect(env.store.plugins.map(\.id) == ["com.test.old"])
        #expect(try bundleNames(in: env) == ["com.test.old.statusplugin"])
    }

    @Test("The same repository with different letter case may update its plugin")
    func sameRepositoryOtherCase() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        _ = try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)
        let record = try await env.install(
            PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x", version: "2.0.0"),
            repo: "REPO", version: "2.0.0"
        )
        #expect(record.version == "2.0.0")
    }

    @Test("A download cannot replace a locally installed plugin with the same id")
    func refusesReplacingLocalPlugin() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        try env.store.add(PluginTestSupport.makeRecord(
            id: "com.test.alpha", githubURL: "https://github.com/owner/repo", bundleName: "dev", isLocal: true
        ))
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.alpha", named: "dev", in: env.pluginsDirectory)

        let error = await #expect(throws: GitHubPluginError.self) {
            try await install(PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "x"), in: env)
        }
        guard case .pluginIDTaken = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(env.store.record(forID: "com.test.alpha")?.isLocal == true)
        #expect(try bundleNames(in: env) == ["dev.statusplugin"])
    }

    /// Installs made before the rule are named after the archive folder. They keep that folder
    /// so the loader does not find two bundles with the same id.
    @Test("An update keeps the folder name recorded for an existing install")
    func updateKeepsLegacyFolder() async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        try env.store.add(PluginTestSupport.makeRecord(
            id: "com.test.alpha", githubURL: "https://github.com/owner/repo", bundleName: "alpha"
        ))
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.alpha", named: "alpha", in: env.pluginsDirectory)

        let record = try await install(
            PluginArchiveTestSupport.makePluginZip(id: "com.test.alpha", folder: "alpha", version: "2.0.0"), in: env
        )
        #expect(record.bundleName == "alpha")
        #expect(try bundleNames(in: env) == ["alpha.statusplugin"])
        let manifestURL = env.pluginsDirectory.appendingPathComponent("alpha.statusplugin/manifest.json")
        #expect(try String(contentsOf: manifestURL, encoding: .utf8).contains("2.0.0"))
    }

    @Test("Refuses an id that is not a safe folder name", arguments: [".hidden", "..", "-rf", "a/b"])
    func refusesUnsafeID(id: String) async throws {
        let env = try makeEnv()
        defer { env.cleanup() }
        await #expect(throws: PluginLoadError.self) {
            try await install(PluginArchiveTestSupport.makePluginZip(id: id, folder: "x"), in: env)
        }
        #expect(try bundleNames(in: env).isEmpty)
    }
}
