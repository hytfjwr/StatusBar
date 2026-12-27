import Foundation
import MachO
@testable import StatusBar
import StatusBarKit
import Testing

// MARK: - ReloadFixture

/// Two builds of one small plugin, compiled against the StatusBarKit this test run has loaded.
/// They differ only in the widget's SF Symbol, which tells which build is running.
private struct ReloadFixture {
    let v1: URL
    let v2: URL

    static let widgetID = "reload-fixture-widget"
    static let v1Symbol = "1.circle"

    /// Compiled once per test run, off the main actor.
    static let build = Task.detached { try ReloadFixture.compile() }

    private struct BuildFailed: Error {
        let reason: String
    }

    private static let source = """
    import StatusBarKit
    import SwiftUI

    #if V2
    private let symbol = "2.circle"
    #else
    private let symbol = "1.circle"
    #endif

    @MainActor
    struct ReloadFixturePlugin: StatusBarPlugin {
        let manifest = PluginManifest(id: "com.test.reload-fixture", name: "Reload Fixture")
        let widgets: [any StatusBarWidget]

        init() {
            widgets = [ReloadFixtureWidget()]
        }
    }

    @MainActor
    final class ReloadFixtureWidget: StatusBarWidget {
        let id = "reload-fixture-widget"
        let position: WidgetPosition = .right
        let updateInterval: TimeInterval? = nil
        let sfSymbolName = symbol

        func start() {}
        func stop() {}

        func body() -> some View {
            Text("fixture")
        }
    }

    @_cdecl("createStatusBarPlugin")
    public func createStatusBarPlugin() -> UnsafeMutableRawPointer {
        Unmanaged.passRetained(PluginBox { ReloadFixturePlugin() }).toOpaque()
    }
    """

    private static func compile() throws -> ReloadFixture {
        // Left in the temporary directory: the images stay mapped until the test process ends.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("reload-fixture-\(UUID().uuidString)")
        let sourceURL = directory.appendingPathComponent("Plugin.swift")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(source.utf8).write(to: sourceURL)
        let (libraries, modules) = try statusBarKitLocation()

        func emit(_ name: String, flags: [String]) throws -> URL {
            let output = directory.appendingPathComponent("\(name)/plugin.dylib")
            try FileManager.default.createDirectory(
                at: output.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            #if arch(arm64)
            let target = "arm64-apple-macosx26.0"
            #else
            let target = "x86_64-apple-macosx26.0"
            #endif
            let log = directory.appendingPathComponent("\(name).log")
            FileManager.default.createFile(atPath: log.path, contents: nil)
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [
                "swiftc", "-emit-library", "-module-name", "ReloadFixture", "-swift-version", "6",
                "-target", target, "-I", modules.path, "-L", libraries.path, "-lStatusBarKit",
                "-o", output.path, sourceURL.path,
            ] + flags
            let handle = try FileHandle(forWritingTo: log)
            defer { try? handle.close() }
            process.standardOutput = handle
            process.standardError = handle
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw BuildFailed(reason: (try? String(contentsOf: log, encoding: .utf8)) ?? "swiftc failed")
            }
            return output
        }

        return try ReloadFixture(v1: emit("v1", flags: []), v2: emit("v2", flags: ["-D", "V2"]))
    }

    /// The folder of the loaded libStatusBarKit, and the nearest one holding its module.
    private static func statusBarKitLocation() throws -> (libraries: URL, modules: URL) {
        let image = (0 ..< _dyld_image_count())
            .compactMap { _dyld_get_image_name($0).map { String(cString: $0) } }
            .first { $0.hasSuffix("/libStatusBarKit.dylib") }
        guard let image else {
            throw BuildFailed(reason: "libStatusBarKit.dylib is not loaded")
        }
        let libraries = URL(fileURLWithPath: image).deletingLastPathComponent()
        var directory = libraries
        for _ in 0 ..< 6 {
            for candidate in [directory, directory.appendingPathComponent("Modules")] {
                let module = candidate.appendingPathComponent("StatusBarKit.swiftmodule")
                if FileManager.default.fileExists(atPath: module.path) {
                    return (libraries, candidate)
                }
            }
            directory = directory.deletingLastPathComponent()
        }
        throw BuildFailed(reason: "StatusBarKit.swiftmodule was not found near \(image)")
    }
}

// MARK: - ReloadEnv

/// A temp plugins directory holding one build of the fixture at a time, with its own registry and
/// loader. The plugin id is unique, since the loader remembers opened code for the whole process.
@MainActor
private struct ReloadEnv {
    let fixture: ReloadFixture
    let pluginID = "com.test.reload.\(UUID().uuidString)"
    let pluginsDirectory: URL
    let store: PluginStore
    let registry = WidgetRegistry(store: RecordingLayoutStore())
    let loader = DylibPluginLoader()
    let cleanup: @Sendable () -> Void

    static func make() async throws -> Self {
        let fixture = try await ReloadFixture.build.value
        let temp = PluginTestSupport.makeTempDir()
        let store = PluginStore(registryURL: temp.url.appendingPathComponent("registry.json"))
        return Self(fixture: fixture, pluginsDirectory: temp.url, store: store, cleanup: temp.cleanup)
    }

    var bundleURL: URL {
        pluginsDirectory.appendingPathComponent("\(pluginID).statusplugin")
    }

    var runningSymbol: String {
        registry.sfSymbolName(for: ReloadFixture.widgetID)
    }

    func manifestData(version: String, kitVersion: String = statusBarKitVersion) throws -> Data {
        try JSONEncoder().encode(DylibPluginManifest(
            id: pluginID, name: "Reload Fixture", version: version,
            statusBarKitVersion: kitVersion, swiftVersion: "6.2"
        ))
    }

    /// Replace the bundle, as an update does: the dylib is a new file at the same path.
    func place(_ dylib: URL, version: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: bundleURL.path) {
            try fm.removeItem(at: bundleURL)
        }
        try fm.createDirectory(at: bundleURL, withIntermediateDirectories: false)
        try manifestData(version: version).write(to: bundleURL.appendingPathComponent("manifest.json"))
        try fm.copyItem(at: dylib, to: bundleURL.appendingPathComponent("plugin.dylib"))
    }

    func activate() -> PluginActivation {
        loader.activate(pluginID: pluginID, bundleURL: bundleURL, enabled: true, into: registry, store: store)
    }
}

// MARK: - PluginReloadTests

@MainActor
struct PluginReloadTests {
    private func isLoadedOutcome(_ activation: PluginActivation) -> Bool {
        if case .loaded = activation {
            return true
        }
        return false
    }

    /// The version waiting for a restart and whether the old one runs; nil for another outcome.
    private func waiting(_ activation: PluginActivation) -> (version: String, previousRunning: Bool)? {
        guard case let .restartRequired(manifest, previousRunning) = activation else {
            return nil
        }
        return (manifest.version, previousRunning)
    }

    @Test("A replaced dylib waits for a restart while the old one keeps running")
    func replacedDylibWaitsForRestart() async throws {
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        try env.place(env.fixture.v1, version: "1.0.0")

        #expect(isLoadedOutcome(env.activate()))
        #expect(env.runningSymbol == ReloadFixture.v1Symbol)

        try env.place(env.fixture.v2, version: "2.0.0")
        let outcome = env.activate()

        let pending = try #require(waiting(outcome), "Unexpected outcome: \(outcome)")
        #expect(pending.version == "2.0.0")
        #expect(pending.previousRunning)
        #expect(env.runningSymbol == ReloadFixture.v1Symbol)
        #expect(env.loader.isLoaded(env.pluginID))
        #expect(env.loader.restartPendingIDs == [env.pluginID])

        // The same code as is running loads again.
        try env.place(env.fixture.v1, version: "1.0.0")
        #expect(isLoadedOutcome(env.activate()))
        #expect(env.runningSymbol == ReloadFixture.v1Symbol)
        #expect(env.loader.restartPendingIDs.isEmpty)
    }

    @Test("An installed update that needs a restart stays pending, with its backup")
    func installerUpdateStaysPending() async throws {
        let fixture = try await ReloadFixture.build.value
        let installer = try PluginArchiveTestSupport.makeInstallerEnv()
        defer { installer.cleanup() }
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        func zip(_ dylib: URL, version: String) throws -> Data {
            try PluginArchiveTestSupport.makeZip(files: [
                "x.statusplugin/manifest.json": env.manifestData(version: version),
                "x.statusplugin/plugin.dylib": Data(contentsOf: dylib),
            ])
        }
        let record = try await installer.install(zip(fixture.v1, version: "1.0.0"), version: "1.0.0")
        let bundle = installer.pluginsDirectory.appendingPathComponent("\(record.bundleName).statusplugin")
        func activate() -> PluginActivation {
            env.loader.activate(
                pluginID: env.pluginID, bundleURL: bundle, enabled: true, into: env.registry, store: installer.store
            )
        }
        #expect(isLoadedOutcome(activate()))

        _ = try await installer.install(zip(fixture.v2, version: "2.0.0"), version: "2.0.0")
        let outcome = activate()

        #expect(waiting(outcome)?.previousRunning == true, "Unexpected outcome: \(outcome)")
        #expect(env.runningSymbol == ReloadFixture.v1Symbol)
        #expect(PluginUpdateBackups.shared.phase(for: bundle) == .metadataCommitted)
        #expect(FileManager.default.fileExists(atPath: PluginUpdateBackups.backupURL(for: bundle).path))
        #expect(installer.store.record(forID: env.pluginID)?.version == "2.0.0")
    }

    @Test("An update that fails a check is undone and the old version runs")
    func incompatibleUpdateRollsBack() async throws {
        let fixture = try await ReloadFixture.build.value
        let installer = try PluginArchiveTestSupport.makeInstallerEnv()
        defer { installer.cleanup() }
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        func zip(_ dylib: URL, version: String) throws -> Data {
            try PluginArchiveTestSupport.makeZip(files: [
                "x.statusplugin/manifest.json": env.manifestData(version: version),
                "x.statusplugin/plugin.dylib": Data(contentsOf: dylib),
            ])
        }
        let record = try await installer.install(zip(fixture.v1, version: "1.0.0"), version: "1.0.0")
        let bundle = installer.pluginsDirectory.appendingPathComponent("\(record.bundleName).statusplugin")
        func activate() -> PluginActivation {
            env.loader.activate(
                pluginID: env.pluginID, bundleURL: bundle, enabled: true, into: env.registry, store: installer.store
            )
        }
        #expect(isLoadedOutcome(activate()))
        _ = try await installer.install(zip(fixture.v2, version: "2.0.0"), version: "2.0.0")
        // The installer refuses such a version, so it is written after the update was placed.
        try env.manifestData(version: "2.0.0", kitVersion: "999.0.0")
            .write(to: bundle.appendingPathComponent("manifest.json"))

        let outcome = activate()

        guard case .rolledBack(_, previousRunning: true) = outcome else {
            Issue.record("Unexpected outcome: \(outcome)")
            return
        }
        #expect(env.runningSymbol == ReloadFixture.v1Symbol)
        #expect(env.loader.isLoaded(env.pluginID))
        #expect(installer.store.record(forID: env.pluginID)?.version == "1.0.0")
        #expect(env.loader.restartPendingIDs.isEmpty)
    }

    @Test("A removed plugin's replacement at the same path waits for a restart")
    func replacementAfterRemovalWaits() async throws {
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        try env.place(env.fixture.v1, version: "1.0.0")
        #expect(isLoadedOutcome(env.activate()))
        env.loader.markForRemoval(pluginID: env.pluginID, from: env.registry)

        try env.place(env.fixture.v2, version: "2.0.0")
        let outcome = env.activate()

        #expect(waiting(outcome)?.previousRunning == false, "Unexpected outcome: \(outcome)")
        #expect(!env.loader.isLoaded(env.pluginID))
        #expect(env.loader.restartPendingIDs == [env.pluginID])

        env.loader.markForRemoval(pluginID: env.pluginID, from: env.registry)
        #expect(env.loader.restartPendingIDs.isEmpty)
    }

    @Test("An update of a running plugin that is turned off is remembered as waiting for a restart")
    func updateWhileTurnedOffIsPending() async throws {
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        try env.place(env.fixture.v1, version: "1.0.0")
        #expect(isLoadedOutcome(env.activate()))

        try env.place(env.fixture.v2, version: "2.0.0")
        let outcome = env.loader.activate(
            pluginID: env.pluginID, bundleURL: env.bundleURL, enabled: false, into: env.registry, store: env.store
        )

        guard case .disabled = outcome else {
            Issue.record("Unexpected outcome: \(outcome)")
            return
        }
        #expect(env.loader.restartPendingIDs == [env.pluginID])
    }

    @Test("At startup, an update that fails after it was opened is undone and the old version waits for a restart")
    func startupFailureAfterOpening() async throws {
        let fixture = try await ReloadFixture.build.value
        let installer = try PluginArchiveTestSupport.makeInstallerEnv()
        defer { installer.cleanup() }
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        func install(_ dylib: URL, version: String, entrySymbol: String) async throws -> InstalledPluginRecord {
            let manifest = DylibPluginManifest(
                id: env.pluginID, name: "Reload Fixture", version: version,
                statusBarKitVersion: statusBarKitVersion, swiftVersion: "6.2", entrySymbol: entrySymbol
            )
            return try await installer.install(PluginArchiveTestSupport.makeZip(files: [
                "x.statusplugin/manifest.json": JSONEncoder().encode(manifest),
                "x.statusplugin/plugin.dylib": Data(contentsOf: dylib),
            ]), version: version)
        }
        let record = try await install(fixture.v1, version: "1.0.0", entrySymbol: "createStatusBarPlugin")
        let bundle = installer.pluginsDirectory.appendingPathComponent("\(record.bundleName).statusplugin")
        // As if version 1 had loaded in an earlier run.
        try PluginUpdateBackups.shared.settle(bundle) {}
        _ = try await install(fixture.v2, version: "2.0.0", entrySymbol: "missingSymbol")

        env.loader.loadAll(
            into: env.registry, pluginsDirectory: installer.pluginsDirectory, store: installer.store,
            lockStore: PluginsManifestStore(
                manifestURL: installer.pluginsDirectory.appendingPathComponent("plugins.yml"),
                lockURL: installer.pluginsDirectory.appendingPathComponent("plugins-lock.yml")
            )
        )

        #expect(installer.store.record(forID: env.pluginID)?.version == "1.0.0")
        #expect(!env.loader.isLoaded(env.pluginID))
        #expect(env.loader.restartPendingIDs == [env.pluginID])
        guard case .restartRequired(env.pluginID)? = env.loader.loadResults.first?.error else {
            Issue.record("Unexpected results: \(env.loader.loadResults)")
            return
        }
    }

    @Test("Dev loading a rebuilt dylib asks for a restart")
    func devLoadOfRebuiltDylibThrows() async throws {
        let env = try await ReloadEnv.make()
        defer { env.cleanup() }
        try env.place(env.fixture.v1, version: "1.0.0")
        try env.loader.loadDev(bundleURL: env.bundleURL, into: env.registry)
        env.loader.markForRemoval(pluginID: env.pluginID, from: env.registry)

        try env.place(env.fixture.v2, version: "2.0.0")

        let error = #expect(throws: PluginLoadError.self) {
            try env.loader.loadDev(bundleURL: env.bundleURL, into: env.registry)
        }
        guard case .restartRequired(env.pluginID) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(!env.loader.isLoaded(env.pluginID))
    }

    @Test("A version waiting for a restart is reported as such, not as a failure")
    func restartMessages() {
        let manifest = DylibPluginManifest(
            id: "com.test.weather", name: "Weather", version: "2.0.0",
            statusBarKitVersion: statusBarKitVersion, swiftVersion: "6.2"
        )
        let running = PluginActivation.restartRequired(manifest, previousRunning: true)
        let stopped = PluginActivation.restartRequired(manifest, previousRunning: false)

        #expect(running.restartMessage(name: "Weather", newVersion: "2.0.0")
            == "Weather v2.0.0 is installed. The previous version keeps running until you restart StatusBar.")
        #expect(stopped.restartMessage(name: "Weather", newVersion: "2.0.0")
            == "Weather v2.0.0 is installed. Restart StatusBar to load it.")
        #expect(running.failureMessage(name: "Weather", newVersion: "2.0.0", previousVersion: "1.0.0") == nil)
        #expect(stopped.failureMessage(name: "Weather", newVersion: "2.0.0", previousVersion: nil) == nil)
        #expect(PluginActivation.loaded(manifest).restartMessage(name: "Weather", newVersion: "2.0.0") == nil)
    }

    @Test("`sbar plugins install` of an update to a running plugin succeeds and asks for a restart")
    func installCommandReportsRestart() async throws {
        let fixture = try await ReloadFixture.build.value
        let env = try PluginsSyncEnv.make()
        defer { env.cleanup() }
        let ids = try await ReloadEnv.make()
        defer { ids.cleanup() }
        for (tag, dylib) in [("1.0.0", fixture.v1), ("2.0.0", fixture.v2)] {
            try env.client.publish(
                owner: "alice", repo: "reload", tag: tag,
                zip: PluginArchiveTestSupport.makeZip(files: [
                    "x.statusplugin/manifest.json": ids.manifestData(version: tag),
                    "x.statusplugin/plugin.dylib": Data(contentsOf: dylib),
                ])
            )
        }
        // The handler activates through the shared loader, so version 1 runs there. It is loaded
        // into a registry of this test, never the shared one.
        let registry = WidgetRegistry(store: RecordingLayoutStore())
        let first = try await env.manager.add(source: "github:alice/reload", version: "1.0.0")
        let loaded = DylibPluginLoader.shared.activate(
            pluginID: ids.pluginID, bundleURL: env.bundleURL(first.record.bundleName), enabled: true,
            into: registry, store: env.store
        )
        try #require(isLoadedOutcome(loaded), "Unexpected outcome: \(loaded)")
        defer { DylibPluginLoader.shared.markForRemoval(pluginID: ids.pluginID, from: registry) }

        var toasts: [ToastRequest] = []
        var handler = PluginsInstallCommandHandler(manager: env.manager)
        handler.postToast = { toasts.append($0) }
        let payload = try await handler.handle(.pluginsInstall(source: "github:alice/reload", version: "2.0.0"))

        guard case let .pluginInstalled(installed) = payload else {
            Issue.record("Expected .pluginInstalled, got \(payload)")
            return
        }
        #expect(installed.version == "2.0.0")
        #expect(installed.restartRequired == true)
        #expect(toasts.map(\.title) == ["Restart StatusBar"])
        #expect(toasts.first?.message
            == "Reload Fixture v2.0.0 is installed. The previous version keeps running until you restart StatusBar.")
        #expect(registry.sfSymbolName(for: ReloadFixture.widgetID) == ReloadFixture.v1Symbol)

        // Installing the same version again changes nothing on disk, and it still waits.
        let again = try await handler.handle(.pluginsInstall(source: "github:alice/reload", version: "2.0.0"))
        guard case let .pluginInstalled(skipped) = again else {
            Issue.record("Expected .pluginInstalled, got \(again)")
            return
        }
        #expect(skipped.restartRequired == true)
        #expect(toasts.count == 1)
    }

    @Test("The plugin list follows what sync places over a running plugin, and what it puts back")
    func listReportsSyncedUpdate() async throws {
        let fixture = try await ReloadFixture.build.value
        let env = try PluginsSyncEnv.make()
        defer { env.cleanup() }
        let ids = try await ReloadEnv.make()
        defer { ids.cleanup() }
        for (tag, dylib) in [("1.0.0", fixture.v1), ("2.0.0", fixture.v2)] {
            try env.client.publish(
                owner: "alice", repo: "synced", tag: tag,
                zip: PluginArchiveTestSupport.makeZip(files: [
                    "x.statusplugin/manifest.json": ids.manifestData(version: tag),
                    "x.statusplugin/plugin.dylib": Data(contentsOf: dylib),
                ])
            )
        }
        func sync(to version: String) async throws -> [Bool?] {
            try env.manifestStore.saveManifest(PluginsManifest(plugins: [
                PluginsManifestEntry(source: "github:alice/synced", version: version),
            ]))
            let result = try await env.manager.sync()
            try #require(result.errors.isEmpty, "Unexpected errors: \(result.errors)")
            return env.manager.manifestEntryDTOs().map(\.restartRequired)
        }
        let registry = WidgetRegistry(store: RecordingLayoutStore())

        // A new plugin is only placed by the sync; the next start loads it.
        #expect(try await sync(to: "1.0.0") == [true])
        let loaded = DylibPluginLoader.shared.activate(
            pluginID: ids.pluginID, bundleURL: env.bundleURL(ids.pluginID), enabled: true,
            into: registry, store: env.store
        )
        try #require(isLoadedOutcome(loaded), "Unexpected outcome: \(loaded)")
        defer { DylibPluginLoader.shared.markForRemoval(pluginID: ids.pluginID, from: registry) }
        #expect(env.manager.manifestEntryDTOs().map(\.restartRequired) == [false])

        #expect(try await sync(to: "2.0.0") == [true])
        // Back to the version that is running.
        #expect(try await sync(to: "1.0.0") == [false])
    }

    @Test("A plugin that is turned off or failed to load does not wait for a restart")
    func notWaitingWhenRestartWouldNotHelp() async throws {
        let env = try PluginsSyncEnv.make()
        defer { env.cleanup() }
        let id = "com.test.unloadable.\(UUID().uuidString)"
        // The stand-in dylib passes the installer's checks, but cannot be opened.
        try env.client.publish(
            owner: "alice", repo: "unloadable", tag: "1.0.0",
            zip: PluginArchiveTestSupport.makePluginZip(id: id, folder: "x")
        )
        let record = try await env.manager.add(source: "github:alice/unloadable", version: "1.0.0").record
        #expect(env.manager.isWaitingForRestart(pluginID: id))

        env.store.setEnabled(false, for: id)
        #expect(!env.manager.isWaitingForRestart(pluginID: id))

        env.store.setEnabled(true, for: id)
        guard case .failed = await env.manager.activate(record) else {
            Issue.record("Expected the stand-in dylib not to load")
            return
        }
        #expect(!env.manager.isWaitingForRestart(pluginID: id))
        #expect(!env.manager.isWaitingForRestart(pluginID: "com.test.not-installed"))
    }

    @Test("The sync toast says placed versions load at a restart, and only then")
    func syncToastMentionsRestart() {
        let sentence = "Installed and updated plugins load when StatusBar restarts."
        var updated = PluginsSyncResult()
        updated.updated = ["com.test.weather"]

        #expect(PluginsSyncCommandHandler.resultMessage(updated) == "1 updated. \(sentence)")
        #expect(PluginsSyncCommandHandler.resultMessage(PluginsSyncResult()) == "Already up to date")
    }
}
