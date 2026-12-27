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
    case untrustedDownloadURL(String)
    /// `resetAt` is when GitHub says to retry, if the response said.
    case rateLimited(resetAt: Date?)
    case zipSHA256Mismatch(expected: String, actual: String)
    case unsafeArchiveEntry(String)
    case pluginBundleCount(Int)
    case responseTooLarge(limit: Int)
    case archiveTooLarge(String)
    case invalidReleaseTag(String)
    case releaseMismatch(expected: String, found: String)
    case bundleNameTaken(name: String, owner: String?)
    /// `installedFrom` describes where the installed plugin with this id came from.
    case pluginIDTaken(id: String, source: String, installedFrom: String)
    /// The repository's installed plugin has id `from`, and the release has id `to`.
    case pluginIDChanged(source: String, from: String, to: String)
    case lockedPluginMismatch(expected: String, found: String)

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
        case let .untrustedDownloadURL(url):
            "Download URL is not from a trusted GitHub domain: \(url)"
        case let .rateLimited(resetAt?):
            "GitHub's API rate limit for unauthenticated requests was reached. "
                + "Try again after \(resetAt.formatted(date: .omitted, time: .shortened))."
        case .rateLimited(resetAt: nil):
            "GitHub's API rate limit for unauthenticated requests was reached. Wait a while and try again."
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
        case let .bundleNameTaken(name, owner?):
            "Cannot install: plugins/\(name).statusplugin already belongs to plugin \(owner)"
        case let .bundleNameTaken(name, nil):
            "Cannot install: plugins/\(name).statusplugin already exists and is not a readable plugin"
        case let .pluginIDTaken(id, source, installedFrom):
            "Cannot install \(id) from \(source): a plugin with this id is already installed from "
                + "\(installedFrom). Uninstall it first if you want to replace it."
        case let .pluginIDChanged(source, from, to):
            "This release of \(source) changes the plugin's id from \(from) to \(to); "
                + "uninstall the plugin and install it again."
        case let .lockedPluginMismatch(expected, found):
            "plugins-lock.yml records \(expected), but the downloaded plugin is \(found), so it was not installed."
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
    /// The plugins-lock.yml entry the install recorded as its intended new state; nil when the
    /// install was not given a lock context.
    let lockEntry: PluginsLockEntry?
    /// An installed bundle was replaced (an update), rather than a new one placed.
    let replacedExisting: Bool
}

// MARK: - PlacedPlugin

/// What `installFromZipData` placed.
struct PlacedPlugin {
    let record: InstalledPluginRecord
    let lockEntry: PluginsLockEntry?
    let replacedExisting: Bool
}

// MARK: - PluginDownload

/// Where a downloaded zip came from, for the plugins-lock.yml entry an install records.
struct PluginDownload {
    let assetURL: String
    let zipSHA256: String
}

// MARK: - InstallCandidate

/// A downloaded and validated plugin that `install(from:)` is about to place on disk.
struct InstallCandidate {
    let pluginID: String
    let owner: String
    let repo: String
    /// Release version (no leading "v").
    let version: String
    /// SHA-256 of the downloaded .statusplugin.zip (hex, lowercase).
    let zipSHA256: String

    /// The plugins.yml source this was downloaded from.
    var source: String {
        "github:\(owner)/\(repo)"
    }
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

    let pluginsDirectory: URL
    private let store: PluginStore
    private let client: any PluginHTTPClient
    let limits: PluginInstallLimits
    /// Moves a file or folder to the Trash. Tests pass their own, so they never fill the user's Trash.
    private let moveToTrash: (URL) throws -> Void

    private init() {
        pluginsDirectory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/statusbar/plugins")
        store = .shared
        client = URLSessionPluginHTTPClient()
        limits = .standard
        moveToTrash = Self.moveToUserTrash
    }

    /// Testable initializer with a custom plugins directory, plugin store, network stand-in, limits
    /// and Trash.
    init(
        pluginsDirectory: URL,
        store: PluginStore,
        client: any PluginHTTPClient = URLSessionPluginHTTPClient(),
        limits: PluginInstallLimits = .standard,
        moveToTrash: @escaping (URL) throws -> Void = GitHubPluginInstaller.moveToUserTrash
    ) {
        self.pluginsDirectory = pluginsDirectory
        self.store = store
        self.client = client
        self.limits = limits
        self.moveToTrash = moveToTrash
    }

    nonisolated static func moveToUserTrash(_ url: URL) throws {
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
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

    // MARK: - Install

    /// Install a plugin from a GitHub repository.
    /// - Parameters:
    ///   - repository: The repository, as parsed from the plugins.yml source (not parsed again here).
    ///   - version: A specific release tag (e.g. `"1.2.0"`) or `nil` / `"latest"` for the latest release.
    ///   - verifyZip: Gets the release version (no leading "v") and the SHA-256 of the downloaded
    ///     zip right after the download, before the zip is written anywhere or extracted. Throwing
    ///     aborts the install.
    ///   - confirm: Runs after the bundle is extracted and validated, before anything in the plugins
    ///     directory changes (e.g. to ask the user). Throwing aborts the install.
    ///   - lock: The plugins-lock.yml entry the caller is about to replace, so undoing an update
    ///     (it fails to load, or cannot be recorded) puts it back with the previous bundle.
    ///   - replacingLocal: The local plugin the user asked to replace with this repository's release.
    ///     Without it, an install that would replace a local plugin is refused.
    func install(
        from repository: GitHubRepository,
        version: String? = nil,
        verifyZip: ((_ version: String, _ zipSHA256: String) throws -> Void)? = nil,
        confirm: (@MainActor (InstallCandidate) async throws -> Void)? = nil,
        lock: PluginLockContext? = nil,
        replacingLocal: LocalPluginReplacement? = nil
    ) async throws -> InstallResult {
        let (owner, repo) = (repository.owner, repository.repo)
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
        try verifyZip?(releaseVersion, zipSHA256)

        let placed = try await installFromZipData(
            zipData: zipData,
            assetName: asset.name,
            owner: owner,
            repo: repo,
            resolvedVersion: releaseVersion,
            lock: lock,
            download: PluginDownload(assetURL: asset.browserDownloadURL, zipSHA256: zipSHA256),
            replacingLocal: replacingLocal
        ) { manifest in
            try await confirm?(InstallCandidate(
                pluginID: manifest.id, owner: owner, repo: repo, version: releaseVersion, zipSHA256: zipSHA256
            ))
        }

        return InstallResult(
            record: placed.record, zipSHA256: zipSHA256, assetURL: asset.browserDownloadURL,
            lockEntry: placed.lockEntry, replacedExisting: placed.replacedExisting
        )
    }

    /// Install (or re-install) a plugin using a lockfile entry. Downloads from the recorded
    /// asset URL and verifies the SHA-256 before placing the bundle on disk.
    /// The asset URL must be a release download of the locked repository, and the downloaded
    /// plugin must be the locked plugin id. `confirm` runs after that, before anything in the
    /// plugins directory changes.
    func installFromLock(
        repository: GitHubRepository,
        assetURL: String,
        expectedSHA256: String,
        resolvedVersion: String,
        pluginID: String,
        beforeExtracting: (() throws -> Void)? = nil,
        confirm: (@MainActor (InstallCandidate) async throws -> Void)? = nil,
        lock: PluginLockContext? = nil
    ) async throws -> InstallResult {
        let (owner, repo) = (repository.owner, repository.repo)
        logger.info("Restoring \(owner)/\(repo) @ \(resolvedVersion) from lockfile")
        try Self.checkAssetURL(assetURL, owner: owner, repo: repo)

        let zipData = try await downloadAsset(url: assetURL)
        let actualSHA = Self.hexHash(of: zipData)
        guard actualSHA == expectedSHA256.lowercased() else {
            logger.error("SHA-256 mismatch for \(owner)/\(repo) — expected \(expectedSHA256), got \(actualSHA)")
            throw GitHubPluginError.zipSHA256Mismatch(expected: expectedSHA256, actual: actualSHA)
        }
        try beforeExtracting?()

        // Asset name is unused beyond logging; derive a reasonable label from the URL.
        let assetName = URL(string: assetURL)?.lastPathComponent ?? "plugin.statusplugin.zip"
        let placed = try await installFromZipData(
            zipData: zipData,
            assetName: assetName,
            owner: owner,
            repo: repo,
            resolvedVersion: resolvedVersion,
            lock: lock,
            download: PluginDownload(assetURL: assetURL, zipSHA256: actualSHA)
        ) { manifest in
            guard manifest.id == pluginID else {
                throw GitHubPluginError.lockedPluginMismatch(expected: pluginID, found: manifest.id)
            }
            try await confirm?(InstallCandidate(
                pluginID: manifest.id, owner: owner, repo: repo, version: resolvedVersion, zipSHA256: actualSHA
            ))
        }
        return InstallResult(
            record: placed.record, zipSHA256: actualSHA, assetURL: assetURL,
            lockEntry: placed.lockEntry, replacedExisting: placed.replacedExisting
        )
    }

    /// Shared install pipeline: extract, validate, place on disk, register in the store. Every
    /// step from placement on is recorded in `PluginUpdateBackups`; a failure here undoes it. With
    /// a `lock` context the caller writes plugins-lock.yml and then marks the metadata committed;
    /// without one the registry is all the metadata there is, so it is marked committed here.
    func installFromZipData(
        zipData: Data,
        assetName: String,
        owner: String,
        repo: String,
        resolvedVersion: String,
        lock: PluginLockContext? = nil,
        download: PluginDownload? = nil,
        replacingLocal: LocalPluginReplacement? = nil,
        beforePlacing: (@MainActor (DylibPluginManifest) async throws -> Void)? = nil
    ) async throws -> PlacedPlugin {
        let (pluginBundle, tempDir) = try await extractAndValidate(zipData: zipData, assetName: assetName)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let manifest = try validateBundle(pluginBundle)
        try checkOwnership(of: manifest.id, owner: owner, repo: repo, replacingLocal: replacingLocal?.pluginID)
        if let beforePlacing {
            try await beforePlacing(manifest)
            // A confirmation dialog can stay open for a long time: check again what it saw.
            try checkOwnership(of: manifest.id, owner: owner, repo: repo, replacingLocal: replacingLocal?.pluginID)
        }
        let bundleName = try bundleName(for: manifest)
        let record = newRecord(manifest: manifest, bundleName: bundleName, owner: owner, repo: repo, version: resolvedVersion)
        let lockEntry = lock.map {
            $0.newEntry ?? PluginsLockEntry(
                source: $0.source, resolvedVersion: resolvedVersion, pluginID: manifest.id, bundleName: record.bundleName,
                assetURL: download?.assetURL, zipSHA256: download?.zipSHA256, resolvedAt: Date()
            )
        }
        let previousRecord = store.record(forID: manifest.id)
        let intent = PendingPluginUpdate(
            pluginID: manifest.id, bundleFolder: "\(bundleName).statusplugin", backupFolder: nil, phase: .staged,
            previousRecord: previousRecord, lockSource: lock?.source,
            previousLockEntry: lock?.previousEntry, newRecord: record, newLockEntry: lockEntry, earlierLockEntries: [],
            localReplacement: previousRecord?.isLocal == true ? replacingLocal : nil
        )
        let placement = try placeBundle(pluginBundle, intent: intent, lockStore: lock?.store)
        do {
            try store.add(record)
            if lock == nil {
                try PluginUpdateBackups.shared.markMetadataCommitted(placement.destURL)
            }
        } catch {
            throw Self.undoPlacement(at: placement.destURL, after: error)
        }
        logger.info("Installed plugin \(manifest.name) v\(resolvedVersion)")
        return PlacedPlugin(record: record, lockEntry: lockEntry, replacedExisting: placement.replacedExisting)
    }

    /// Where the bundle recorded as `bundleName` is installed.
    func bundleURL(forBundleName bundleName: String) -> URL {
        pluginsDirectory.appendingPathComponent("\(bundleName).statusplugin")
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

    /// Read manifest.json from the plugin bundle, check version compatibility, and check that
    /// the bundle ships `plugin.dylib` and no other code. Uses the loader's checks so the
    /// installer never places a bundle the loader would refuse.
    func validateBundle(_ pluginBundle: URL) throws -> DylibPluginManifest {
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
        try DylibPluginLoader.shared.validateManifestFields(manifest)

        do {
            try PluginBundleChecks.checkCompatibility(of: manifest)
        } catch {
            logger.error("Refusing \(manifest.name): \(error.localizedDescription)")
            throw error
        }
        _ = try PluginBundleChecks.dylibURL(in: pluginBundle, allowLegacyName: false)

        return manifest
    }

    // MARK: - Uninstall

    /// Remove a plugin by ID. A local plugin cannot be downloaded again, so its bundle goes to the
    /// Trash instead of being deleted; when that fails, nothing changes.
    func uninstall(pluginID: String) throws {
        guard let record = store.record(forID: pluginID) else {
            logger.warning("Uninstall requested for unknown plugin ID: \(pluginID)")
            return
        }

        logger.info("Uninstalling plugin \(record.name) (\(pluginID))")

        let bundleURL = bundleURL(forBundleName: record.bundleName)
        if hasBundle(record) {
            if record.isLocal {
                try moveToTrash(bundleURL)
            } else {
                try FileManager.default.removeItem(at: bundleURL)
            }
        }
        PluginUpdateBackups.shared.discard(bundleURL)

        try store.remove(id: pluginID)
        logger.info("Uninstalled plugin \(record.name)")
    }

    /// Whether something is at the record's bundle path (a link there is not followed).
    func hasBundle(_ record: InstalledPluginRecord) -> Bool {
        let path = bundleURL(forBundleName: record.bundleName).path
        return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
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

        for plugin in store.plugins {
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

    // MARK: - Private

    /// Parse a GitHub address the user typed or a registry record keeps (see
    /// `GitHubRepository.init(url:)`).
    func parseGitHubURL(_ urlString: String) throws -> (owner: String, repo: String) {
        guard let repository = GitHubRepository(url: urlString) else {
            throw GitHubPluginError.invalidURL(urlString)
        }
        return (repository.owner, repository.repo)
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
            throw GitHubPluginError.rateLimited(resetAt: Self.rateLimitReset(from: httpResponse))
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
            throw GitHubPluginError.rateLimited(resetAt: Self.rateLimitReset(from: httpResponse))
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

    /// When a rate-limited request may be retried: `retry-after` (seconds, sent for secondary
    /// limits) wins, else `x-ratelimit-reset` (Unix time the hourly quota resets).
    nonisolated static func rateLimitReset(from response: HTTPURLResponse, now: Date = Date()) -> Date? {
        if let retryAfter = response.value(forHTTPHeaderField: "retry-after").flatMap(TimeInterval.init) {
            return now.addingTimeInterval(retryAfter)
        }
        if let reset = response.value(forHTTPHeaderField: "x-ratelimit-reset").flatMap(TimeInterval.init) {
            return Date(timeIntervalSince1970: reset)
        }
        return nil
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

// MARK: - Version helpers

extension GitHubPluginInstaller {
    /// Strip leading "v"/"V" prefix from version strings for consistent comparison.
    /// Both release tags ("v1.0.0") and manifest versions ("1.0.0" or "v1.0.0") are normalized.
    static func normalizeVersion(_ version: String) -> String {
        // At most one leading "v": "vv1.2.3" and "1.2.3v" are not plain versions and must not
        // turn into one.
        version.hasPrefix("v") || version.hasPrefix("V") ? String(version.dropFirst()) : version
    }

    /// Whether an update is available: only when both versions are plain MAJOR.MINOR[.PATCH]
    /// versions (after dropping a leading "v") and the latest is strictly greater. A version that
    /// does not parse, such as "1.2.0-beta" or a date, cannot be ordered, so it is unknown and never
    /// offered as an update (before, any difference counted as newer, so a downgrade or a
    /// prerelease was offered).
    static func needsUpdate(installed: String, latestTag: String) -> Bool {
        guard let installedVersion = PluginBundleChecks.parseVersion(normalizeVersion(installed)),
              let latestVersion = PluginBundleChecks.parseVersion(normalizeVersion(latestTag))
        else {
            return false
        }
        return latestVersion > installedVersion
    }
}

// MARK: - Ownership

extension GitHubPluginInstaller {
    /// A plugin id stays with the repository it was installed from. The id comes from the
    /// downloaded manifest, so without this check another repository could publish the same id
    /// and replace the installed plugin, along with the source its record names. A plugin
    /// installed locally (`make dev`, or a folder copied into plugins/) is not replaced by a
    /// download either, unless the user asked to replace that very plugin (`replacingLocal`, its
    /// id) and the download comes from the repository its record names. GitHub compares owner and
    /// repository names without case, and so does this.
    func checkOwnership(of pluginID: String, owner: String, repo: String, replacingLocal: String? = nil) throws {
        let source = "github.com/\(owner)/\(repo)"
        if let replacingLocal, replacingLocal != pluginID {
            logger.error("\(source) was to replace \(replacingLocal), refusing a release with id \(pluginID)")
            throw GitHubPluginError.pluginIDChanged(source: source, from: replacingLocal, to: pluginID)
        }
        if let existing = store.record(forID: pluginID) {
            if existing.isLocal, replacingLocal == nil {
                throw GitHubPluginError.pluginIDTaken(
                    id: pluginID, source: source,
                    installedFrom: "a local copy (plugins/\(existing.bundleName).statusplugin)"
                )
            }
            let installed = existing.githubURL.flatMap { try? parseGitHubURL($0) }
            guard let installed,
                  installed.owner.lowercased() == owner.lowercased(),
                  installed.repo.lowercased() == repo.lowercased()
            else {
                let from = installed.map { "github.com/\($0.owner)/\($0.repo)" } ?? "an unknown source"
                logger.error("\(pluginID) is installed from \(from), refusing to replace it from \(source)")
                throw GitHubPluginError.pluginIDTaken(id: pluginID, source: source, installedFrom: from)
            }
        }
        // A repository has one installed plugin. A release that changes the id would install
        // next to the old plugin, which then keeps running without its own lock entry.
        if let previous = store.plugins.first(where: { record in
            record.id != pluginID && !record.isLocal && isInstalled(record, from: owner, repo: repo)
        }) {
            logger.error("\(source) has \(previous.id) installed, refusing a release with id \(pluginID)")
            throw GitHubPluginError.pluginIDChanged(source: source, from: previous.id, to: pluginID)
        }
        // Another folder holding this id was placed by hand (`make dev`, or an older install under
        // the archive's folder name that has no record yet), whatever its name. The loader
        // registers it as a local plugin when it starts; installing next to it would leave two
        // copies of one plugin.
        let recordedFolder = store.record(forID: pluginID)?.bundleName.lowercased()
        if let folder = bundleFolders(holding: pluginID).first(where: { $0.lowercased() != recordedFolder }) {
            throw GitHubPluginError.pluginIDTaken(
                id: pluginID, source: source, installedFrom: "a local copy (plugins/\(folder).statusplugin)"
            )
        }
    }

    /// Whether `record` was installed from `owner/repo`, compared without case.
    private func isInstalled(_ record: InstalledPluginRecord, from owner: String, repo: String) -> Bool {
        guard let installed = record.githubURL.flatMap({ try? parseGitHubURL($0) }) else {
            return false
        }
        return installed.owner.lowercased() == owner.lowercased() && installed.repo.lowercased() == repo.lowercased()
    }

    /// Names (without `.statusplugin`) of the bundles in the plugins directory whose manifest has
    /// `pluginID`, in name order.
    private func bundleFolders(holding pluginID: String) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: pluginsDirectory.path)) ?? []
        return names.filter { $0.hasSuffix(".statusplugin") && !$0.hasPrefix(".") }.sorted()
            .filter { Self.manifestID(inBundle: pluginsDirectory.appendingPathComponent($0)) == pluginID }
            .map { String($0.dropLast(".statusplugin".count)) }
    }

    /// A bundle name must be a plain file name that is not hidden. Manifest ids already pass the
    /// loader's field check; this also rules out a leading dot or dash.
    private static let bundleNamePattern = /^[a-zA-Z0-9][a-zA-Z0-9._-]*$/

    /// Folder name (without `.statusplugin`) to install a plugin under. New installs use the
    /// manifest id, so two plugins can no longer share a folder just because their archives used
    /// the same folder name. A plugin that is already installed keeps the folder its record
    /// names: installs made before this rule used the archive's folder name, and the loader finds
    /// bundles by scanning the directory, so they keep loading and updates replace them in place.
    /// Throws when the folder already holds, or is recorded for, a different plugin id.
    func bundleName(for manifest: DylibPluginManifest) throws -> String {
        let name: String
        if let existing = store.record(forID: manifest.id),
           !existing.bundleName.isEmpty, !existing.bundleName.contains("/"),
           ![".", ".."].contains(existing.bundleName)
        {
            name = existing.bundleName
        } else {
            guard manifest.id.wholeMatch(of: Self.bundleNamePattern) != nil else {
                throw PluginLoadError.invalidManifestField("id", manifest.id)
            }
            name = manifest.id
        }

        // Compare case-insensitively: the default APFS volume treats "A" and "a" as one folder.
        if let other = store.plugins.first(where: {
            $0.id != manifest.id && $0.bundleName.lowercased() == name.lowercased()
        }) {
            logger.error("Bundle name \(name) is recorded for \(other.id), refusing to install \(manifest.id)")
            throw GitHubPluginError.bundleNameTaken(name: name, owner: other.id)
        }
        let destURL = pluginsDirectory.appendingPathComponent("\(name).statusplugin")
        if FileManager.default.fileExists(atPath: destURL.path) {
            let onDisk = Self.manifestID(inBundle: destURL)
            guard onDisk == manifest.id else {
                logger.error("\(name).statusplugin on disk is not \(manifest.id), refusing to replace it")
                throw GitHubPluginError.bundleNameTaken(name: name, owner: onDisk)
            }
        }
        return name
    }

    /// Whether `plugins/<bundleName>.statusplugin` is in place and holds `pluginID` in a bundle the
    /// loader would accept, judged without running it: the loader's manifest field, StatusBarKit
    /// compatibility, dylib and ownership checks. A sync only skips a plugin whose bundle passes.
    func installedBundleIsIntact(bundleName: String, pluginID: String) -> Bool {
        let bundle = pluginsDirectory.appendingPathComponent("\(bundleName).statusplugin")
        guard let manifest = Self.installedManifest(inBundle: bundle), manifest.id == pluginID else {
            return false
        }
        do {
            try DylibPluginLoader.shared.validateManifestFields(manifest)
            try PluginBundleChecks.checkCompatibility(of: manifest)
            let dylib = try PluginBundleChecks.dylibURL(in: bundle, allowLegacyName: true)
            try PluginBundleChecks.checkOwnership(of: bundle, dylib: dylib)
            return true
        } catch {
            logger.warning("Installed \(bundleName).statusplugin would not load: \(error.localizedDescription)")
            return false
        }
    }

    /// The id in a bundle's manifest.json, or nil when it cannot be read.
    private static func manifestID(inBundle bundle: URL) -> String? {
        installedManifest(inBundle: bundle)?.id
    }

    /// A bundle's manifest.json, or nil when the bundle is not a folder or the manifest cannot be
    /// read (it is read only when it is a regular file).
    private static func installedManifest(inBundle bundle: URL) -> DylibPluginManifest? {
        let manifestURL = bundle.appendingPathComponent("manifest.json")
        guard (try? PluginBundleChecks.requireBundleFolder(bundle)) != nil,
              (try? PluginBundleChecks.requireRegularFile(manifestURL, followLinks: false)) != nil
        else {
            return nil
        }
        return try? JSONDecoder().decode(DylibPluginManifest.self, from: Data(contentsOf: manifestURL))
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

// MARK: - Placing bundles

extension GitHubPluginInstaller {
    /// Create the plugins directory owner-only (0700): every dylib in it is loaded into the app,
    /// so no other user may be able to add one. Its parent (~/.config/statusbar) is created 0700
    /// too when missing; an existing parent belongs to the user and is left as it is.
    nonisolated static func createPluginsDirectory(at pluginsDirectory: URL) throws {
        let fm = FileManager.default
        let configDirectory = pluginsDirectory.deletingLastPathComponent()
        try fm.createDirectory(at: configDirectory.deletingLastPathComponent(), withIntermediateDirectories: true)
        for directory in [configDirectory, pluginsDirectory] where !fm.fileExists(atPath: directory.path) {
            do {
                try fm.createDirectory(
                    at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
                )
            } catch CocoaError.fileWriteFileExists {
                // Created in the meantime by another writer; leave its permissions alone.
            }
        }
    }

    /// Throw unless the plugins directory is missing or safe to use (see
    /// `DylibPluginLoader.checkPluginsDirectory`). Run before anything reads state from it.
    func checkPluginsDirectoryIfPresent() throws {
        guard FileManager.default.fileExists(atPath: pluginsDirectory.path) else {
            return
        }
        try DylibPluginLoader.checkPluginsDirectory(pluginsDirectory)
    }

    /// Remove group and world write access from a staged bundle and everything in it. The walk
    /// does not follow links; the staged tree has none (`findSinglePluginBundle`).
    nonisolated static func removeGroupAndWorldWrite(inBundle bundle: URL) throws {
        let fm = FileManager.default
        let entries = try fm.subpathsOfDirectory(atPath: bundle.path).map { bundle.appendingPathComponent($0) }
        for url in [bundle] + entries {
            let attributes = try fm.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType != .typeSymbolicLink,
                  let mode = attributes[.posixPermissions] as? Int, mode & 0o022 != 0
            else {
                continue
            }
            try fm.setAttributes([.posixPermissions: mode & ~0o022], ofItemAtPath: url.path)
        }
    }

    /// Largest data file `carryOverDataFiles` copies into an updated bundle.
    nonisolated static let maxCarriedFileBytes = 1_048_576

    /// Some plugins keep their own data inside their bundle (quickactions keeps `config.json`
    /// there, and its next release moves it out on first launch). Replacing the bundle would delete
    /// that data before the new code could move it, so each top-level entry of the old bundle that
    /// the new bundle does not ship is copied into the staged new bundle, before it replaces the
    /// old one. What the new bundle ships under the same name wins.
    ///
    /// Data files are copied: regular files that are not `manifest.json`, a dylib or shared
    /// library, executable, or Mach-O. The copy keeps the file's permissions without execute bits
    /// (0600 stays 0600). Everything else (folders, links, special files, code) is left behind,
    /// and its names are returned so the user can be told. A data file larger than
    /// `maxCarriedFileBytes`, or one that cannot be read or written, fails the update, so the
    /// installed version and its data stay as they were.
    ///
    /// Both bundles are opened without following links and every file is opened relative to them,
    /// so a link (the old bundle itself, or a file in it) cannot make this read or write a file
    /// elsewhere. Copies are created only if missing (`O_EXCL`), as 0600, and get their final
    /// permissions through the open file.
    /// - Returns: The names of the entries that were not copied.
    nonisolated static func carryOverDataFiles(from oldBundle: URL, into newBundle: URL) throws -> [String] {
        let oldFD = try openBundleFolder(oldBundle)
        defer { close(oldFD) }
        let newFD = try openBundleFolder(newBundle)
        defer { close(newFD) }

        var notCarried: [String] = []
        for name in try directoryEntries(oldFD).sorted()
            where name != "manifest.json" && name != PluginBundleChecks.dylibName
        {
            var info = stat()
            // Anything the new bundle ships under that name (even a dangling link) wins.
            if fstatat(newFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                continue
            }
            guard errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard let data = try readCarriableFile(named: name, in: oldFD) else {
                logger.warning("Not carrying \(name) over to the updated plugin: it is not a data file")
                notCarried.append(name)
                continue
            }
            try writeNewFile(named: name, in: newFD, contents: data.contents, mode: data.mode & 0o666)
        }
        return notCarried
    }

    /// A bundle folder opened without following a link at its own path.
    nonisolated private static func openBundleFolder(_ url: URL) throws -> Int32 {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ELOOP || errno == ENOTDIR {
                throw PluginLoadError.bundleNotAFolder(url.lastPathComponent)
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return fd
    }

    /// Names in the open folder `fd`, without "." and "..".
    nonisolated private static func directoryEntries(_ fd: Int32) throws -> [String] {
        let copy = dup(fd)
        guard copy >= 0, let dir = fdopendir(copy) else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if copy >= 0 {
                close(copy)
            }
            throw POSIXError(code)
        }
        defer { closedir(dir) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != ".", name != ".." {
                names.append(name)
            }
        }
        guard errno == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return names
    }

    /// The contents and permission bits of `name` in the open folder `dirFD` when it is a data file
    /// `carryOverDataFiles` copies, else nil. Opened without following links and checked on the
    /// open file, so it cannot be swapped for something else between the check and the read.
    nonisolated private static func readCarriableFile(
        named name: String,
        in dirFD: Int32
    ) throws -> (contents: Data, mode: mode_t)? {
        if ["dylib", "so"].contains((name as NSString).pathExtension.lowercased()) {
            return nil
        }
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            // ELOOP: a symbolic link, which is never copied.
            if errno == ELOOP {
                return nil
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o111 == 0 else {
            return nil
        }
        let contents = try handle.read(upToCount: maxCarriedFileBytes + 1) ?? Data()
        guard info.st_size <= maxCarriedFileBytes, contents.count <= maxCarriedFileBytes else {
            throw PluginUpdateError.dataFileTooLarge(name: name, limit: maxCarriedFileBytes)
        }
        guard !PluginBundleChecks.machOMagics.contains([UInt8](contents.prefix(4))) else {
            return nil
        }
        return (contents, info.st_mode & 0o777)
    }

    /// Create `name` in the open folder `dirFD` (failing if anything is already there, a link
    /// included), write `contents`, and set `mode` on the open file.
    nonisolated private static func writeNewFile(named name: String, in dirFD: Int32, contents: Data, mode: mode_t) throws {
        let fd = openat(dirFD, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: contents)
        guard fchmod(fd, mode) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Tell the user which entries of the installed version an update leaves behind.
    private static func reportNotCarriedOver(_ names: [String], pluginID: String) {
        guard !names.isEmpty else {
            return
        }
        ToastManager.shared.post(ToastRequest(
            title: "Plugin files not kept",
            message: "Updating \(pluginID) does not copy these entries of the installed version to the new one"
                + " (only data files are copied): \(names.joined(separator: ", "))",
            icon: "exclamationmark.triangle",
            level: .warning,
            duration: 12
        ))
    }

    /// The registry record for a placed bundle. An installed plugin's record is updated (keeping
    /// its folder, install date and on/off setting).
    private func newRecord(
        manifest: DylibPluginManifest,
        bundleName: String,
        owner: String,
        repo: String,
        version releaseVersion: String
    ) -> InstalledPluginRecord {
        // Use the release tag version for the registry record.
        // checkForUpdates() compares against tag versions, so the registry must
        // store tag-based versions to avoid perpetual "update available" mismatches
        // (manifest version may lag behind the tag if the plugin author forgets to bump it).
        let normalizedURL = "https://github.com/\(owner)/\(repo)"
        // Look up by id only: matching on the bundle name let a different plugin take over
        // another plugin's record when their archives used the same folder name.
        return if let existing = store.record(forID: manifest.id) {
            existing.updating(
                name: manifest.name,
                version: releaseVersion,
                githubURL: normalizedURL,
                isLocal: false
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
    }

    /// Undo a placement after `error`; the error to throw says whether the undo worked.
    static func undoPlacement(at destURL: URL, after error: any Error) -> any Error {
        switch PluginUpdateBackups.shared.rollBack(destURL) {
        case .noBackup,
             .restored:
            error
        case let .failed(pluginID, restoreError):
            PluginUpdateError.restoreFailed(
                pluginID: pluginID, reason: error.localizedDescription,
                restoreError: restoreError.localizedDescription
            )
        }
    }

    /// Put a validated bundle in the plugins directory without a moment where neither version is
    /// there. The bundle is staged next to the destination under a hidden name the loader skips,
    /// checked again there (moving out of the temp directory can be a copy), and swapped in with
    /// `replaceItemAt`. On an update the old bundle's own data files are carried over first (see
    /// `carryOverDataFiles`), and the replaced version is kept as a backup until the new one is
    /// settled. `intent` (the previous and the new state) is recorded in `PluginUpdateBackups`
    /// before anything is moved, and the swap after.
    private func placeBundle(
        _ pluginBundle: URL,
        intent: PendingPluginUpdate,
        lockStore: PluginsManifestStore?
    ) throws -> (destURL: URL, replacedExisting: Bool) {
        let fm = FileManager.default
        try Self.createPluginsDirectory(at: pluginsDirectory)
        // Fail closed, as the loader does: a folder others can write to could already hold code.
        try DylibPluginLoader.checkPluginsDirectory(pluginsDirectory)
        let destURL = pluginsDirectory.appendingPathComponent(intent.bundleFolder)
        let stagingDir = pluginsDirectory.appendingPathComponent(
            "\(PluginUpdateBackups.stagingPrefix)\(UUID().uuidString)"
        )
        try fm.createDirectory(
            at: stagingDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: stagingDir) }

        try fm.moveItem(at: pluginBundle, to: stagingDir.appendingPathComponent(pluginBundle.lastPathComponent))
        let staged = try Self.findSinglePluginBundle(in: stagingDir)
        // unzip keeps the archive's permissions; the loader refuses a bundle others can write to.
        try Self.removeGroupAndWorldWrite(inBundle: staged)
        let replacing = (try? fm.attributesOfItem(atPath: destURL.path)) != nil
        var notCarried: [String] = []
        if replacing {
            notCarried = try Self.carryOverDataFiles(from: destURL, into: staged)
        }
        _ = try validateBundle(staged)
        defer { Self.reportNotCarriedOver(notCarried, pluginID: intent.pluginID) }

        let backups = PluginUpdateBackups.shared
        let pending = backups.hasBackup(for: destURL)
        let backupURL = PluginUpdateBackups.backupURL(for: destURL)
        if replacing, !pending {
            try? fm.removeItem(at: backupURL) // left over from an earlier run
        }
        var recorded = intent
        recorded.backupFolder = replacing ? backupURL.lastPathComponent : nil
        recorded.previousBundle = replacing ? PluginBundleIdentity(of: destURL) : nil
        recorded.newBundle = PluginBundleIdentity(of: staged)
        // On disk before the old bundle is moved aside, so a crash during the swap cannot lose it.
        let earlier = try backups.begin(recorded, store: store, lockStore: lockStore, for: destURL)
        do {
            if !replacing {
                try fm.moveItem(at: staged, to: destURL)
            } else if pending {
                // An earlier update has not been loaded yet. Its backup is the version that last
                // ran, so keep it and drop the version that never loaded.
                _ = try fm.replaceItemAt(destURL, withItemAt: staged)
            } else {
                _ = try fm.replaceItemAt(
                    destURL,
                    withItemAt: staged,
                    backupItemName: backupURL.lastPathComponent,
                    options: .withoutDeletingBackupItem
                )
            }
        } catch {
            backups.abandon(destURL, restoring: earlier)
            throw error
        }
        backups.checkpoint(.bundleMoved, at: destURL)
        do {
            try backups.markSwapped(destURL)
        } catch {
            throw Self.undoPlacement(at: destURL, after: error)
        }
        return (destURL, replacing)
    }
}

// MARK: - PluginUpdateError

/// An update that was placed but did not end up running.
enum PluginUpdateError: Error, LocalizedError {
    /// The update failed to load and the version before it was put back.
    case rolledBack(pluginID: String, reason: String)
    /// The update failed and the version before it could not be put back. Its copy stays in the
    /// plugins folder as `.<name>.statusplugin.previous`.
    case restoreFailed(pluginID: String, reason: String, restoreError: String)
    /// The installed version keeps a data file in its folder that is too large to copy into the
    /// new version; nothing was changed.
    case dataFileTooLarge(name: String, limit: Int)

    var errorDescription: String? {
        switch self {
        case let .rolledBack(id, reason):
            "The update of \(id) could not be loaded (\(reason)), so the previous version was put back."
        case let .restoreFailed(id, reason, restoreError):
            "The update of \(id) could not be loaded (\(reason)), and the previous version could not be "
                + "put back (\(restoreError)). Reinstall the plugin."
        case let .dataFileTooLarge(name, limit):
            "The installed version keeps \(name) in its folder, which is larger than"
                + " \(GitHubPluginError.formatBytes(limit)) and so is not copied to the new version."
                + " The update was not installed, so the installed version and its files are unchanged."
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
