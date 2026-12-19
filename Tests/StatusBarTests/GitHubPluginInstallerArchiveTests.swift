import Foundation
@testable import StatusBar
import Testing

@MainActor
struct GitHubPluginInstallerArchiveTests {
    let installer = GitHubPluginInstaller.shared

    // MARK: - Helpers

    /// Build a zip from files laid out under a temp directory. `files` maps relative paths to
    /// contents; `links` maps relative paths to symlink targets. Symlinks are stored as links.
    private func makeZip(files: [String: String], links: [String: String] = [:]) throws -> Data {
        let temp = PluginTestSupport.makeTempDir()
        defer { temp.cleanup() }
        let fm = FileManager.default
        let source = temp.url.appendingPathComponent("src")
        for (path, contents) in files {
            let url = source.appendingPathComponent(path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(contents.utf8).write(to: url)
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

    private func extract(_ zip: Data) async throws -> URL {
        let (bundle, tempDir) = try await installer.extractAndValidate(zipData: zip, assetName: "p.statusplugin.zip")
        try? FileManager.default.removeItem(at: tempDir)
        return bundle
    }

    private let validFiles = [
        "p.statusplugin/manifest.json": "{}",
        "p.statusplugin/plugin.dylib": "dylib",
    ]

    // MARK: - Archive contents

    @Test("Accepts an archive with exactly one top-level bundle")
    func acceptsSingleBundle() async throws {
        let bundle = try await extract(makeZip(files: validFiles))
        #expect(bundle.lastPathComponent == "p.statusplugin")
    }

    @Test("Rejects a symbolic link inside the bundle")
    func rejectsSymlinkInBundle() async throws {
        // The target stays inside the archive: unzip may refuse to create links that leave the
        // extraction directory, and the walk must reject a link whatever it points at.
        let zip = try makeZip(
            files: ["p.statusplugin/manifest.json": "{}", "payload.dylib": "dylib"],
            links: ["p.statusplugin/plugin.dylib": "../payload.dylib"]
        )
        let error = await #expect(throws: GitHubPluginError.self) { try await extract(zip) }
        guard case let .unsafeArchiveEntry(entry) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
        #expect(entry == "p.statusplugin/plugin.dylib")
    }

    @Test("Rejects a symbolic link next to the bundle, even one that points inside the archive")
    func rejectsSymlinkOutsideBundle() async throws {
        let zip = try makeZip(files: validFiles, links: ["alias": "p.statusplugin"])
        let error = await #expect(throws: GitHubPluginError.self) { try await extract(zip) }
        guard case .unsafeArchiveEntry = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("Rejects an archive with more than one bundle")
    func rejectsTwoBundles() async throws {
        var files = validFiles
        files["q.statusplugin/manifest.json"] = "{}"
        let zip = try makeZip(files: files)
        let error = await #expect(throws: GitHubPluginError.self) { try await extract(zip) }
        guard case .pluginBundleCount(2) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("Rejects an archive whose bundle contains another bundle")
    func rejectsNestedBundle() async throws {
        var files = validFiles
        files["p.statusplugin/inner.statusplugin/manifest.json"] = "{}"
        let zip = try makeZip(files: files)
        let error = await #expect(throws: GitHubPluginError.self) { try await extract(zip) }
        guard case .pluginBundleCount(2) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    @Test("Rejects an archive without a top-level bundle")
    func rejectsMissingBundle() async throws {
        let zip = try makeZip(files: ["dir/p.statusplugin/manifest.json": "{}", "readme.txt": "x"])
        let error = await #expect(throws: GitHubPluginError.self) { try await extract(zip) }
        guard case .pluginBundleCount(0) = error else {
            Issue.record("Unexpected error: \(String(describing: error))")
            return
        }
    }

    // MARK: - Download hosts

    @Test("Trusts https URLs on the allowed GitHub hosts", arguments: [
        "https://github.com/owner/repo/releases/download/v1.0.0/p.statusplugin.zip",
        "https://release-assets.githubusercontent.com/github-production-release-asset/1/2?sig=x",
        "https://objects.githubusercontent.com/github-production-release-asset-2e65be/1/2",
    ])
    func trustsGitHubHosts(url: String) throws {
        #expect(try GitHubPluginInstaller.isTrustedDownloadURL(#require(URL(string: url))))
    }

    @Test("Rejects plain http and other hosts", arguments: [
        "http://github.com/owner/repo/releases/download/v1.0.0/p.statusplugin.zip",
        "http://release-assets.githubusercontent.com/asset",
        "https://evil.example.com/p.statusplugin.zip",
        "https://github.com.evil.example.com/p.statusplugin.zip",
        "https://raw.githubusercontent.com/owner/repo/main/p.statusplugin.zip",
        "file:///tmp/p.statusplugin.zip",
    ])
    func rejectsOtherURLs(url: String) throws {
        #expect(try !GitHubPluginInstaller.isTrustedDownloadURL(#require(URL(string: url))))
    }

    @Test("Redirect guard follows a redirect to an allowed host")
    func redirectGuardAllowsTrustedHop() async throws {
        let target = try #require(URL(string: "https://release-assets.githubusercontent.com/asset?sig=x"))
        let result = try await redirect(to: target)
        #expect(result.request?.url == target)
        #expect(result.guard.rejectedURL == nil)
    }

    @Test("Redirect guard stops a redirect to a host outside the allowlist", arguments: [
        "https://evil.example.com/asset",
        "http://release-assets.githubusercontent.com/asset",
    ])
    func redirectGuardStopsUntrustedHop(url: String) async throws {
        let target = try #require(URL(string: url))
        let result = try await redirect(to: target)
        #expect(result.request == nil)
        #expect(result.guard.rejectedURL == target)
    }

    private func redirect(to target: URL) async throws -> (request: URLRequest?, guard: DownloadRedirectGuard) {
        let source = try #require(URL(string: "https://github.com/owner/repo/releases/download/v1/p.statusplugin.zip"))
        let response = try #require(HTTPURLResponse(
            url: source, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": target.absoluteString]
        ))
        let task = URLSession.shared.dataTask(with: source)
        defer { task.cancel() }
        let redirectGuard = DownloadRedirectGuard()
        let request = await redirectGuard.urlSession(
            URLSession.shared, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: target)
        )
        return (request, redirectGuard)
    }
}
