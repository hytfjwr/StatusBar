import Foundation
@testable import StatusBar
import Testing

@MainActor
struct GitHubPluginInstallerTests {
    let installer = GitHubPluginInstaller.shared

    // MARK: - parseGitHubURL — valid inputs

    @Test("Parses full HTTPS URL")
    func fullHTTPS() throws {
        let (owner, repo) = try installer.parseGitHubURL("https://github.com/owner/repo")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    @Test("Parses URL with .git suffix")
    func gitSuffix() throws {
        let (owner, repo) = try installer.parseGitHubURL("https://github.com/owner/repo.git")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    @Test("Parses URL without scheme")
    func noScheme() throws {
        let (owner, repo) = try installer.parseGitHubURL("github.com/owner/repo")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    @Test("Parses short owner/repo format")
    func shortFormat() throws {
        let (owner, repo) = try installer.parseGitHubURL("owner/repo")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    @Test("Parses URL with trailing slash")
    func trailingSlash() throws {
        let (owner, repo) = try installer.parseGitHubURL("https://github.com/owner/repo/")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    @Test("Parses HTTP URL")
    func httpURL() throws {
        let (owner, repo) = try installer.parseGitHubURL("http://github.com/owner/repo")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    @Test("Parses URL with extra path segments (ignores extras)")
    func extraPathSegments() throws {
        let (owner, repo) = try installer.parseGitHubURL("https://github.com/owner/repo/releases/latest")
        #expect(owner == "owner")
        #expect(repo == "repo")
    }

    // MARK: - parseGitHubURL — invalid inputs

    @Test("Rejects single component", arguments: [
        "owner",
        "https://github.com/owner",
        "github.com/owner",
    ])
    func rejectsSingleComponent(url: String) {
        #expect(throws: GitHubPluginError.self) {
            try installer.parseGitHubURL(url)
        }
    }

    @Test("Rejects empty string")
    func rejectsEmpty() {
        #expect(throws: GitHubPluginError.self) {
            try installer.parseGitHubURL("")
        }
    }

    @Test("Rejects non-GitHub host", arguments: [
        "https://evil.com/owner/repo",
        "https://gitlab.com/owner/repo",
        "https://evil.com/github.com/owner/repo",
    ])
    func rejectsNonGitHubHost(url: String) {
        #expect(throws: GitHubPluginError.self) {
            try installer.parseGitHubURL(url)
        }
    }

    @Test("Rejects owner/repo with path traversal or special characters", arguments: [
        "../../etc/passwd",
        "owner/../evil/repo",
        "owner with spaces/repo",
        "owner;rm -rf/repo",
    ])
    func rejectsUnsafeOwnerRepo(url: String) {
        #expect(throws: GitHubPluginError.self) {
            try installer.parseGitHubURL(url)
        }
    }

    // MARK: - needsUpdate — version comparison

    @Test("Detects update regardless of v prefix format", arguments: [
        // (installed, latestTag, expectedNeedsUpdate)
        ("0.1.0", "v1.0.0", true), // typical: manifest no-v, tag v-prefixed
        ("v0.1.0", "v1.0.0", true), // both v-prefixed
        ("0.1.0", "1.0.0", true), // neither prefixed
    ])
    func detectsUpdate(installed: String, latestTag: String, expected: Bool) {
        #expect(GitHubPluginInstaller.needsUpdate(installed: installed, latestTag: latestTag) == expected)
    }

    @Test("No update when latest is older (downgrade)", arguments: [
        ("2.0.0", "v1.0.0", false),
        ("1.1.0", "1.0.0", false),
        ("1.0.1", "v1.0.0", false),
    ])
    func noDowngradeUpdate(installed: String, latestTag: String, expected: Bool) {
        #expect(GitHubPluginInstaller.needsUpdate(installed: installed, latestTag: latestTag) == expected)
    }

    @Test("No false update when versions match despite format difference", arguments: [
        // The root cause bug: manifest "v1.0.0" vs tag "v1.0.0" → tag trimmed to "1.0.0"
        // but installed wasn't trimmed, so "v1.0.0" != "1.0.0" showed a phantom update.
        ("1.0.0", "v1.0.0", false), // registry stores tag-normalized, tag v-prefixed
        ("v1.0.0", "1.0.0", false), // legacy record with v, tag without
        ("1.0.0", "1.0.0", false), // identical
        ("V1.0.0", "v1.0.0", false), // uppercase V
    ])
    func noFalseUpdate(installed: String, latestTag: String, expected: Bool) {
        #expect(GitHubPluginInstaller.needsUpdate(installed: installed, latestTag: latestTag) == expected)
    }

    @Test("Versions that cannot be ordered are never offered as an update", arguments: [
        ("1.0.0", "v2.0.0-beta"),
        ("1.0.0-beta", "1.0.0"),
        ("1.0.0", "2024-05-01"),
        ("1.0.0", "nightly"),
        ("abc", "def"),
    ])
    func unorderableVersionsAreUnknown(installed: String, latestTag: String) {
        #expect(!GitHubPluginInstaller.needsUpdate(installed: installed, latestTag: latestTag))
    }

    // MARK: - Rate limit

    private func rateLimitedResponse(_ headers: [String: String]) throws -> HTTPURLResponse {
        let url = try #require(URL(string: "https://api.github.com/repos/o/r/releases/latest"))
        return try #require(HTTPURLResponse(url: url, statusCode: 403, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    @Test("Reads the reset time from x-ratelimit-reset")
    func rateLimitResetHeader() throws {
        let response = try rateLimitedResponse(["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000000"])
        #expect(GitHubPluginInstaller.rateLimitReset(from: response) == Date(timeIntervalSince1970: 1_700_000_000))
    }

    @Test("Prefers retry-after, sent for secondary rate limits")
    func rateLimitRetryAfter() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let response = try rateLimitedResponse(["Retry-After": "60", "X-RateLimit-Reset": "1700000000"])
        #expect(GitHubPluginInstaller.rateLimitReset(from: response, now: now) == Date(timeIntervalSince1970: 1_060))
    }

    @Test("No reset time when the response gives none")
    func rateLimitNoHeaders() throws {
        #expect(try GitHubPluginInstaller.rateLimitReset(from: rateLimitedResponse([:])) == nil)
    }

    @Test("The rate-limit message says what happened and when to retry, and does not mention tokens")
    func rateLimitMessage() throws {
        let reset = Date(timeIntervalSince1970: 1_700_000_000)
        let withReset = try #require(GitHubPluginError.rateLimited(resetAt: reset).errorDescription)
        #expect(withReset.contains("unauthenticated requests"))
        #expect(withReset.contains(reset.formatted(date: .omitted, time: .shortened)))

        let withoutReset = try #require(GitHubPluginError.rateLimited(resetAt: nil).errorDescription)
        #expect(withoutReset.contains("try again"))
        for message in [withReset, withoutReset] {
            #expect(!message.localizedCaseInsensitiveContains("token"))
        }
    }

    @Test("Only one leading v is dropped from a version, so malformed tags stay malformed")
    func normalizeVersionDropsOneLeadingV() {
        #expect(GitHubPluginInstaller.normalizeVersion("v1.2.3") == "1.2.3")
        #expect(GitHubPluginInstaller.normalizeVersion("V1.2.3") == "1.2.3")
        #expect(GitHubPluginInstaller.normalizeVersion("vv1.2.3") == "v1.2.3")
        #expect(GitHubPluginInstaller.normalizeVersion("1.2.3v") == "1.2.3v")
        #expect(!GitHubPluginInstaller.needsUpdate(installed: "1.0.0", latestTag: "1.2.3v"))
        #expect(!GitHubPluginInstaller.needsUpdate(installed: "1.0.0", latestTag: "vv1.2.3"))
    }
}
