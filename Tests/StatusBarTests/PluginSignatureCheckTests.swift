import Foundation
@testable import StatusBar
import StatusBarKit
import Synchronization
import Testing

@MainActor
struct PluginSignatureCheckTests {
    nonisolated private static let releaseSHA1 = "25f2829e44f7257e5a556082dfd719830ab22d50"
    nonisolated private static let pluginID = "com.statusbar.sigtest"
    nonisolated private static let officialURL = "https://github.com/hytfjwr/statusbar-plugin-sigtest"

    /// Stands in for the Security framework: answers with a fixed verdict and records what it was asked.
    private final class FakeVerifier: PluginSignatureVerifying {
        let failure: PluginSignatureFailure?
        private let calls = Mutex<[String]>([])

        init(failing failure: PluginSignatureFailure? = nil) {
            self.failure = failure
        }

        var identifiers: [String] {
            calls.withLock { $0 }
        }

        func verify(dylibAt url: URL, identifier: String) throws(PluginSignatureFailure) {
            calls.withLock { $0.append(identifier) }
            if let failure {
                throw failure
            }
        }
    }

    /// A plugins directory, registry and lock file in a temp directory, never the user's.
    private struct Env {
        let plugins: URL
        let store: PluginStore
        let lockStore: PluginsManifestStore
        let cleanup: @Sendable () -> Void

        var bundle: URL {
            plugins.appendingPathComponent("\(PluginSignatureCheckTests.pluginID).statusplugin")
        }
    }

    private func makeEnv(record: InstalledPluginRecord?) throws -> Env {
        let temp = PluginTestSupport.makeTempDir()
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: Self.pluginID, named: Self.pluginID, in: plugins)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        if let record {
            try store.add(record)
        }
        let lockStore = PluginsManifestStore(
            manifestURL: temp.url.appendingPathComponent("plugins.yml"),
            lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
        )
        return Env(plugins: plugins, store: store, lockStore: lockStore, cleanup: temp.cleanup)
    }

    nonisolated private static func record(githubURL: String? = officialURL, isLocal: Bool = false) -> InstalledPluginRecord {
        InstalledPluginRecord(
            id: pluginID, name: "Sig Test", version: "1.0.0", githubURL: githubURL,
            bundleName: pluginID, isLocal: isLocal
        )
    }

    // MARK: - Official source

    @Test("Plugins installed from hytfjwr/statusbar-plugin-* are official", arguments: [
        "https://github.com/hytfjwr/statusbar-plugin-spotify",
        "https://github.com/HytFjwr/statusbar-plugin-spotify",
        "https://github.com/hytfjwr/StatusBar-Plugin-Spotify.git",
        "github.com/hytfjwr/statusbar-plugin-spotify",
        "hytfjwr/statusbar-plugin-spotify",
    ])
    func officialSources(url: String) {
        #expect(OfficialPlugins.isOfficial(Self.record(githubURL: url)))
    }

    @Test("Plugins from other owners, other repositories or other hosts are not official", arguments: [
        "https://github.com/someone/statusbar-plugin-spotify",
        "https://github.com/hytfjwr-fork/statusbar-plugin-spotify",
        "https://github.com/hytfjwr/statusbar-spotify",
        "https://github.com/hytfjwr/my-statusbar-plugin-spotify",
        "https://github.com/hytfjwr/StatusBar",
        "https://gitlab.com/hytfjwr/statusbar-plugin-spotify",
        "not a url",
    ])
    func unofficialSources(url: String) {
        #expect(!OfficialPlugins.isOfficial(Self.record(githubURL: url)))
    }

    @Test("Local plugins, plugins without a source and plugins without a record are not official")
    func unofficialRecords() {
        #expect(!OfficialPlugins.isOfficial(Self.record(isLocal: true)))
        #expect(!OfficialPlugins.isOfficial(Self.record(githubURL: nil)))
        #expect(!OfficialPlugins.isOfficial(nil))
    }

    // MARK: - Requirement

    @Test("The requirement binds the manifest id and the trusted certificates")
    func requirementForID() {
        #expect(OfficialPlugins.signingRequirement(identifier: "com.statusbar.spotify")
            == #"identifier "com.statusbar.spotify" and (certificate leaf = H"\#(Self.releaseSHA1)")"#)
    }

    @Test("No requirement is built from an id that could end the quoted string", arguments: [
        #"com.statusbar"x"#, #"com.statusbar\x"#, "a b", "", "com.statusbar.x\" or anchor apple",
    ])
    func requirementRefusesUnsafeID(id: String) {
        #expect(OfficialPlugins.signingRequirement(identifier: id) == nil)
    }

    // MARK: - Loader

    @Test("Under warn, an official plugin with an unverified signature is logged and loaded anyway")
    func warnLoadsAnyway() throws {
        let env = try makeEnv(record: Self.record())
        defer { env.cleanup() }
        let verifier = FakeVerifier(failing: .adHocSigned)
        let loader = DylibPluginLoader(signatureVerifier: verifier, signaturePolicy: .warn)

        loader.loadAll(into: .shared, pluginsDirectory: env.plugins, store: env.store, lockStore: env.lockStore)

        #expect(verifier.identifiers == [Self.pluginID])
        #expect(loader.signatureWarnings.map(\.id) == [Self.pluginID])
        #expect(loader.signatureWarnings.map(\.failure) == [.adHocSigned])
        // The fixture's dylib is only a Mach-O header, so reaching dlopen is as far as it goes.
        let result = try #require(loader.loadResults.first)
        guard case .dlopenFailed = result.error else {
            Issue.record("Expected the load to reach dlopen, got \(String(describing: result.error))")
            return
        }
    }

    @Test("A second loadAll starts with no signature warnings")
    func warningsResetPerLoadAll() throws {
        let env = try makeEnv(record: Self.record())
        defer { env.cleanup() }
        let loader = DylibPluginLoader(signatureVerifier: FakeVerifier(failing: .unsigned), signaturePolicy: .warn)
        loader.loadAll(into: .shared, pluginsDirectory: env.plugins, store: env.store, lockStore: env.lockStore)
        #expect(loader.signatureWarnings.count == 1)

        try FileManager.default.removeItem(at: env.bundle)
        loader.loadAll(into: .shared, pluginsDirectory: env.plugins, store: env.store, lockStore: env.lockStore)

        #expect(loader.signatureWarnings.isEmpty)
    }

    @Test("Under reject, an official plugin with an unverified signature is refused before dlopen")
    func rejectRefuses() throws {
        let env = try makeEnv(record: Self.record())
        defer { env.cleanup() }
        let verifier = FakeVerifier(failing: .wrongIdentifier("com.statusbar.other"))
        let loader = DylibPluginLoader(signatureVerifier: verifier, signaturePolicy: .reject)

        do {
            try loader.load(bundleURL: env.bundle, into: .shared, store: env.store)
            Issue.record("The plugin loaded")
        } catch let PluginLoadError.untrustedSignature(id, reason) {
            #expect(id == Self.pluginID)
            #expect(reason == PluginSignatureFailure.wrongIdentifier("com.statusbar.other").reason)
        }
        #expect(verifier.identifiers == [Self.pluginID])
        #expect(loader.signatureWarnings.isEmpty)
        #expect(!loader.isLoaded(Self.pluginID))
    }

    @Test("Under reject, loadAll reports the refusal")
    func rejectInLoadAll() throws {
        let env = try makeEnv(record: Self.record())
        defer { env.cleanup() }
        let loader = DylibPluginLoader(signatureVerifier: FakeVerifier(failing: .unsigned), signaturePolicy: .reject)

        loader.loadAll(into: .shared, pluginsDirectory: env.plugins, store: env.store, lockStore: env.lockStore)

        let result = try #require(loader.loadResults.first)
        guard case .untrustedSignature(id: Self.pluginID, reason: _) = result.error else {
            Issue.record("Unexpected result: \(String(describing: result.error))")
            return
        }
        #expect(result.error?.errorDescription?.contains(Self.pluginID) == true)
    }

    @Test("An official plugin with a verified signature goes on to dlopen without a warning")
    func verifiedSignature() throws {
        let env = try makeEnv(record: Self.record())
        defer { env.cleanup() }
        let verifier = FakeVerifier()
        let loader = DylibPluginLoader(signatureVerifier: verifier, signaturePolicy: .reject)

        #expect(throws: PluginLoadError.self) {
            try loader.load(bundleURL: env.bundle, into: .shared, store: env.store)
        }

        #expect(verifier.identifiers == [Self.pluginID])
        #expect(loader.signatureWarnings.isEmpty)
    }

    @Test("Plugins that are not official are never signature-checked", arguments: [
        Optional(record(githubURL: "https://github.com/someone/statusbar-plugin-sigtest")),
        Optional(record(isLocal: true)),
        nil,
    ])
    func unofficialNotChecked(record: InstalledPluginRecord?) throws {
        let env = try makeEnv(record: record)
        defer { env.cleanup() }
        let verifier = FakeVerifier(failing: .unsigned)
        let loader = DylibPluginLoader(signatureVerifier: verifier, signaturePolicy: .reject)

        loader.loadAll(into: .shared, pluginsDirectory: env.plugins, store: env.store, lockStore: env.lockStore)

        #expect(verifier.identifiers.isEmpty)
        #expect(loader.signatureWarnings.isEmpty)
        let result = try #require(loader.loadResults.first)
        guard case .dlopenFailed = result.error else {
            Issue.record("Expected the load to reach dlopen, got \(String(describing: result.error))")
            return
        }
    }

    @Test("A bundle in an official plugin's folder is checked even when its manifest names another id")
    func officialFolderIsChecked() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let plugins = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: plugins, withIntermediateDirectories: false)
        try PluginArchiveTestSupport.writeInstalledBundle(id: "com.test.unrecorded", named: Self.pluginID, in: plugins)
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        try store.add(Self.record())
        let verifier = FakeVerifier(failing: .unsigned)
        let loader = DylibPluginLoader(signatureVerifier: verifier, signaturePolicy: .reject)

        #expect(throws: PluginLoadError.self) {
            try loader.load(
                bundleURL: plugins.appendingPathComponent("\(Self.pluginID).statusplugin"), into: .shared, store: store
            )
        }

        #expect(verifier.identifiers == ["com.test.unrecorded"])
    }

    // MARK: - Notification

    @Test("The notification names each plugin once and asks for an update")
    func warningMessage() throws {
        #expect(DylibPluginLoader.signatureWarningMessage(ids: []) == nil)
        let message = try #require(DylibPluginLoader.signatureWarningMessage(ids: ["com.a", "com.b", "com.a"]))
        #expect(message.contains("com.a, com.b could not be verified"))
        #expect(message.contains("Update"))
        #expect(message.contains("future version"))
    }

    // MARK: - Security framework

    nonisolated private static let codesignURL = URL(fileURLWithPath: "/usr/bin/codesign")
    nonisolated private static var hasCodesign: Bool {
        FileManager.default.isExecutableFile(atPath: codesignURL.path)
    }

    /// A copy of a small system binary in `directory`, signed ad hoc as `identifier` (or with its
    /// signature removed when `identifier` is nil).
    private static func makeSignedBinary(in directory: URL, identifier: String?) throws -> URL {
        let binary = directory.appendingPathComponent("plugin.dylib")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: binary)
        let process = Process()
        process.executableURL = codesignURL
        process.arguments = if let identifier {
            ["--force", "-s", "-", "--identifier", identifier, binary.path]
        } else {
            ["--remove-signature", binary.path]
        }
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        return binary
    }

    @Test("The real verifier does not accept an ad hoc signature", .enabled(if: hasCodesign))
    func realVerifierRejectsAdHoc() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let binary = try Self.makeSignedBinary(in: temp.url, identifier: Self.pluginID)
        let verifier = SecPluginSignatureVerifier()

        #expect(throws: PluginSignatureFailure.adHocSigned) {
            try verifier.verify(dylibAt: binary, identifier: Self.pluginID)
        }
        #expect(throws: PluginSignatureFailure.self) {
            try verifier.verify(dylibAt: binary, identifier: "com.statusbar.other")
        }
    }

    @Test("The real verifier reports an unsigned binary", .enabled(if: hasCodesign))
    func realVerifierRejectsUnsigned() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let binary = try Self.makeSignedBinary(in: temp.url, identifier: nil)

        #expect(throws: PluginSignatureFailure.unsigned) {
            try SecPluginSignatureVerifier().verify(dylibAt: binary, identifier: Self.pluginID)
        }
    }

    @Test("The real verifier refuses an id it cannot put into a requirement")
    func realVerifierRefusesUnsafeID() {
        #expect(throws: PluginSignatureFailure.unusableIdentifier) {
            try SecPluginSignatureVerifier().verify(dylibAt: URL(fileURLWithPath: "/usr/bin/true"), identifier: #"x" or "#)
        }
    }
}
