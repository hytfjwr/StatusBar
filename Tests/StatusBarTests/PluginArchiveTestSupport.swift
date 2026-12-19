import Foundation
@testable import StatusBar
import StatusBarKit
import Testing

/// Builds `.statusplugin.zip` fixtures for the installer tests.
@MainActor
enum PluginArchiveTestSupport {
    /// Start of a 64-bit Mach-O file, enough for the bundle checks (the installer never dlopens).
    nonisolated static let machOHeader = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01])

    /// Zip files laid out under a temp directory. `files` maps relative paths to contents;
    /// `links` maps relative paths to symlink targets, which are stored as links.
    static func makeZip(files: [String: Data], links: [String: String] = [:]) throws -> Data {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let fm = FileManager.default
        let source = temp.url.appendingPathComponent("src")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        for (path, contents) in files {
            let url = source.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
        }
        for (path, target) in links {
            let url = source.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: url.path, withDestinationPath: target)
        }
        let zipURL = temp.url.appendingPathComponent("out.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = ["-q", "-r", "-y", zipURL.path, "."]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try Data(contentsOf: zipURL)
    }

    static func manifestData(id: String, version: String = "1.0.0") throws -> Data {
        try JSONEncoder().encode(DylibPluginManifest(
            id: id,
            name: "Test Plugin",
            version: version,
            statusBarKitVersion: statusBarKitVersion,
            swiftVersion: "6.2"
        ))
    }

    /// A zip holding one valid bundle in `folder` (the archive's folder name, without
    /// `.statusplugin`) for plugin `id`.
    static func makePluginZip(id: String, folder: String, version: String = "1.0.0") throws -> Data {
        try makeZip(files: [
            "\(folder).statusplugin/manifest.json": manifestData(id: id, version: version),
            "\(folder).statusplugin/plugin.dylib": machOHeader,
        ])
    }

    /// An installer writing to a temp plugins directory and registry instead of the user's.
    struct InstallerEnv {
        let installer: GitHubPluginInstaller
        let store: PluginStore
        let pluginsDirectory: URL
        let cleanup: @Sendable () -> Void

        func install(_ zip: Data, repo: String = "repo", version: String = "1.0.0") async throws -> InstalledPluginRecord {
            try await installer.installFromZipData(
                zipData: zip, assetName: "x.statusplugin.zip", owner: "owner", repo: repo, resolvedVersion: version
            ).record
        }
    }

    static func makeInstallerEnv() throws -> InstallerEnv {
        let temp = PluginTestSupport.makeTempDir()
        let pluginsDirectory = temp.url.appendingPathComponent("plugins")
        try FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let store = PluginStore(registryURL: pluginsDirectory.appendingPathComponent("registry.json"))
        let installer = GitHubPluginInstaller(pluginsDirectory: pluginsDirectory, store: store)
        return InstallerEnv(installer: installer, store: store, pluginsDirectory: pluginsDirectory, cleanup: temp.cleanup)
    }

    /// Write an installed bundle for plugin `id` directly into `pluginsDirectory`.
    static func writeInstalledBundle(id: String, named name: String, in pluginsDirectory: URL) throws {
        let bundle = pluginsDirectory.appendingPathComponent("\(name).statusplugin")
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: true)
        try manifestData(id: id).write(to: bundle.appendingPathComponent("manifest.json"))
        try machOHeader.write(to: bundle.appendingPathComponent("plugin.dylib"))
    }

    static func installedManifestID(named name: String, in pluginsDirectory: URL) throws -> String {
        let url = pluginsDirectory.appendingPathComponent("\(name).statusplugin/manifest.json")
        return try JSONDecoder().decode(DylibPluginManifest.self, from: Data(contentsOf: url)).id
    }
}
