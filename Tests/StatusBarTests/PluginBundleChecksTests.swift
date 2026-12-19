import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

@MainActor
struct PluginBundleChecksTests {

    // MARK: - Helpers

    nonisolated private static let machOHeader = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01])

    /// Create a bundle directory with the given files (relative path → contents, permissions).
    private func makeBundle(
        in temp: PluginTestSupport.TempDir,
        files: [String: (Data, Int)]
    ) throws -> URL {
        let fm = FileManager.default
        let bundle = temp.url.appendingPathComponent("p.statusplugin")
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        for (path, (contents, permissions)) in files {
            let url = bundle.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        }
        return bundle
    }

    private func manifestData(statusBarKitVersion: String = statusBarKitVersion) throws -> Data {
        try JSONEncoder().encode(DylibPluginManifest(
            id: "com.test.plugin",
            name: "Test Plugin",
            version: "1.0.0",
            statusBarKitVersion: statusBarKitVersion,
            swiftVersion: "6.2"
        ))
    }

    private func unexpectedCode(_ error: (any Error)?) -> [String]? {
        guard case let .unexpectedCode(paths) = error as? PluginLoadError else {
            return nil
        }
        return paths
    }

    // MARK: - Compatibility

    @Test("Compatibility follows semver against the host version", arguments: [
        ("1.10.3", true),
        ("1.10.0", true),
        ("1.0", true),
        ("1.11.0", false),
        ("2.0.0", false),
        ("0.9.0", false),
    ])
    func compatibility(pluginVersion: String, expected: Bool) {
        #expect(PluginBundleChecks.isCompatible(pluginKitVersion: pluginVersion, hostKitVersion: "1.10.3") == expected)
    }

    /// The installer used to skip the check when the version did not parse, then the loader
    /// refused the same plugin, leaving an installed plugin that never loads.
    @Test(
        "A version that does not parse is incompatible",
        arguments: ["1", "latest", "", "unknown", "1.10.3-beta", "1.10.3+build.5", "1.x.3"]
    )
    func unparseableVersionIsIncompatible(pluginVersion: String) {
        #expect(!PluginBundleChecks.isCompatible(pluginKitVersion: pluginVersion, hostKitVersion: "1.10.3"))
    }

    @Test("Installer refuses a bundle whose StatusBarKit version does not parse")
    func installerRejectsUnparseableVersion() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (manifestData(statusBarKitVersion: "latest"), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
        ])
        #expect(throws: PluginCompatibilityError.unreadablePluginVersion("latest")) {
            try GitHubPluginInstaller.shared.validateBundle(bundle)
        }
    }

    @Test("An unparseable host version refuses every plugin")
    func unparseableHostVersion() {
        #expect(throws: PluginCompatibilityError.unreadableHostVersion("1.10.3-beta")) {
            try PluginBundleChecks.checkCompatibility(pluginKitVersion: "1.10.0", hostKitVersion: "1.10.3-beta")
        }
    }

    // MARK: - Dylib selection

    @Test("Selects plugin.dylib next to non-code resources")
    func selectsPluginDylib() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
            "Resources/icon.png": (Data([0x89, 0x50, 0x4E, 0x47]), 0o644),
        ])
        let url = try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: false)
        #expect(url.lastPathComponent == "plugin.dylib")
    }

    @Test("Rejects any code besides plugin.dylib", arguments: [
        ("other.dylib", machOHeader, 0o644),
        ("Frameworks/Helper.dylib", machOHeader, 0o644),
        ("helper", Data("#!/bin/sh\n".utf8), 0o755),
        ("data.bin", machOHeader, 0o644),
        ("module.so", Data("x".utf8), 0o644),
    ])
    func rejectsOtherCode(path: String, contents: Data, permissions: Int) throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
            path: (contents, permissions),
        ])
        for allowLegacyName in [false, true] {
            let error = #expect(throws: PluginLoadError.self) {
                try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: allowLegacyName)
            }
            #expect(unexpectedCode(error) == [path])
        }
    }

    @Test("The development loader judges a symbolic link by its target, not by the link's own execute bits")
    func symlinkJudgedByTarget() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
            "icon.png": (Data([0x89, 0x50, 0x4E, 0x47]), 0o644),
        ])
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: bundle.appendingPathComponent("alias.png").path, withDestinationPath: "icon.png")
        #expect(try PluginBundleChecks.dylibURL(
            in: bundle, allowLegacyName: true, followLinks: true
        ).lastPathComponent == "plugin.dylib")

        try Self.machOHeader.write(to: bundle.appendingPathComponent("helper.bin"))
        try fm.removeItem(at: bundle.appendingPathComponent("icon.png"))
        try fm.createSymbolicLink(atPath: bundle.appendingPathComponent("icon.png").path, withDestinationPath: "helper.bin")
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true, followLinks: true)
        }
        #expect(unexpectedCode(error) == ["alias.png", "helper.bin", "icon.png"])
    }

    // MARK: - Links and special files

    private func unsafeEntry(_ error: (any Error)?) -> String? {
        guard case let .unsafeBundleEntry(path) = error as? PluginLoadError else {
            return nil
        }
        return path
    }

    @Test("Rejects a symbolic link anywhere in an installed bundle")
    func rejectsLinkInBundle() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
            "Resources/icon.png": (Data([0x89, 0x50]), 0o644),
        ])
        try FileManager.default.createSymbolicLink(
            atPath: bundle.appendingPathComponent("Resources/alias.png").path, withDestinationPath: "icon.png"
        )
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        }
        #expect(unsafeEntry(error) == "Resources/alias.png")
    }

    @Test("Rejects plugin.dylib that links to a library outside the bundle")
    func rejectsLinkedDylib() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let outside = temp.url.appendingPathComponent("outside.dylib")
        try Self.machOHeader.write(to: outside)
        let bundle = try makeBundle(in: temp, files: ["manifest.json": (Data("{}".utf8), 0o644)])
        try FileManager.default.createSymbolicLink(
            at: bundle.appendingPathComponent("plugin.dylib"), withDestinationURL: outside
        )
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        }
        #expect(unsafeEntry(error) == "plugin.dylib")
    }

    @Test("Rejects a folder named plugin.dylib")
    func rejectsDylibFolder() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib/readme.txt": (Data("x".utf8), 0o644),
        ])
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        }
        #expect(unsafeEntry(error) == "plugin.dylib")
    }

    @Test("Rejects a FIFO without reading from it, in both loaders", arguments: [false, true])
    func rejectsFIFO(followLinks: Bool) throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
        ])
        #expect(mkfifo(bundle.appendingPathComponent("pipe").path, 0o644) == 0)
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true, followLinks: followLinks)
        }
        #expect(unsafeEntry(error) == "pipe")
    }

    @Test("A folder that cannot be read fails the check instead of passing as harmless")
    func unreadableFolder() throws {
        let temp = PluginTestSupport.makeTempDir()
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
            "Hidden/payload.bin": (Self.machOHeader, 0o644),
        ])
        let hidden = bundle.appendingPathComponent("Hidden")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: hidden.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hidden.path)
            temp.cleanup()
        }
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        }
        guard case .unreadableBundle = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("The loader refuses a manifest.json that is a link or a FIFO before reading it")
    func loaderRefusesSpecialManifest() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let real = temp.url.appendingPathComponent("manifest.json")
        try manifestData().write(to: real)
        let linked = try makeBundle(in: temp, files: ["plugin.dylib": (Self.machOHeader, 0o755)])
        try FileManager.default.createSymbolicLink(
            at: linked.appendingPathComponent("manifest.json"), withDestinationURL: real
        )
        let linkError = #expect(throws: PluginLoadError.self) {
            try DylibPluginLoader.shared.load(bundleURL: linked, into: WidgetRegistry.shared)
        }
        #expect(unsafeEntry(linkError) == "manifest.json")

        try FileManager.default.removeItem(at: linked.appendingPathComponent("manifest.json"))
        #expect(mkfifo(linked.appendingPathComponent("manifest.json").path, 0o644) == 0)
        let fifoError = #expect(throws: PluginLoadError.self) {
            try DylibPluginLoader.shared.load(bundleURL: linked, into: WidgetRegistry.shared)
        }
        #expect(unsafeEntry(fifoError) == "manifest.json")
    }

    @Test("A bundle that is a symbolic link to a folder is refused by the loader and the checks")
    func refusesLinkedBundle() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let real = try makeBundle(in: temp, files: [
            "manifest.json": (manifestData(), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
        ])
        let linked = temp.url.appendingPathComponent("linked.statusplugin")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: real)

        for error in [
            #expect(throws: PluginLoadError.self) {
                try DylibPluginLoader.shared.load(bundleURL: linked, into: WidgetRegistry.shared)
            },
            #expect(throws: PluginLoadError.self) {
                try PluginBundleChecks.dylibURL(in: linked, allowLegacyName: true)
            },
        ] {
            guard case .bundleNotAFolder("linked.statusplugin") = error else {
                Issue.record("Unexpected error: \(String(describing: error))")
                continue
            }
        }
    }

    /// The manifest's `sha256` is written by the plugin itself, so it is not an integrity check.
    @Test("The loader ignores the manifest's own sha256")
    func loaderIgnoresManifestHash() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let manifest = try JSONEncoder().encode(DylibPluginManifest(
            id: "com.test.stalehash",
            name: "Stale Hash",
            version: "1.0.0",
            statusBarKitVersion: statusBarKitVersion,
            swiftVersion: "6.2",
            sha256: String(repeating: "0", count: 64)
        ))
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (manifest, 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
        ])
        // The fixture is only a Mach-O header, so loading gets as far as dlopen.
        let error = #expect(throws: PluginLoadError.self) {
            try DylibPluginLoader.shared.load(bundleURL: bundle, into: WidgetRegistry.shared)
        }
        guard case .dlopenFailed = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("Loader still loads a bundle whose only dylib has another name; installer does not")
    func legacyDylibName() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "libMyPlugin.dylib": (Self.machOHeader, 0o755),
        ])
        let url = try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        #expect(url.lastPathComponent == "libMyPlugin.dylib")

        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: false)
        }
        #expect(unexpectedCode(error) == ["libMyPlugin.dylib"])
    }

    @Test("Loader refuses a legacy bundle with two dylibs instead of picking one")
    func legacyWithTwoDylibs() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (Data("{}".utf8), 0o644),
            "a.dylib": (Self.machOHeader, 0o755),
            "b.dylib": (Self.machOHeader, 0o755),
        ])
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        }
        #expect(unexpectedCode(error) == ["a.dylib", "b.dylib"])
    }

    @Test("Reports a missing dylib")
    func missingDylib() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: ["manifest.json": (Data("{}".utf8), 0o644)])
        let error = #expect(throws: PluginLoadError.self) {
            try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
        }
        guard case .dylibNotFound = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("Installer refuses a bundle that ships another dylib")
    func installerRejectsExtraDylib() throws {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let bundle = try makeBundle(in: temp, files: [
            "manifest.json": (manifestData(), 0o644),
            "plugin.dylib": (Self.machOHeader, 0o755),
            "payload.dylib": (Self.machOHeader, 0o755),
        ])
        let error = #expect(throws: PluginLoadError.self) {
            try GitHubPluginInstaller.shared.validateBundle(bundle)
        }
        #expect(unexpectedCode(error) == ["payload.dylib"])
    }
}
