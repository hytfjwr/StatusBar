import CryptoKit
import Foundation
import OSLog
import Yams

private let logger = Logger(subsystem: "com.statusbar", category: "PluginsManifestStore")

// MARK: - PluginsManifest

/// Top-level structure of plugins.yml. Declarative — the user's intent.
struct PluginsManifest: Codable, Equatable {
    var plugins: [PluginsManifestEntry]

    init(plugins: [PluginsManifestEntry] = []) {
        self.plugins = plugins
    }

    static let empty = Self()
}

// MARK: - PluginsManifestEntry

/// One entry in plugins.yml.
struct PluginsManifestEntry: Codable, Equatable {
    /// `github:owner/repo` format.
    var source: String
    /// `"1.2.0"` (exact) or `"latest"`.
    var version: String

    /// The repository `github:owner/repo` names (a trailing `.git` dropped once). Nil for a
    /// malformed source, including one that still ends in `.git` after that.
    func parseGitHubSource() -> GitHubRepository? {
        GitHubRepository(source: source)
    }

    /// Convert a "https://github.com/owner/repo" URL into the `github:owner/repo` form used by plugins.yml.
    /// Inverse of `parseGitHubSource()`.
    static func source(fromGitHubURL url: String?) -> String? {
        url.flatMap(GitHubRepository.init(url:))?.source
    }

    var isLatest: Bool {
        version == "latest"
    }

    /// The form sources are compared in everywhere: `GitHubRepository.key`. GitHub owner and
    /// repository names are case-insensitive, so `github:Alice/Weather`, `github:alice/weather`
    /// and `github:alice/weather.git` are one plugin and share one pin. A malformed source
    /// (refused before a sync or install changes anything) is compared as written, in lowercase.
    static func sourceKey(_ source: String) -> String {
        GitHubRepository(source: source)?.key ?? source.lowercased()
    }

    var sourceKey: String {
        Self.sourceKey(source)
    }
}

// MARK: - PluginsLock

/// Top-level structure of plugins-lock.yml. Resolved facts — re-installable snapshot.
struct PluginsLock: Codable, Equatable {
    /// Schema version for forward compatibility.
    var lockfileVersion: Int
    var plugins: [PluginsLockEntry]

    init(lockfileVersion: Int = 1, plugins: [PluginsLockEntry] = []) {
        self.lockfileVersion = lockfileVersion
        self.plugins = plugins
    }

    static let empty = Self()

    /// The entry for `source`, compared as `PluginsManifestEntry.sourceKey`.
    func entry(forSource source: String) -> PluginsLockEntry? {
        let key = PluginsManifestEntry.sourceKey(source)
        return plugins.first { $0.sourceKey == key }
    }
}

// MARK: - PluginsLockEntry

/// One resolved entry in plugins-lock.yml.
struct PluginsLockEntry: Codable, Equatable {
    /// Matches the `source` in plugins.yml ("github:owner/repo").
    var source: String
    /// Concrete version that was resolved (no leading "v").
    var resolvedVersion: String
    /// Matching `DylibPluginManifest.id` (e.g. "com.example.weather").
    var pluginID: String
    /// Bundle directory name without the `.statusplugin` extension.
    var bundleName: String
    /// Download URL of the `.statusplugin.zip` asset (nil only after a migration before the first sync).
    var assetURL: String?
    /// SHA-256 of the downloaded zip (hex, lowercase). Nil only after migration.
    var zipSHA256: String?
    /// When this lock entry was resolved.
    var resolvedAt: Date

    var sourceKey: String {
        PluginsManifestEntry.sourceKey(source)
    }

    /// Whether two entries (or their absence) record the same resolution: everything but when.
    static func sameResolution(_ lhs: Self?, _ rhs: Self?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            true
        case let (lhs?, rhs?):
            lhs.sourceKey == rhs.sourceKey && lhs.resolvedVersion == rhs.resolvedVersion
                && lhs.pluginID == rhs.pluginID && lhs.bundleName == rhs.bundleName
                && lhs.assetURL == rhs.assetURL && lhs.zipSHA256?.lowercased() == rhs.zipSHA256?.lowercased()
        default:
            false
        }
    }
}

// MARK: - PluginsManifestStore

/// Persists plugins.yml and plugins-lock.yml under `~/.config/statusbar/` and watches
/// the manifest for external edits. Sync logic lives in `PluginsManager` — this type
/// is purely I/O + change notification.
@MainActor
@Observable
final class PluginsManifestStore {
    static let shared = PluginsManifestStore()

    /// Last successfully loaded manifest. Defaults to empty when no file exists.
    private(set) var currentManifest: PluginsManifest = .empty
    /// Whether `currentManifest` was read from a plugins.yml that declares its plugins, even as
    /// `plugins: []`. False when the file is missing or blank: then the empty manifest is only a
    /// stand-in, and a sync must not take it as "remove every plugin".
    private(set) var manifestDeclared = false
    /// Last successfully loaded lock. Defaults to empty when no file exists.
    private(set) var currentLock: PluginsLock = .empty
    /// Why plugins.yml could not be read at startup. While set, `currentManifest` is a stand-in
    /// (empty), so nothing may be synced or written; a successful `reload()` clears it.
    private(set) var manifestLoadError: (any Error)?
    /// Why plugins-lock.yml could not be read at startup. While set, `currentLock` is a stand-in
    /// (empty): a sync would record fresh checksums over the pinned ones. `ensureReadable()`
    /// clears it once the file reads again.
    private(set) var lockLoadError: (any Error)?

    let manifestURL: URL
    let lockURL: URL

    /// Size cap for plugins.yml and plugins-lock.yml — large enough for hundreds of entries,
    /// small enough to reject billion-laughs attacks.
    private static let maxFileSize: UInt64 = 262_144 // 256 KB

    @ObservationIgnored
    private lazy var watcher = FileChangeWatcher(fileURL: manifestURL) { [weak self] in
        self?.checkManifestChanged()
    }

    /// plugins.yml as last read or written by the app. The watcher reports an edit only when the
    /// file differs from this, so the app's own writes are ignored however long they take, and an
    /// edit made right after one of them is still noticed.
    private var lastKnownManifestRevision: FileRevision?

    /// Both files as they were when the running mutation read them (see `beginMutation()`).
    private var mutationBaseline: (manifest: FileRevision?, lock: FileRevision?)?

    /// On-edit callback used by `PluginsManager` to surface a toast.
    var onExternalEdit: (@MainActor () -> Void)?

    private init() {
        let configDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/statusbar", isDirectory: true)
        manifestURL = configDir.appendingPathComponent("plugins.yml")
        lockURL = configDir.appendingPathComponent("plugins-lock.yml")
    }

    /// Testable initializer accepting custom file URLs.
    init(manifestURL: URL, lockURL: URL) {
        self.manifestURL = manifestURL
        self.lockURL = lockURL
    }

    // MARK: - Existence

    /// True also when it cannot be told whether the file exists, so nothing is created over it.
    var manifestExists: Bool {
        (try? Self.fileExists(manifestURL)) ?? true
    }

    var lockExists: Bool {
        (try? Self.fileExists(lockURL)) ?? true
    }

    /// Whether `url` exists. Only a missing file (ENOENT) counts as absent: a lookup that fails
    /// (no permission on the folder) or a symbolic link to a missing file (a dotfiles link whose
    /// target moved) throws, so it is never read as an empty file.
    nonisolated static func fileExists(_ url: URL) throws -> Bool {
        var info = stat()
        if stat(url.path, &info) == 0 {
            return true
        }
        let code = errno
        if code == ENOENT {
            guard lstat(url.path, &info) == 0 else {
                return false
            }
            throw PluginsManifestError.missingLinkTarget(url.lastPathComponent)
        }
        throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }

    // MARK: - Load

    /// Initial load called once from bootstrap. Missing or unparseable files yield empty defaults so
    /// the app can keep running. An unreadable file is kept as is and recorded in
    /// `manifestLoadError` / `lockLoadError`: syncing against an empty stand-in manifest would
    /// uninstall every plugin, and against an empty lock would drop every checksum pin.
    func load() {
        // A file that fails to load leaves no revision to compare with. Without this, the watcher's
        // first check would report it as edited.
        watcher.markCurrentVersionSeen()
        do {
            try adopt(loadManifestFromDisk())
            manifestLoadError = nil
        } catch {
            logger.error("Failed to load plugins.yml — sync is paused until it loads: \(error.localizedDescription)")
            currentManifest = .empty
            manifestLoadError = error
        }
        do {
            currentLock = try loadLockFromDisk().lock
            lockLoadError = nil
        } catch {
            logger.error("Failed to load plugins-lock.yml — sync is paused until it loads: \(error.localizedDescription)")
            currentLock = .empty
            lockLoadError = error
        }
    }

    /// Re-read plugins.yml after an external edit. Throws on parse error; the previously valid
    /// in-memory manifest stays for display, but the failure is recorded in `manifestLoadError`,
    /// so nothing is synced, installed or removed until the file reads again.
    func reload() throws {
        do {
            try adopt(loadManifestFromDisk())
            manifestLoadError = nil
        } catch {
            manifestLoadError = error
            throw error
        }
    }

    /// plugins.yml as read from disk. `declared` is false when the file is missing or blank (see
    /// `manifestDeclared`).
    private struct LoadedManifest {
        let manifest: PluginsManifest
        let declared: Bool
        let revision: FileRevision?
    }

    private func loadManifestFromDisk() throws -> LoadedManifest {
        let (yaml, revision) = try readYAML(at: manifestURL)
        guard let yaml else {
            return LoadedManifest(manifest: .empty, declared: false, revision: revision)
        }
        return try LoadedManifest(
            manifest: YAMLDecoder().decode(PluginsManifest.self, from: yaml), declared: true, revision: revision
        )
    }

    private func adopt(_ loaded: LoadedManifest) {
        currentManifest = loaded.manifest
        manifestDeclared = loaded.declared
        lastKnownManifestRevision = loaded.revision
    }

    private func loadLockFromDisk() throws -> (lock: PluginsLock, revision: FileRevision?) {
        let (yaml, revision) = try readYAML(at: lockURL)
        guard let yaml else {
            return (.empty, revision)
        }
        return try (YAMLDecoder().decode(PluginsLock.self, from: yaml), revision)
    }

    /// File contents within the size cap (nil when the file is missing or blank), and the revision
    /// they were read at (nil when the file is missing).
    private func readYAML(at url: URL) throws -> (yaml: String?, revision: FileRevision?) {
        guard try Self.fileExists(url) else {
            return (nil, nil)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = attrs[.size] as? UInt64 ?? 0
        guard size <= Self.maxFileSize else {
            throw PluginsManifestError.fileTooLarge(url.lastPathComponent)
        }
        let data = try Data(contentsOf: url)
        let revision = FileRevision(data: data, modificationDate: attrs[.modificationDate] as? Date)
        // Decoding with replacement characters would turn a damaged file into a different one
        // that parses, and a sync or save would then act on (and write back) the damaged text.
        guard let yaml = String(data: data, encoding: .utf8) else {
            throw PluginsManifestError.invalidEncoding(url.lastPathComponent)
        }
        if yaml.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (nil, revision)
        }
        return (yaml, revision)
    }

    /// Throws while plugins.yml or plugins-lock.yml could not be read, so nothing acts on an empty
    /// or stale stand-in. A file with a recorded failure is read again here: once the user fixes
    /// (or deletes) it, the next attempt goes ahead.
    func ensureReadable() throws {
        if manifestLoadError != nil {
            do {
                try adopt(loadManifestFromDisk())
                manifestLoadError = nil
            } catch {
                manifestLoadError = error
                throw PluginsManifestError.unreadable(file: manifestURL.lastPathComponent, reason: error.localizedDescription)
            }
        }
        if lockLoadError != nil {
            do {
                currentLock = try loadLockFromDisk().lock
                lockLoadError = nil
            } catch {
                lockLoadError = error
                throw PluginsManifestError.unreadable(file: lockURL.lastPathComponent, reason: error.localizedDescription)
            }
        }
    }

    // MARK: - Mutations

    /// Start a sync, install or removal: read both files from disk again, so an edit or damage
    /// since they were last read is acted on (or refused) rather than a stale copy, and remember
    /// their revisions. Until `endMutation()`, every save, and `ensureUnchanged()`, refuses to go
    /// on when either file changed on disk in the meantime.
    func beginMutation() throws {
        do {
            let loaded = try loadManifestFromDisk()
            currentManifest = loaded.manifest
            manifestDeclared = loaded.declared
            manifestLoadError = nil
            mutationBaseline = (manifest: loaded.revision, lock: nil)
        } catch {
            manifestLoadError = error
            throw PluginsManifestError.unreadable(file: manifestURL.lastPathComponent, reason: error.localizedDescription)
        }
        do {
            let (lock, revision) = try loadLockFromDisk()
            currentLock = lock
            lockLoadError = nil
            mutationBaseline?.lock = revision
        } catch {
            lockLoadError = error
            mutationBaseline = nil
            throw PluginsManifestError.unreadable(file: lockURL.lastPathComponent, reason: error.localizedDescription)
        }
    }

    func endMutation() {
        mutationBaseline = nil
    }

    /// Throws when plugins.yml or plugins-lock.yml changed on disk since `beginMutation()` (by
    /// anything but this store's own saves). Called before each step that changes installed
    /// plugins or writes a file, so a mutation never acts on, or overwrites, an edit it did not see.
    func ensureUnchanged() throws {
        guard let baseline = mutationBaseline else {
            return
        }
        if try FileRevision.current(of: manifestURL) != baseline.manifest {
            throw PluginsManifestError.changedDuringOperation(manifestURL.lastPathComponent)
        }
        if try FileRevision.current(of: lockURL) != baseline.lock {
            throw PluginsManifestError.changedDuringOperation(lockURL.lastPathComponent)
        }
    }

    // MARK: - Save

    /// Persist a manifest and update `currentManifest` on success.
    func saveManifest(_ manifest: PluginsManifest) throws {
        try ensureReadable()
        try ensureUnchanged()
        let revision = try write(YAMLEncoder().encode(manifest), to: manifestURL)
        currentManifest = manifest
        manifestDeclared = true
        lastKnownManifestRevision = revision
        mutationBaseline?.manifest = revision
    }

    /// Put plugins-lock.yml's entry for `source` back to `previous` (removing it when nil) when an
    /// install is undone, reading the file from disk now and leaving its other entries as they
    /// are. Only an entry that is still one the install wrote (`written`), or already `previous`,
    /// is touched: an entry someone else changed meanwhile is the user's, so it is kept and this
    /// returns false. Entries are compared without their `resolvedAt`.
    func restoreLockEntry(
        source: String,
        to previous: PluginsLockEntry?,
        ifCurrentIsOneOf written: [PluginsLockEntry?]
    ) throws -> Bool {
        try ensureReadable()
        let (onDisk, _) = try loadLockFromDisk()
        var lock = onDisk
        let key = PluginsManifestEntry.sourceKey(source)
        let index = lock.plugins.firstIndex { $0.sourceKey == key }
        let current = index.map { lock.plugins[$0] }
        if PluginsLockEntry.sameResolution(current, previous) {
            return true
        }
        guard written.contains(where: { PluginsLockEntry.sameResolution(current, $0) }) else {
            return false
        }
        switch (index, previous) {
        case let (index?, previous?):
            lock.plugins[index] = previous
        case let (index?, nil):
            lock.plugins.remove(at: index)
        case let (nil, previous?):
            lock.plugins.append(previous)
        case (nil, nil):
            return true
        }
        // Not `saveLock`: the entry was compared with the file as it is now, so an edit to the
        // other file since the mutation began must not stop the undo.
        let revision = try write(YAMLEncoder().encode(lock), to: lockURL)
        currentLock = lock
        mutationBaseline?.lock = revision
        return true
    }

    /// Put a plugins.yml entry back to `previous` (removing it when nil) when the replacement of a
    /// local plugin is undone, reading the file from disk now and leaving its other entries as they
    /// are. Only the entry the replacement wrote is touched: one edited or removed since is the user's.
    func restoreManifestEntry(to previous: PluginsManifestEntry?, ifCurrentIs written: PluginsManifestEntry) throws {
        try ensureReadable()
        let onDisk = try loadManifestFromDisk()
        var manifest = onDisk.manifest
        guard previous != written, let index = manifest.plugins.firstIndex(of: written) else {
            return
        }
        if let previous {
            manifest.plugins[index] = previous
        } else {
            manifest.plugins.remove(at: index)
        }
        let revision = try write(YAMLEncoder().encode(manifest), to: manifestURL)
        currentManifest = manifest
        manifestDeclared = true
        // An edit the watcher or the running mutation has not noticed yet must still be noticed.
        if lastKnownManifestRevision == onDisk.revision {
            lastKnownManifestRevision = revision
        }
        if let baseline = mutationBaseline, baseline.manifest == onDisk.revision {
            mutationBaseline?.manifest = revision
        }
    }

    /// Persist a lock file and update `currentLock` on success.
    func saveLock(_ lock: PluginsLock) throws {
        try ensureReadable()
        try ensureUnchanged()
        let revision = try write(YAMLEncoder().encode(lock), to: lockURL)
        currentLock = lock
        mutationBaseline?.lock = revision
    }

    /// Write atomically and return the revision of what was written. The hash is of the bytes
    /// written, so an edit landing right after the write still counts as a change.
    private func write(_ yaml: String, to url: URL) throws -> FileRevision {
        try ensureParentDirectoryExists(for: url)
        let data = Data(yaml.utf8)
        try data.write(to: url, options: .atomic)
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return FileRevision(data: data, modificationDate: attrs?[.modificationDate] as? Date)
    }

    private func ensureParentDirectoryExists(for url: URL) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
    }

    // MARK: - File watching

    /// Start watching plugins.yml for external edits.
    func startWatching() {
        watcher.start()
    }

    func stopWatching() {
        watcher.stop()
    }

    /// Report plugins.yml as edited when it differs from what the app last read or wrote. A
    /// deleted file is not reported (as before): acting on it would uninstall every plugin.
    func checkManifestChanged() {
        guard let revision = try? FileRevision.current(of: manifestURL),
              revision != lastKnownManifestRevision
        else {
            return
        }
        lastKnownManifestRevision = revision
        onExternalEdit?()
    }
}

// MARK: - FileRevision

/// What a file held at one point: size, modification date and a SHA-256 of the contents. Any
/// difference means the file was changed (or touched) since.
struct FileRevision: Equatable {
    let size: Int
    let modificationDate: Date?
    let sha256: String

    init(data: Data, modificationDate: Date?) {
        size = data.count
        self.modificationDate = modificationDate
        sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The file's revision now, or nil when it does not exist.
    static func current(of url: URL) throws -> Self? {
        guard try PluginsManifestStore.fileExists(url) else {
            return nil
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return try Self(data: Data(contentsOf: url), modificationDate: attrs[.modificationDate] as? Date)
    }
}

// MARK: - PluginsManifestError

enum PluginsManifestError: Error, LocalizedError {
    case fileTooLarge(String)
    case invalidSource(String)
    case unreadable(file: String, reason: String)
    case invalidEncoding(String)
    case changedDuringOperation(String)
    case missingLinkTarget(String)

    var errorDescription: String? {
        switch self {
        case let .fileTooLarge(fileName):
            "\(fileName) exceeds the 256 KB size limit"
        case let .invalidSource(source):
            "Invalid source (expected github:owner/repo): \(source)"
        case let .unreadable(file, reason):
            "\(file) could not be read, so plugins are not synced, installed or removed until it is fixed: \(reason)"
        case let .invalidEncoding(file):
            "\(file) is not valid UTF-8 text"
        case let .missingLinkTarget(file):
            "\(file) is a symbolic link to a file that does not exist"
        case let .changedDuringOperation(file):
            "\(file) changed on disk while plugins were being updated, so the update stopped before"
                + " changing it. Check the file and try again."
        }
    }
}
