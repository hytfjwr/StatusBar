import CryptoKit
import Foundation
import OSLog
import StatusBarKit
import Synchronization

private let logger = Logger(subsystem: "com.statusbar", category: "GitHubPluginInstaller")

// MARK: - GitHubPluginError

enum GitHubPluginError: Error, LocalizedError {
    case invalidURL(String)
    case networkError(any Error)
    case noReleaseFound
    case noPluginAsset
    case downloadFailed
    case extractionFailed(any Error)
    case manifestMissing
    case incompatibleVersion(required: String, current: String)
    case untrustedDownloadURL(String)
    case rateLimited
    case zipSHA256Mismatch(expected: String, actual: String)
    case unsafeArchiveEntry(String)
    case pluginBundleCount(Int)
    case responseTooLarge(limit: Int)
    case archiveTooLarge(String)
    case invalidReleaseTag(String)
    case releaseMismatch(expected: String, found: String)

    var errorDescription: String? {
        switch self {
        case let .invalidURL(url):
            "Invalid GitHub URL: \(url)"
        case let .networkError(error):
            "Network error: \(error.localizedDescription)"
        case .noReleaseFound:
            "No releases found for this repository"
        case .noPluginAsset:
            "No .statusplugin.zip asset found in the latest release"
        case .downloadFailed:
            "Failed to download plugin asset"
        case let .extractionFailed(error):
            "Failed to extract plugin: \(error.localizedDescription)"
        case .manifestMissing:
            "Downloaded plugin does not contain a valid manifest.json"
        case let .incompatibleVersion(required, current):
            "Plugin requires StatusBarKit \(required), but app has \(current)"
        case let .untrustedDownloadURL(url):
            "Download URL is not from a trusted GitHub domain: \(url)"
        case .rateLimited:
            "GitHub API rate limit exceeded. Try again later or configure a personal access token."
        case let .zipSHA256Mismatch(expected, actual):
            "Lockfile SHA-256 mismatch — expected \(expected), got \(actual)"
        case let .unsafeArchiveEntry(path):
            "Plugin archive contains a symbolic link or a path outside the archive: \(path)"
        case let .pluginBundleCount(count):
            "Plugin archive must contain exactly one .statusplugin bundle, found \(count)"
        case let .responseTooLarge(limit):
            "The download from GitHub is larger than the \(Self.formatBytes(limit)) limit for plugins"
        case let .archiveTooLarge(reason):
            "Plugin archive is too large: \(reason)"
        case let .invalidReleaseTag(tag):
            "Invalid release tag: \(tag)"
        case let .releaseMismatch(expected, found):
            "GitHub answered for \(found) instead of \(expected), so nothing was installed. "
                + "If the repository was renamed or moved, install it from its new address."
        }
    }

    static func formatBytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .binary)
    }
}

// MARK: - InstallResult

/// Detailed outcome of an install. Carries the resolved zip hash and download URL so the
/// caller (`PluginsManager`) can update plugins-lock.yml.
struct InstallResult {
    let record: InstalledPluginRecord
    /// SHA-256 of the downloaded .statusplugin.zip (hex, lowercase).
    let zipSHA256: String
    /// URL the zip was downloaded from (typically objects.githubusercontent.com).
    let assetURL: String
}

// MARK: - PluginInstallLimits

/// Size limits for what an install downloads and unpacks, so a hostile or broken release cannot
/// fill memory or the disk before anything else about it is checked.
struct PluginInstallLimits {
    /// The .statusplugin.zip download.
    var maxDownloadBytes = 50 * 1_048_576
    /// A GitHub API response (release metadata).
    var maxAPIResponseBytes = 5 * 1_048_576
    /// Everything the archive expands to, counted before anything is written to disk.
    var maxExtractedBytes = 200 * 1_048_576
    /// Files and folders in the archive.
    var maxEntries = 2_000
    /// The plugin's manifest.json.
    var maxManifestBytes = 64 * 1_024

    static let standard = Self()
}

// MARK: - GitHubPluginInstaller

@MainActor
final class GitHubPluginInstaller {
    static let shared = GitHubPluginInstaller()

    private let client: any PluginHTTPClient
    let limits: PluginInstallLimits

    private init() {
        client = URLSessionPluginHTTPClient()
        limits = .standard
    }

    /// Testable initializer with a stand-in for the network and other limits.
    init(client: any PluginHTTPClient, limits: PluginInstallLimits = .standard) {
        self.client = client
        self.limits = limits
    }

    /// Trusted download hosts for SSRF prevention. Checked for the first URL and for every
    /// redirect: github.com release downloads answer with a 302 to release-assets (current)
    /// or objects (older releases) on githubusercontent.com.
    nonisolated private static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "api.github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    /// Whether a download URL (initial or redirect target) is https on an allowed host.
    nonisolated static func isTrustedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host() else {
            return false
        }
        return allowedDownloadHosts.contains(host)
    }

    private var pluginsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/statusbar/plugins")
    }

    // MARK: - Install

    /// Install a plugin from a GitHub repository URL.
    /// - Parameters:
    ///   - urlString: A repository URL like `https://github.com/owner/repo`.
    ///   - version: A specific release tag (e.g. `"1.2.0"`) or `nil` / `"latest"` for the latest release.
    func install(from urlString: String, version: String? = nil) async throws -> InstallResult {
        let (owner, repo) = try parseGitHubURL(urlString)
        logger.info("Installing plugin from \(owner)/\(repo) (version: \(version ?? "latest"))")

        let release = try await resolveRelease(owner: owner, repo: repo, version: version)
        logger.info("Found release \(release.tagName) for \(owner)/\(repo)")

        guard let asset = release.assets.first(where: { $0.name.hasSuffix(".statusplugin.zip") }) else {
            logger.error("No .statusplugin.zip asset in release \(release.tagName) for \(owner)/\(repo)")
            throw GitHubPluginError.noPluginAsset
        }
        try Self.checkAssetURL(asset.browserDownloadURL, owner: owner, repo: repo)

        let zipData = try await downloadAsset(url: asset.browserDownloadURL)
        logger.info("Downloaded \(asset.name) (\(zipData.count) bytes)")
        let zipSHA256 = Self.hexHash(of: zipData)

        let releaseVersion = Self.normalizeVersion(release.tagName)
        let record = try await installFromZipData(
            zipData: zipData,
            assetName: asset.name,
            owner: owner,
            repo: repo,
            resolvedVersion: releaseVersion
        )

        return InstallResult(record: record, zipSHA256: zipSHA256, assetURL: asset.browserDownloadURL)
    }

    /// Install (or re-install) a plugin using a lockfile entry. Downloads from the recorded
    /// asset URL and verifies the SHA-256 before placing the bundle on disk.
    func installFromLock(
        sourceURL: String,
        assetURL: String,
        expectedSHA256: String,
        resolvedVersion: String
    ) async throws -> InstalledPluginRecord {
        let (owner, repo) = try parseGitHubURL(sourceURL)
        logger.info("Restoring \(owner)/\(repo) @ \(resolvedVersion) from lockfile")

        let zipData = try await downloadAsset(url: assetURL)
        let actualSHA = Self.hexHash(of: zipData)
        guard actualSHA == expectedSHA256.lowercased() else {
            logger.error("SHA-256 mismatch for \(owner)/\(repo) — expected \(expectedSHA256), got \(actualSHA)")
            throw GitHubPluginError.zipSHA256Mismatch(expected: expectedSHA256, actual: actualSHA)
        }

        // Asset name is unused beyond logging; derive a reasonable label from the URL.
        let assetName = URL(string: assetURL)?.lastPathComponent ?? "plugin.statusplugin.zip"
        return try await installFromZipData(
            zipData: zipData,
            assetName: assetName,
            owner: owner,
            repo: repo,
            resolvedVersion: resolvedVersion
        )
    }

    /// Shared install pipeline: extract, validate, place on disk, register in the store.
    private func installFromZipData(
        zipData: Data,
        assetName: String,
        owner: String,
        repo: String,
        resolvedVersion: String
    ) async throws -> InstalledPluginRecord {
        let (pluginBundle, tempDir) = try await extractAndValidate(zipData: zipData, assetName: assetName)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manifest = try readAndValidateManifest(in: pluginBundle)
        let destURL = try placeBundle(pluginBundle, in: pluginsDirectory)
        let record = try registerRecord(
            manifest: manifest, destURL: destURL,
            owner: owner, repo: repo, releaseVersion: resolvedVersion
        )
        logger.info("Installed plugin \(manifest.name) v\(resolvedVersion)")
        return record
    }

    /// SHA-256 of a blob as a lowercase hex string.
    static func hexHash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Extract zip data to a temp directory and validate the extracted contents.
    /// Returns the plugin bundle URL and the temp directory (caller must clean up).
    func extractAndValidate(zipData: Data, assetName: String) async throws -> (URL, URL) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // Extract into a subdirectory so the walk below sees only archive contents.
        let extractDir = tempDir.appendingPathComponent("extracted")
        try fm.createDirectory(at: extractDir, withIntermediateDirectories: true)

        do {
            let zipPath = tempDir.appendingPathComponent(assetName)
            try zipData.write(to: zipPath)
            try await checkArchiveSize(zipPath)
            try await unzip(zipPath, to: extractDir)
            let pluginBundle = try Self.findSinglePluginBundle(in: extractDir)
            return (pluginBundle, tempDir)
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    /// Walk the extracted tree without following links and return its only `.statusplugin`
    /// bundle. unzip recreates symlinks stored in the archive, so a link anywhere in the tree
    /// could point the manifest or dylib at a file outside the bundle: reject any link, and any
    /// entry that does not resolve inside `root`. More than one bundle is rejected because the
    /// installer could not tell which one the publisher meant.
    nonisolated static func findSinglePluginBundle(in root: URL) throws -> URL {
        let fm = FileManager.default
        let rootPath = root.resolvingSymlinksInPath().path
        let enumerationError = Mutex<(any Error)?>(nil)
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey],
            errorHandler: { _, error in
                enumerationError.withLock { $0 = error }
                return false
            }
        ) else {
            throw GitHubPluginError.manifestMissing
        }

        var bundles: [URL] = []
        var topLevelBundles: [URL] = []
        for case let url as URL in enumerator {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true,
                  url.resolvingSymlinksInPath().path.hasPrefix(rootPath + "/")
            else {
                // Parents were walked (and found link-free) first, so resolving them is safe.
                let parentPath = url.deletingLastPathComponent().resolvingSymlinksInPath().path + "/"
                let entry = String((parentPath + url.lastPathComponent).dropFirst(rootPath.count + 1))
                logger.error("Rejected archive entry \(entry)")
                throw GitHubPluginError.unsafeArchiveEntry(entry)
            }
            if values.isDirectory == true, url.pathExtension == "statusplugin" {
                bundles.append(url)
                if enumerator.level == 1 {
                    topLevelBundles.append(url)
                }
            }
        }
        if let error = enumerationError.withLock({ $0 }) {
            throw GitHubPluginError.extractionFailed(error)
        }

        guard bundles.count == 1, topLevelBundles.count == 1, let bundle = topLevelBundles.first else {
            // Report nested bundles only when the top level itself looks right.
            let found = topLevelBundles.count == 1 ? bundles.count : topLevelBundles.count
            logger.error("Archive contains \(found) .statusplugin bundle(s), expected one at the top level")
            throw GitHubPluginError.pluginBundleCount(found)
        }
        return bundle
    }

    /// Read manifest.json from the plugin bundle and check version compatibility.
    func readAndValidateManifest(in pluginBundle: URL) throws -> DylibPluginManifest {
        let manifestURL = pluginBundle.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            logger.error("manifest.json not found in \(pluginBundle.lastPathComponent)")
            throw GitHubPluginError.manifestMissing
        }
        let manifestSize = try FileManager.default.attributesOfItem(atPath: manifestURL.path)[.size] as? Int ?? 0
        guard manifestSize <= limits.maxManifestBytes else {
            throw GitHubPluginError
                .archiveTooLarge("manifest.json is larger than \(GitHubPluginError.formatBytes(limits.maxManifestBytes))")
        }
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest: DylibPluginManifest
        do {
            manifest = try JSONDecoder().decode(DylibPluginManifest.self, from: manifestData)
        } catch {
            logger.error("Failed to decode manifest in \(pluginBundle.lastPathComponent): \(error.localizedDescription)")
            throw error
        }

        if let pluginVersion = SemanticVersion(manifest.statusBarKitVersion),
           let hostVersion = SemanticVersion(statusBarKitVersion)
        {
            guard hostVersion.isCompatible(with: pluginVersion) else {
                let required = manifest.statusBarKitVersion
                logger.error(
                    "Incompatible StatusBarKit for \(manifest.name): requires \(required), app has \(statusBarKitVersion)"
                )
                throw GitHubPluginError.incompatibleVersion(
                    required: manifest.statusBarKitVersion,
                    current: statusBarKitVersion
                )
            }
        }

        return manifest
    }

    /// Move the plugin bundle to the plugins directory, replacing any existing version.
    private func placeBundle(_ pluginBundle: URL, in pluginsDirectory: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        let destURL = pluginsDirectory.appendingPathComponent(pluginBundle.lastPathComponent)
        do { try fm.removeItem(at: destURL) } catch CocoaError.fileNoSuchFile { /* first install */ }
        try fm.moveItem(at: pluginBundle, to: destURL)
        return destURL
    }

    /// Create or update the plugin store record.
    private func registerRecord(
        manifest: DylibPluginManifest,
        destURL: URL,
        owner: String,
        repo: String,
        releaseVersion: String
    ) throws -> InstalledPluginRecord {
        // Use the release tag version for the registry record.
        // checkForUpdates() compares against tag versions, so the registry must
        // store tag-based versions to avoid perpetual "update available" mismatches
        // (manifest version may lag behind the tag if the plugin author forgets to bump it).
        let normalizedURL = "https://github.com/\(owner)/\(repo)"
        let bundleName = destURL.deletingPathExtension().lastPathComponent
        let store = PluginStore.shared
        let record: InstalledPluginRecord = if let existing = store.record(forID: manifest.id, orBundleName: bundleName) {
            existing.updating(
                name: manifest.name,
                version: releaseVersion,
                githubURL: normalizedURL
            )
        } else {
            InstalledPluginRecord(
                id: manifest.id,
                name: manifest.name,
                version: releaseVersion,
                githubURL: normalizedURL,
                bundleName: bundleName
            )
        }
        try store.add(record)
        return record
    }

    // MARK: - Uninstall

    /// Remove a plugin by ID.
    func uninstall(pluginID: String) throws {
        guard let record = PluginStore.shared.record(forID: pluginID) else {
            logger.warning("Uninstall requested for unknown plugin ID: \(pluginID)")
            return
        }

        logger.info("Uninstalling plugin \(record.name) (\(pluginID))")

        let bundleURL = pluginsDirectory.appendingPathComponent("\(record.bundleName).statusplugin")
        if FileManager.default.fileExists(atPath: bundleURL.path) {
            try FileManager.default.removeItem(at: bundleURL)
        }

        try PluginStore.shared.remove(id: pluginID)
        logger.info("Uninstalled plugin \(record.name)")
    }

    // MARK: - Update Check

    struct UpdateInfo {
        let pluginID: String
        let currentVersion: String
        let latestVersion: String
        let githubURL: String
    }

    /// Check all installed plugins for available updates.
    func checkForUpdates() async -> [UpdateInfo] {
        var updates: [UpdateInfo] = []

        for plugin in PluginStore.shared.plugins {
            guard let url = plugin.githubURL else {
                continue
            }
            do {
                let (owner, repo) = try parseGitHubURL(url)
                let release = try await fetchLatestRelease(owner: owner, repo: repo)
                let latestVersion = Self.normalizeVersion(release.tagName)
                let currentVersion = Self.normalizeVersion(plugin.version)
                if Self.needsUpdate(installed: plugin.version, latestTag: release.tagName) {
                    updates.append(UpdateInfo(
                        pluginID: plugin.id,
                        currentVersion: currentVersion,
                        latestVersion: latestVersion,
                        githubURL: url
                    ))
                }
            } catch {
                logger.warning("Update check failed for \(plugin.name): \(error.localizedDescription)")
            }
        }

        return updates
    }

    // MARK: - Version Helpers

    /// Strip leading "v"/"V" prefix from version strings for consistent comparison.
    /// Both release tags ("v1.0.0") and manifest versions ("1.0.0" or "v1.0.0") are normalized.
    static func normalizeVersion(_ version: String) -> String {
        version.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
    }

    /// Whether an update is available (strict greater-than to avoid treating downgrades as updates).
    static func needsUpdate(installed: String, latestTag: String) -> Bool {
        let installedNorm = normalizeVersion(installed)
        let latestNorm = normalizeVersion(latestTag)
        if let installedVer = SemanticVersion(installedNorm),
           let latestVer = SemanticVersion(latestNorm)
        {
            return latestVer > installedVer
        }
        // Fallback to string comparison for non-semver versions
        return latestNorm != installedNorm
    }

    // MARK: - Private

    /// GitHub owner/repo name pattern: must start with alphanumeric, rest allows hyphens, dots, underscores.
    /// Rejects "." and ".." (path traversal).
    private static let ownerRepoPattern = /^[a-zA-Z0-9][a-zA-Z0-9._-]*$/

    func parseGitHubURL(_ urlString: String) throws -> (owner: String, repo: String) {
        // Handle formats:
        //   https://github.com/owner/repo
        //   https://github.com/owner/repo.git
        //   github.com/owner/repo
        //   owner/repo
        var cleaned = urlString

        if let components = URLComponents(string: urlString), components.scheme != nil {
            guard let host = components.host, host == "github.com" else {
                throw GitHubPluginError.invalidURL(urlString)
            }
            cleaned = components.path
            if cleaned.hasPrefix("/") {
                cleaned = String(cleaned.dropFirst())
            }
        } else if cleaned.hasPrefix("github.com/") {
            cleaned = String(cleaned.dropFirst("github.com/".count))
        }

        if cleaned.hasSuffix(".git") {
            cleaned = String(cleaned.dropLast(4))
        }
        // Remove trailing slash
        if cleaned.hasSuffix("/") {
            cleaned = String(cleaned.dropLast())
        }

        let parts = cleaned.split(separator: "/")
        guard parts.count >= 2 else {
            throw GitHubPluginError.invalidURL(urlString)
        }

        let owner = String(parts[0])
        let repo = String(parts[1])

        guard owner.wholeMatch(of: Self.ownerRepoPattern) != nil,
              repo.wholeMatch(of: Self.ownerRepoPattern) != nil
        else {
            throw GitHubPluginError.invalidURL(urlString)
        }

        return (owner: owner, repo: repo)
    }

    /// Resolve the latest release tag (normalized — no `v` prefix) without downloading the asset.
    /// Used by `PluginsManager` to short-circuit sync when `plugins.yml` declares `version: latest`
    /// but the lockfile already references the same tag.
    func latestTagName(owner: String, repo: String) async throws -> String {
        let release = try await fetchLatestRelease(owner: owner, repo: repo)
        return Self.normalizeVersion(release.tagName)
    }

    /// The release to install: the tag `version` (with or without a leading "v"), or the latest
    /// release when `version` is nil or "latest".
    func resolveRelease(owner: String, repo: String, version: String?) async throws -> GitHubRelease {
        if let version, version != "latest" {
            try await fetchRelease(owner: owner, repo: repo, tag: version)
        } else {
            try await fetchLatestRelease(owner: owner, repo: repo)
        }
    }

    /// Fetch a specific release by its tag name. Tries the tag verbatim and, if not found,
    /// falls back to the `v`-prefixed form (handles `1.2.0` vs `v1.2.0` interchangeably).
    private func fetchRelease(owner: String, repo: String, tag: String) async throws -> GitHubRelease {
        let candidates: [String] = if tag.hasPrefix("v") || tag.hasPrefix("V") {
            [tag, String(tag.dropFirst())]
        } else {
            [tag, "v\(tag)"]
        }
        var lastError: (any Error)?
        for candidate in candidates {
            do {
                return try await fetchReleaseExact(owner: owner, repo: repo, tag: candidate)
            } catch GitHubPluginError.noReleaseFound {
                lastError = GitHubPluginError.noReleaseFound
                continue
            } catch {
                throw error
            }
        }
        throw lastError ?? GitHubPluginError.noReleaseFound
    }

    private func fetchReleaseExact(owner: String, repo: String, tag: String) async throws -> GitHubRelease {
        let segment = try Self.releaseTagPathSegment(tag)
        let urlString = "https://api.github.com/repos/\(owner)/\(repo)/releases/tags/\(segment)"
        guard let url = URL(string: urlString) else {
            throw GitHubPluginError.invalidURL(urlString)
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetchAPI(request)
        } catch let error as GitHubPluginError {
            throw error
        } catch {
            logger.error("Network request failed for \(owner)/\(repo)@\(tag): \(error.localizedDescription)")
            throw GitHubPluginError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubPluginError.noReleaseFound
        }
        if httpResponse.statusCode == 403 || httpResponse.statusCode == 429 {
            throw GitHubPluginError.rateLimited
        }
        guard httpResponse.statusCode == 200 else {
            throw GitHubPluginError.noReleaseFound
        }
        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        try Self.checkReleaseIdentity(release, owner: owner, repo: repo, tag: tag)
        return release
    }

    private func fetchLatestRelease(owner: String, repo: String) async throws -> GitHubRelease {
        let urlString = "https://api.github.com/repos/\(owner)/\(repo)/releases/latest"
        guard let url = URL(string: urlString) else {
            throw GitHubPluginError.invalidURL(urlString)
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetchAPI(request)
        } catch let error as GitHubPluginError {
            throw error
        } catch {
            logger.error("Network request failed for \(owner)/\(repo): \(error.localizedDescription)")
            throw GitHubPluginError.networkError(error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GitHubPluginError.noReleaseFound
        }

        // Distinguish rate limiting from "no release"
        if httpResponse.statusCode == 403 || httpResponse.statusCode == 429 {
            logger.warning("GitHub API rate limited (HTTP \(httpResponse.statusCode)) for \(owner)/\(repo)")
            throw GitHubPluginError.rateLimited
        }

        guard httpResponse.statusCode == 200 else {
            logger.error("GitHub API returned HTTP \(httpResponse.statusCode) for \(owner)/\(repo)")
            throw GitHubPluginError.noReleaseFound
        }

        let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
        try Self.checkReleaseIdentity(release, owner: owner, repo: repo, tag: nil)
        return release
    }

    /// GET a GitHub API URL. Redirects (GitHub sends them for moved repositories) may only go to
    /// the API host; `checkReleaseIdentity` then decides whether the answer is usable.
    private func fetchAPI(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let fetch = try await client.fetch(request, maxBytes: limits.maxAPIResponseBytes) { url in
            url.scheme == "https" && url.host() == "api.github.com"
        }
        if let rejected = fetch.rejectedRedirect {
            throw GitHubPluginError.untrustedDownloadURL(rejected.host() ?? "unknown")
        }
        return (fetch.data, fetch.response)
    }

    func downloadAsset(url: String) async throws -> Data {
        guard let downloadURL = URL(string: url) else {
            logger.error("Invalid download URL: \(url)")
            throw GitHubPluginError.downloadFailed
        }

        // Validate URL host and scheme to prevent SSRF
        guard Self.isTrustedDownloadURL(downloadURL) else {
            logger.error("Untrusted download host rejected: \(downloadURL.host() ?? "unknown")")
            throw GitHubPluginError.untrustedDownloadURL(url)
        }

        let fetch: PluginHTTPFetch
        do {
            fetch = try await client.fetch(
                URLRequest(url: downloadURL), maxBytes: limits.maxDownloadBytes,
                allowRedirect: Self.isTrustedDownloadURL
            )
        } catch let error as GitHubPluginError {
            logger.error("Download of \(downloadURL.lastPathComponent) refused: \(error.localizedDescription)")
            throw error
        } catch {
            logger.error("Download failed for asset \(downloadURL.lastPathComponent): \(error.localizedDescription)")
            throw GitHubPluginError.networkError(error)
        }
        let response = fetch.response

        // A refused redirect ends the task with the 3xx response; report the host, not a status.
        // The final URL is checked as well in case a redirect bypassed the delegate.
        if let rejected = fetch.rejectedRedirect {
            logger.error("Untrusted download redirect rejected: \(rejected.host() ?? "unknown")")
            throw GitHubPluginError.untrustedDownloadURL(rejected.host() ?? "unknown")
        }
        guard let finalURL = response.url, Self.isTrustedDownloadURL(finalURL) else {
            logger.error("Untrusted download host rejected: \(response.url?.host() ?? "unknown")")
            throw GitHubPluginError.untrustedDownloadURL(response.url?.host() ?? "unknown")
        }

        guard let httpResponse = response as? HTTPURLResponse,
              httpResponse.statusCode == 200
        else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
            logger.error("Download returned HTTP \(statusCode) for asset \(downloadURL.lastPathComponent)")
            throw GitHubPluginError.downloadFailed
        }
        // The client stops at the limit; checked here too so a client that does not still cannot
        // hand over more.
        guard fetch.data.count <= limits.maxDownloadBytes else {
            throw GitHubPluginError.responseTooLarge(limit: limits.maxDownloadBytes)
        }
        return fetch.data
    }
}

// MARK: - Release identity

extension GitHubPluginInstaller {
    /// One URL path segment for a release tag. Tags may contain "/" (e.g. "release/1.0"), so it is
    /// percent-encoded instead of becoming a path separator. Empty, "." and ".." parts are refused:
    /// they would make the request name a different API resource once the path is normalized.
    static func releaseTagPathSegment(_ tag: String) throws -> String {
        let parts = tag.split(separator: "/", omittingEmptySubsequences: false)
        guard !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              let segment = tag.addingPercentEncoding(withAllowedCharacters: unreservedCharacters)
        else {
            throw GitHubPluginError.invalidReleaseTag(tag)
        }
        return segment
    }

    /// RFC 3986 unreserved characters: the only ones left unencoded in a path segment.
    private static let unreservedCharacters = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    /// The release must belong to `owner/repo` (compared without case, as GitHub does) and, when a
    /// tag was asked for, carry that tag. The confirmation dialog and the lockfile name the
    /// requested repository, so an answer about another one must not be installed under its name.
    static func checkReleaseIdentity(_ release: GitHubRelease, owner: String, repo: String, tag: String?) throws {
        let expected = "\(owner)/\(repo)"
        let prefix = "https://api.github.com/repos/\(expected)/releases/".lowercased()
        guard let apiURL = release.url, apiURL.lowercased().hasPrefix(prefix) else {
            let found = release.url.flatMap(URL.init(string:)).map { url in
                url.pathComponents.dropFirst(2).prefix(2).joined(separator: "/")
            }
            logger.error("Release answer for \(expected) names \(release.url ?? "no repository")")
            throw GitHubPluginError.releaseMismatch(expected: expected, found: found ?? "an unknown repository")
        }
        if let tag, normalizeVersion(release.tagName) != normalizeVersion(tag) {
            throw GitHubPluginError.releaseMismatch(expected: "\(expected)@\(tag)", found: "\(expected)@\(release.tagName)")
        }
    }

    /// The asset must be a release download of the same repository.
    static func checkAssetURL(_ url: String, owner: String, repo: String) throws {
        let prefix = "https://github.com/\(owner)/\(repo)/releases/download/".lowercased()
        guard url.lowercased().hasPrefix(prefix) else {
            logger.error("Asset \(url) is not a release download of \(owner)/\(repo)")
            throw GitHubPluginError.untrustedDownloadURL(url)
        }
    }
}

// MARK: - Archive limits

extension GitHubPluginInstaller {
    /// Refuse an archive with more entries, or more expanded bytes, than `limits` allow before
    /// anything is extracted. The entry count comes from the archive's directory; the expanded size
    /// is measured by decompressing to a counter, since the sizes an archive declares can lie.
    private func checkArchiveSize(_ zipURL: URL) async throws {
        // One name per line; a name can be at most 64 KiB, so this bounds the listing too.
        let listing = try await Self.runUnzip(
            ["-Z1", zipURL.path], keepOutput: true, outputLimit: (limits.maxEntries + 1) * 1_024
        )
        let entries = listing.output.split(separator: UInt8(ascii: "\n")).count
        guard !listing.exceededLimit, entries <= limits.maxEntries else {
            logger.error("Archive \(zipURL.lastPathComponent) has more than \(self.limits.maxEntries) entries")
            throw GitHubPluginError.archiveTooLarge("more than \(limits.maxEntries) files and folders")
        }
        try Self.checkUnzipStatus(listing, zipURL: zipURL)

        let expanded = try await Self.runUnzip(
            ["-p", "-qq", zipURL.path], keepOutput: false, outputLimit: limits.maxExtractedBytes
        )
        guard !expanded.exceededLimit else {
            logger.error("Archive \(zipURL.lastPathComponent) expands to more than \(self.limits.maxExtractedBytes) bytes")
            throw GitHubPluginError
                .archiveTooLarge("expands to more than \(GitHubPluginError.formatBytes(limits.maxExtractedBytes))")
        }
        try Self.checkUnzipStatus(expanded, zipURL: zipURL)
    }

    private func unzip(_ zipURL: URL, to destination: URL) async throws {
        let run = try await Self.runUnzip(
            ["-o", "-qq", zipURL.path, "-d", destination.path], keepOutput: false, outputLimit: 1_048_576
        )
        try Self.checkUnzipStatus(run, zipURL: zipURL)
    }

    private static func checkUnzipStatus(_ run: UnzipRun, zipURL: URL) throws {
        if run.timedOut {
            throw GitHubPluginError.extractionFailed(
                NSError(domain: "unzip", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "Unzip timed out after \(Int(unzipTimeout))s",
                ])
            )
        }
        guard run.status == 0 else {
            logger.error("Unzip exited with status \(run.status) for \(zipURL.lastPathComponent)")
            throw GitHubPluginError.extractionFailed(NSError(domain: "unzip", code: Int(run.status)))
        }
    }

    struct UnzipRun {
        let status: Int32
        let output: Data
        /// Standard output went past the limit; unzip was stopped there.
        let exceededLimit: Bool
        let timedOut: Bool
    }

    nonisolated private static let unzipTimeout: TimeInterval = 30

    /// Run /usr/bin/unzip, reading its standard output as it comes: kept when `keepOutput`, otherwise
    /// only counted. unzip is stopped once the output passes `outputLimit` or after `unzipTimeout`.
    nonisolated static func runUnzip(
        _ arguments: [String],
        keepOutput: Bool,
        outputLimit: Int
    ) async throws -> UnzipRun {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try runUnzipBlocking(arguments, keepOutput: keepOutput, outputLimit: outputLimit)
                })
            }
        }
    }

    nonisolated private static func runUnzipBlocking(
        _ arguments: [String],
        keepOutput: Bool,
        outputLimit: Int
    ) throws -> UnzipRun {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()

        let timedOut = Mutex(false)
        let timer = DispatchWorkItem {
            if process.isRunning {
                timedOut.withLock { $0 = true }
                process.terminate()
            }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + unzipTimeout, execute: timer)
        defer { timer.cancel() }

        let reader = pipe.fileHandleForReading
        var output = Data()
        var count = 0
        var exceeded = false
        while let chunk = try reader.read(upToCount: 65_536), !chunk.isEmpty {
            count += chunk.count
            if count > outputLimit {
                exceeded = true
                process.terminate()
                break
            }
            if keepOutput {
                output.append(chunk)
            }
        }
        try? reader.close()
        process.waitUntilExit()
        return UnzipRun(
            status: process.terminationStatus,
            output: output,
            exceededLimit: exceeded,
            timedOut: timedOut.withLock { $0 }
        )
    }
}

// MARK: - GitHubRelease

struct GitHubRelease: Decodable {
    let tagName: String
    /// API URL of the release (`https://api.github.com/repos/<owner>/<repo>/releases/<id>`).
    let url: String?
    let assets: [GitHubAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case url
        case assets
    }
}

// MARK: - GitHubAsset

struct GitHubAsset: Decodable {
    let name: String
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
    }
}
