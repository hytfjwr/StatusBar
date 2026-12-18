import Foundation
@testable import StatusBar
import Testing

/// Size limits on downloads and archives, and which GitHub resource a release request names.
@MainActor
struct GitHubPluginInstallerLimitsTests {
    private func makeInstaller(
        _ client: FakePluginHTTPClient = FakePluginHTTPClient(),
        limits: PluginInstallLimits = .standard
    ) -> GitHubPluginInstaller {
        // These tests stop before anything is placed, so the plugins directory is never created.
        let unused = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return GitHubPluginInstaller(
            pluginsDirectory: unused,
            store: PluginStore(registryURL: unused.appendingPathComponent("registry.json")),
            client: client,
            limits: limits
        )
    }

    private func zip(_ files: [String: Data]) throws -> Data {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let source = temp.url.appendingPathComponent("src")
        for (path, contents) in files {
            let url = source.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: url)
        }
        let zipURL = temp.url.appendingPathComponent("out.zip")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = source
        process.arguments = ["-q", "-r", zipURL.path, "."]
        try process.run()
        process.waitUntilExit()
        return try Data(contentsOf: zipURL)
    }

    // MARK: - Download size

    @Test("A response body stops being read at the limit")
    func collectStopsAtLimit() async throws {
        let body = AsyncStream<UInt8> { continuation in
            for byte in 0 ..< 10 {
                continuation.yield(UInt8(byte))
            }
            continuation.finish()
        }
        await #expect(throws: GitHubPluginError.self) {
            _ = try await URLSessionPluginHTTPClient.collect(body, expectedLength: -1, maxBytes: 5)
        }
        let small = AsyncStream<UInt8> { continuation in
            continuation.yield(1)
            continuation.finish()
        }
        #expect(try await URLSessionPluginHTTPClient.collect(small, expectedLength: 1, maxBytes: 5) == Data([1]))
    }

    @Test("A declared length over the limit fails before reading")
    func collectRejectsDeclaredLength() async {
        let neverEnds = AsyncStream<UInt8> { _ in }
        await #expect(throws: GitHubPluginError.self) {
            _ = try await URLSessionPluginHTTPClient.collect(neverEnds, expectedLength: 6, maxBytes: 5)
        }
    }

    @Test("An oversized plugin download is refused")
    func oversizedDownload() async {
        let client = FakePluginHTTPClient()
        let url = FakePluginHTTPClient.assetURL(owner: "o", repo: "r", tag: "1.0.0")
        client.set(url, body: Data(count: 2_048))
        var limits = PluginInstallLimits.standard
        limits.maxDownloadBytes = 1_024
        let error = await #expect(throws: GitHubPluginError.self) {
            _ = try await makeInstaller(client, limits: limits).downloadAsset(url: url)
        }
        guard case .responseTooLarge(limit: 1_024) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    // MARK: - Archive size

    @Test("An archive with too many entries is refused before extraction")
    func tooManyEntries() async throws {
        var limits = PluginInstallLimits.standard
        limits.maxEntries = 3
        let archive = try zip([
            "p.statusplugin/manifest.json": Data("{}".utf8),
            "p.statusplugin/plugin.dylib": Data("x".utf8),
            "p.statusplugin/a": Data(),
            "p.statusplugin/b": Data(),
        ])
        await #expect(throws: GitHubPluginError.self) {
            _ = try await makeInstaller(limits: limits).extractAndValidate(zipData: archive, assetName: "p.zip")
        }
    }

    @Test("An archive that expands past the limit is refused before extraction")
    func expandsTooFar() async throws {
        var limits = PluginInstallLimits.standard
        limits.maxExtractedBytes = 16 * 1_024
        let archive = try zip([
            "p.statusplugin/manifest.json": Data("{}".utf8),
            "p.statusplugin/plugin.dylib": Data(count: 64 * 1_024),
        ])
        // Zeros compress well: the download itself is small.
        #expect(archive.count < limits.maxExtractedBytes)
        let error = await #expect(throws: GitHubPluginError.self) {
            _ = try await makeInstaller(limits: limits).extractAndValidate(zipData: archive, assetName: "p.zip")
        }
        guard case .archiveTooLarge = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("A manifest.json over the limit is refused")
    func oversizedManifest() async throws {
        var limits = PluginInstallLimits.standard
        limits.maxManifestBytes = 100
        let installer = makeInstaller(limits: limits)
        let archive = try zip([
            "p.statusplugin/manifest.json": Data(repeating: UInt8(ascii: " "), count: 200),
            "p.statusplugin/plugin.dylib": Data("x".utf8),
        ])
        let (bundle, tempDir) = try await installer.extractAndValidate(zipData: archive, assetName: "p.zip")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        #expect(throws: GitHubPluginError.self) {
            _ = try installer.validateBundle(bundle)
        }
    }

    // MARK: - Release requests

    @Test("Tags become one path segment", arguments: [
        ("1.2.0", "1.2.0"),
        ("v1.2.0", "v1.2.0"),
        ("release/1.0", "release%2F1.0"),
        ("1.0+build", "1.0%2Bbuild"),
    ])
    func tagSegment(tag: String, segment: String) throws {
        #expect(try GitHubPluginInstaller.releaseTagPathSegment(tag) == segment)
    }

    @Test("Tags with empty, . or .. parts are refused", arguments: ["", ".", "..", "../x", "a/../b", "./a", "a/", "/a"])
    func tagTraversal(tag: String) {
        #expect(throws: GitHubPluginError.self) {
            _ = try GitHubPluginInstaller.releaseTagPathSegment(tag)
        }
    }

    @Test("A release tag containing a slash is requested encoded")
    func slashTagRequested() async throws {
        let client = FakePluginHTTPClient()
        client.set(
            "https://api.github.com/repos/o/r/releases/tags/release%2F1.0",
            body: FakePluginHTTPClient.releaseJSON(owner: "o", repo: "r", tag: "release/1.0")
        )
        let release = try await makeInstaller(client).resolveRelease(owner: "o", repo: "r", version: "release/1.0")
        #expect(release.tagName == "release/1.0")
    }

    @Test("A release of another repository is refused")
    func releaseOfOtherRepository() async {
        let client = FakePluginHTTPClient()
        client.set(
            "https://api.github.com/repos/o/r/releases/latest",
            body: FakePluginHTTPClient.releaseJSON(owner: "evil", repo: "r", tag: "1.0.0")
        )
        let error = await #expect(throws: GitHubPluginError.self) {
            _ = try await makeInstaller(client).resolveRelease(owner: "o", repo: "r", version: nil)
        }
        guard case .releaseMismatch(expected: "o/r", found: "evil/r") = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("A release with another tag than the one asked for is refused")
    func releaseWithOtherTag() async {
        let client = FakePluginHTTPClient()
        let other = FakePluginHTTPClient.releaseJSON(owner: "o", repo: "r", tag: "2.0.0")
        client.set("https://api.github.com/repos/o/r/releases/tags/1.0.0", body: other)
        client.set("https://api.github.com/repos/o/r/releases/tags/v1.0.0", body: other)
        await #expect(throws: GitHubPluginError.self) {
            _ = try await makeInstaller(client).resolveRelease(owner: "o", repo: "r", version: "1.0.0")
        }
    }

    @Test("Repository names are compared without case")
    func releaseOwnerCase() async throws {
        let client = FakePluginHTTPClient()
        client.set(
            "https://api.github.com/repos/owner/repo/releases/latest",
            body: FakePluginHTTPClient.releaseJSON(owner: "Owner", repo: "Repo", tag: "1.0.0")
        )
        let release = try await makeInstaller(client).resolveRelease(owner: "owner", repo: "repo", version: nil)
        #expect(release.tagName == "1.0.0")
    }

    @Test("An asset outside the repository's release downloads is refused")
    func assetOfOtherRepository() throws {
        try GitHubPluginInstaller.checkAssetURL(
            "https://github.com/Owner/Repo/releases/download/1.0.0/p.statusplugin.zip", owner: "owner", repo: "repo"
        )
        #expect(throws: GitHubPluginError.self) {
            try GitHubPluginInstaller.checkAssetURL(
                "https://github.com/evil/repo/releases/download/1.0.0/p.statusplugin.zip", owner: "owner", repo: "repo"
            )
        }
    }
}
