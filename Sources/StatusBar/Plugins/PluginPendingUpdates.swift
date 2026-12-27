import CryptoKit
import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar", category: "PluginUpdateBackups")

// MARK: - PluginLockContext

/// Where an install's plugins-lock.yml entry lives, so undoing it can put the previous entry (and
/// its checksum) back together with the previous bundle and registry record.
@MainActor
struct PluginLockContext {
    let store: PluginsManifestStore
    /// The plugins.yml source the entry is keyed by.
    let source: String
    /// The entry before the install; nil when the lock had none.
    let previousEntry: PluginsLockEntry?
    /// The entry the install is going to record. Nil: the installer builds it from the download
    /// (a frozen sync passes the locked entry, which it does not change).
    var newEntry: PluginsLockEntry?
}

// MARK: - LocalPluginReplacement

/// The user asked to replace a local plugin with its published version. plugins.yml does not have to
/// list a local plugin, so replacing one can add its entry; undoing the replacement takes that back,
/// or every later sync would try, and be refused, to install over the restored local plugin.
struct LocalPluginReplacement: Codable {
    let pluginID: String
    /// The plugins.yml entry for the source before the replacement; nil when it had none.
    let previousManifestEntry: PluginsManifestEntry?
    let newManifestEntry: PluginsManifestEntry
}

// MARK: - PluginTransactionPhase

/// How far an install or update got. Written to `.pending-updates.json` before each step, so a
/// crash at any point leaves enough on disk to finish or undo it.
enum PluginTransactionPhase: String, Codable {
    /// The new bundle is staged; the installed bundle may or may not have been swapped yet.
    case staged
    /// The new bundle is in place (the previous one, if any, is the backup).
    case swapped
    /// The registry and plugins-lock.yml (and plugins.yml for an install) record the new version.
    case metadataCommitted
    /// The new version loaded: only the backup is left to delete.
    case loaded
    /// Undoing: written before any bundle is moved back.
    case rollingBack
    /// The previous state is back; the entry is about to be dropped.
    case restored
}

// MARK: - PendingPluginUpdate

/// One install or update that is not finished: what was there before it, what it is putting in
/// place, and how far it got.
struct PendingPluginUpdate: Codable {
    let pluginID: String
    /// The installed bundle's folder name (`<name>.statusplugin`).
    let bundleFolder: String
    /// The hidden folder holding the previous version; nil for a first install (undoing it removes
    /// the new bundle).
    var backupFolder: String?
    var phase: PluginTransactionPhase
    /// Registry record before the install; nil when there was none.
    let previousRecord: InstalledPluginRecord?
    /// Source of the plugins-lock.yml entry; nil when the install does not touch the lock.
    let lockSource: String?
    let previousLockEntry: PluginsLockEntry?
    var newRecord: InstalledPluginRecord
    var newLockEntry: PluginsLockEntry?
    /// Lock entries written by earlier updates this one joined (placed but never loaded). Undoing
    /// puts the previous entry back over any of them as well.
    var earlierLockEntries: [PluginsLockEntry]
    /// What the previous bundle held when it was set aside (nil for a first install). A missing
    /// backup counts as already moved back only when this is what the destination holds.
    var previousBundle: PluginBundleIdentity?
    /// What the new bundle held when it was staged.
    var newBundle: PluginBundleIdentity?
    /// Set when what this replaces is a local plugin.
    var localReplacement: LocalPluginReplacement?
}

// MARK: - PluginBundleIdentity

/// What a bundle holds, recorded when an update is staged so that recovery can tell which version
/// is at the destination without trusting where files happen to be: the manifest's version and
/// the SHA-256 of the plugin's dylib (each nil when it cannot be read).
struct PluginBundleIdentity: Codable, Equatable {
    let version: String?
    let dylibSHA256: String?

    /// Nil when nothing is at `bundleURL` (a link there is not followed).
    init?(of bundleURL: URL) {
        guard (try? FileManager.default.attributesOfItem(atPath: bundleURL.path)) != nil else {
            return nil
        }
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        version = (try? JSONDecoder().decode(DylibPluginManifest.self, from: Data(contentsOf: manifestURL)))?.version
        dylibSHA256 = (try? PluginBundleChecks.dylibURL(in: bundleURL, allowLegacyName: true))
            .flatMap { try? Self.sha256(ofFileAt: $0) }
    }

    static func sha256(ofFileAt url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - PendingPluginUpdateFile

/// `.pending-updates.json` in the plugins directory: owner-only (0600), replaced atomically.
enum PendingPluginUpdateFile {
    nonisolated static let name = ".pending-updates.json"

    nonisolated static func url(in pluginsDirectory: URL) -> URL {
        pluginsDirectory.appendingPathComponent(name)
    }

    /// The pending updates recorded in `pluginsDirectory` (empty when there is no file).
    nonisolated static func read(in pluginsDirectory: URL) throws -> [PendingPluginUpdate] {
        let url = url(in: pluginsDirectory)
        guard try PluginsManifestStore.fileExists(url) else {
            return []
        }
        try PluginBundleChecks.requireRegularFile(url, followLinks: false)
        return try JSONDecoder().decode([PendingPluginUpdate].self, from: Data(contentsOf: url))
    }

    /// Replace the file with `updates` (removing it when there are none). Written to a temporary
    /// file created 0600 and renamed over the old one, so a crash leaves either version whole.
    nonisolated static func write(_ updates: [PendingPluginUpdate], in pluginsDirectory: URL) throws {
        let fm = FileManager.default
        let url = url(in: pluginsDirectory)
        guard !updates.isEmpty else {
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(updates)
        let temporary = pluginsDirectory.appendingPathComponent(".pending-updates.\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        guard rename(temporary.path, url.path) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            try? fm.removeItem(at: temporary)
            throw POSIXError(code)
        }
    }
}

// MARK: - PluginTransactionError

enum PluginTransactionError: Error, LocalizedError {
    /// `.pending-updates.json` could not be read, so what an earlier run left unfinished is unknown.
    case journalUnreadable(String)
    /// An earlier run left installs or updates unfinished that this process has not settled yet.
    case unrecovered([String])
    /// An install or update of this plugin is still in progress or being undone.
    case inProgress(String)
    /// The update of this plugin cannot be undone: its previous version is gone, and the
    /// destination does not hold it.
    case previousVersionMissing(String)

    var errorDescription: String? {
        switch self {
        case let .journalUnreadable(reason):
            "The record of unfinished plugin updates (plugins/\(PendingPluginUpdateFile.name)) could not be read"
                + " (\(reason)), so plugins are not installed, updated or removed, and plugins with a kept"
                + " previous version are not loaded. Fix or remove the file, then restart StatusBar."
        case let .unrecovered(ids):
            "Updates of \(ids.joined(separator: ", ")) were left unfinished. Restart StatusBar to finish or undo them."
        case let .inProgress(id):
            "An update of \(id) has not finished or could not be undone, so it is not loaded or changed."
                + " Restart StatusBar to finish or undo it."
        case let .previousVersionMissing(id):
            "The previous version of \(id) is missing and the installed copy is not that version, so its"
                + " update cannot be undone and \(id) is not loaded. Uninstall the plugin and install it again."
        }
    }
}

// MARK: - PluginTransactionCheckpoint

/// A point in an install or update where a crash would leave the files as they are now. Tests
/// copy the files at each one and run the startup recovery on the copy.
enum PluginTransactionCheckpoint {
    /// The phase is about to be written: everything the previous step changed (the registry,
    /// plugins-lock.yml, plugins.yml) is on disk, the journal still has the previous phase.
    case willRecord(PluginTransactionPhase)
    /// `.pending-updates.json` was written with this phase for the plugin (nil: entry dropped).
    case recorded(PluginTransactionPhase?)
    /// A bundle was moved (swapped in, moved back, removed) or a backup deleted.
    case bundleMoved
}

// MARK: - PluginUpdateBackups

/// Installs and updates that are placed but not settled. The installer records each one in
/// `.pending-updates.json` before it moves anything (`begin`), with what was there before and what
/// it puts in place, and moves the phase on after each step. Once the new version is recorded in
/// the registry and plugins-lock.yml (`markMetadataCommitted`) and loads (`settle`), the previous
/// version is deleted; when it fails to load or cannot be recorded, the previous bundle, registry
/// record and lock entry are put back (`rollBack`). After a restart or a crash the next startup
/// reads the file (`recoverPending`): an update that got as far as its metadata is tried and kept
/// or undone, anything earlier is undone. A backup is deleted only after the new version loaded
/// and its metadata is on disk.
@MainActor
final class PluginUpdateBackups {
    static let shared = PluginUpdateBackups()

    /// How putting the previous version back went.
    enum RestoreOutcome {
        /// There was no update waiting: nothing to put back.
        case noBackup
        /// The previous state is back. `lockConflict`: plugins-lock.yml was changed by someone else
        /// meanwhile, so its entry was left as they wrote it.
        case restored(pluginID: String, lockConflict: Bool)
        /// The update stays recorded (in memory and on disk), so a later attempt or the next
        /// startup can finish it. The plugin is not loaded meanwhile.
        case failed(pluginID: String, error: any Error)
    }

    private struct Transaction {
        var update: PendingPluginUpdate
        let store: PluginStore
        let lockStore: PluginsManifestStore?
    }

    /// Hidden names the loader skips: its scan only picks up `*.statusplugin`.
    nonisolated static let stagingPrefix = ".staging-"
    nonisolated static let backupSuffix = ".previous"

    private var transactions: [String: Transaction] = [:]
    /// Plugins directories whose `.pending-updates.json` this process has read (or found absent).
    private var readDirectories: Set<String> = []
    /// Plugins directories whose `.pending-updates.json` could not be read, and why.
    private var unreadableDirectories: [String: String] = [:]
    /// Why an install or update could not be finished or undone, per bundle. Its entry stays in
    /// the journal and the plugin is not loaded; startup reports these.
    private var failures: [String: String] = [:]

    /// Test hooks per plugins directory: called at each point a crash would leave the files in a
    /// new state.
    private var checkpoints: [String: (PluginTransactionCheckpoint) -> Void] = [:]

    func setCheckpoint(_ handler: ((PluginTransactionCheckpoint) -> Void)?, for pluginsDirectory: URL) {
        checkpoints[Self.key(pluginsDirectory)] = handler
    }

    /// Report a checkpoint for the plugins directory that holds `url`.
    func checkpoint(_ point: PluginTransactionCheckpoint, at url: URL) {
        checkpoints[Self.key(url.deletingLastPathComponent())]?(point)
    }

    nonisolated static func backupURL(for bundleURL: URL) -> URL {
        bundleURL.deletingLastPathComponent()
            .appendingPathComponent(".\(bundleURL.lastPathComponent)\(backupSuffix)")
    }

    private static func key(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    /// Whether an install or update of the bundle at `bundleURL` is not settled yet.
    func hasBackup(for bundleURL: URL) -> Bool {
        transactions[Self.key(bundleURL)] != nil
    }

    func phase(for bundleURL: URL) -> PluginTransactionPhase? {
        transactions[Self.key(bundleURL)]?.update.phase
    }

    /// Whether an update that is not settled yet replaced a local plugin, whose only copy is the backup.
    func replacesLocalPlugin(at bundleURL: URL) -> Bool {
        transactions[Self.key(bundleURL)]?.update.localReplacement != nil
    }

    // MARK: Checks

    /// Throws while installs, updates and removals in `pluginsDirectory` must wait: its journal
    /// could not be read, or holds entries from an earlier run this process has not recovered.
    func checkMutationsAllowed(in pluginsDirectory: URL) throws {
        try checkJournal(in: pluginsDirectory)
    }

    /// Throws when the bundle must not be loaded: its install or update is mid-way or could not be
    /// undone, or the journal could not be read and a previous version of it is kept.
    func checkLoadAllowed(_ bundleURL: URL) throws {
        let directory = bundleURL.deletingLastPathComponent()
        if let reason = unreadableDirectories[Self.key(directory)],
           FileManager.default.fileExists(atPath: Self.backupURL(for: bundleURL).path)
        {
            throw PluginTransactionError.journalUnreadable(reason)
        }
        guard let transaction = transactions[Self.key(bundleURL)] else {
            return
        }
        switch transaction.update.phase {
        case .loaded,
             .metadataCommitted:
            return
        case .restored,
             .rollingBack,
             .staged,
             .swapped:
            throw PluginTransactionError.inProgress(transaction.update.pluginID)
        }
    }

    private func checkJournal(in directory: URL) throws {
        let key = Self.key(directory)
        if let reason = unreadableDirectories[key] {
            throw PluginTransactionError.journalUnreadable(reason)
        }
        guard !readDirectories.contains(key) else {
            return
        }
        // Not read in this process yet (startup recovery did not run for it): an entry an earlier
        // run left must not be overwritten.
        let pending: [PendingPluginUpdate]
        do {
            pending = try PendingPluginUpdateFile.read(in: directory)
        } catch {
            throw PluginTransactionError.journalUnreadable(error.localizedDescription)
        }
        guard pending.isEmpty else {
            throw PluginTransactionError.unrecovered(pending.map(\.pluginID))
        }
        readDirectories.insert(key)
    }

    // MARK: Steps

    /// Record an install or update before anything is moved. When an earlier update of the same
    /// bundle is placed but not loaded yet, this one joins it: the previous state stays the one
    /// before the earlier update (the version that last ran), and its backup is kept. Returns the
    /// earlier update, for `abandon` if the swap fails.
    @discardableResult
    func begin(
        _ update: PendingPluginUpdate,
        store: PluginStore,
        lockStore: PluginsManifestStore?,
        for bundleURL: URL
    ) throws -> PendingPluginUpdate? {
        let directory = bundleURL.deletingLastPathComponent()
        try checkJournal(in: directory)
        let key = Self.key(bundleURL)
        let earlier = transactions[key]
        var transaction = Transaction(update: update, store: store, lockStore: lockStore)
        if let earlier {
            guard earlier.update.phase == .metadataCommitted else {
                throw PluginTransactionError.inProgress(update.pluginID)
            }
            transaction = earlier
            transaction.update.phase = .staged
            transaction.update.newRecord = update.newRecord
            if let written = earlier.update.newLockEntry {
                transaction.update.earlierLockEntries.append(written)
            }
            transaction.update.newLockEntry = update.newLockEntry
            transaction.update.newBundle = update.newBundle
        }
        transactions[key] = transaction
        do {
            try persist(directory: directory)
        } catch {
            transactions[key] = earlier
            throw error
        }
        checkpoint(.recorded(.staged), at: bundleURL)
        return earlier?.update
    }

    /// The swap failed and nothing was moved: forget this install, keeping an earlier one it joined.
    func abandon(_ bundleURL: URL, restoring earlier: PendingPluginUpdate?) {
        let key = Self.key(bundleURL)
        if let earlier, var transaction = transactions[key] {
            transaction.update = earlier
            transactions[key] = transaction
        } else {
            transactions.removeValue(forKey: key)
        }
        persistLogging(directory: bundleURL.deletingLastPathComponent())
    }

    func markSwapped(_ bundleURL: URL) throws {
        try setPhase(.swapped, for: bundleURL)
    }

    /// The registry and plugins-lock.yml record the new version. Until this is on disk, a restart
    /// undoes the install.
    func markMetadataCommitted(_ bundleURL: URL) throws {
        try setPhase(.metadataCommitted, for: bundleURL)
    }

    /// Load a bundle and settle its update: an update whose metadata is committed is kept when
    /// `load` succeeds (its backup deleted) and undone when it fails (`PluginUpdateError`). A first
    /// install that fails to load has no version to go back to, so it stays installed and the load
    /// error is thrown (it is listed under load errors, as before; undoing it would only make the
    /// next sync download it again). A bundle without a pending update just loads. Another copy of
    /// the plugin already running (`duplicatePluginID`), or older code of it still held by the
    /// process (`restartRequired`), says nothing about the update, so it is left pending.
    func settle<T>(_ bundleURL: URL, load: () throws -> T) throws -> T {
        try checkLoadAllowed(bundleURL)
        guard let transaction = transactions[Self.key(bundleURL)] else {
            return try load()
        }
        let value: T
        do {
            value = try load()
        } catch {
            switch error {
            case PluginLoadError.duplicatePluginID,
                 PluginLoadError.restartRequired:
                throw error
            default:
                break
            }
            guard transaction.update.backupFolder != nil else {
                finishLoaded(bundleURL)
                throw error
            }
            switch rollBack(bundleURL) {
            case .noBackup:
                throw error
            case let .restored(pluginID, _):
                throw PluginUpdateError.rolledBack(pluginID: pluginID, reason: error.localizedDescription)
            case let .failed(pluginID, restoreError):
                throw PluginUpdateError.restoreFailed(
                    pluginID: pluginID, reason: error.localizedDescription,
                    restoreError: restoreError.localizedDescription
                )
            }
        }
        finishLoaded(bundleURL)
        return value
    }

    /// The new version loaded and its metadata is on disk: the previous version is no longer
    /// needed. If the phase cannot be recorded, the backup stays and the next startup finishes.
    func finishLoaded(_ bundleURL: URL) {
        let key = Self.key(bundleURL)
        guard let transaction = transactions[key] else {
            return
        }
        let directory = bundleURL.deletingLastPathComponent()
        if transaction.update.phase != .loaded {
            do {
                try setPhase(.loaded, for: bundleURL)
            } catch {
                logger.error("Could not record that \(transaction.update.pluginID) loaded: \(error.localizedDescription)")
                return
            }
        }
        if let backupFolder = transaction.update.backupFolder {
            // The backup is the last working copy until the new version is known to be in place.
            guard Self.isIntact(bundleURL, pluginID: transaction.update.pluginID) else {
                logger.error("\(transaction.update.pluginID) is missing or damaged; putting the previous version back")
                _ = rollBack(bundleURL)
                return
            }
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(backupFolder))
            checkpoint(.bundleMoved, at: bundleURL)
        }
        drop(bundleURL)
    }

    /// Whether the bundle is one the loader would read: a folder with a manifest.json for
    /// `pluginID` and one dylib, which only the user can write to.
    private static func isIntact(_ bundleURL: URL, pluginID: String) -> Bool {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        do {
            try PluginBundleChecks.requireBundleFolder(bundleURL)
            try PluginBundleChecks.requireRegularFile(manifestURL, followLinks: false)
            let manifest = try JSONDecoder().decode(DylibPluginManifest.self, from: Data(contentsOf: manifestURL))
            let dylib = try PluginBundleChecks.dylibURL(in: bundleURL, allowLegacyName: true)
            try PluginBundleChecks.checkOwnership(of: bundleURL, dylib: dylib)
            return manifest.id == pluginID
        } catch {
            return false
        }
    }

    /// Forget a settled entry, on disk too.
    private func drop(_ bundleURL: URL) {
        transactions.removeValue(forKey: Self.key(bundleURL))
        failures.removeValue(forKey: Self.key(bundleURL))
        persistLogging(directory: bundleURL.deletingLastPathComponent())
        checkpoint(.recorded(nil), at: bundleURL)
    }

    /// Put the previous bundle, registry record and lock entry back (for a first install: remove
    /// the new bundle and its record). The intent is recorded before anything moves, and each step
    /// can be repeated, so a crash or a failure part way is finished by a later attempt or the next
    /// startup. The lock entry is put back only when it is still the one this install wrote (or
    /// already the previous one): an entry someone else changed meanwhile is kept, and reported.
    /// Undoing the replacement of a local plugin puts its plugins.yml entry back the same way.
    func rollBack(_ bundleURL: URL) -> RestoreOutcome {
        let key = Self.key(bundleURL)
        guard let transaction = transactions[key] else {
            return .noBackup
        }
        let update = transaction.update
        var lockConflict = false
        do {
            if update.phase != .rollingBack {
                try setPhase(.rollingBack, for: bundleURL)
            }
            try restoreBundle(update, at: bundleURL)
            try restoreRecord(update, in: transaction.store)
            if let source = update.lockSource, let lockStore = transaction.lockStore {
                lockConflict = try !lockStore.restoreLockEntry(
                    source: source, to: update.previousLockEntry,
                    ifCurrentIsOneOf: [update.newLockEntry] + update.earlierLockEntries
                )
            }
            if let replacement = update.localReplacement {
                try transaction.lockStore?.restoreManifestEntry(
                    to: replacement.previousManifestEntry, ifCurrentIs: replacement.newManifestEntry
                )
            }
            try setPhase(.restored, for: bundleURL)
        } catch {
            logger.error("Failed to restore the previous version of \(update.pluginID): \(error.localizedDescription)")
            failures[key] = "\(update.pluginID): \(error.localizedDescription)"
            return .failed(pluginID: update.pluginID, error: error)
        }
        drop(bundleURL)
        if lockConflict {
            Self.reportLockConflict(pluginID: update.pluginID, source: update.lockSource ?? "")
        }
        logger.warning("Restored the state before the update of \(update.pluginID)")
        return .restored(pluginID: update.pluginID, lockConflict: lockConflict)
    }

    private func restoreBundle(_ update: PendingPluginUpdate, at bundleURL: URL) throws {
        let fm = FileManager.default
        let directory = bundleURL.deletingLastPathComponent()
        if let backupFolder = update.backupFolder {
            let backupURL = directory.appendingPathComponent(backupFolder)
            guard fm.fileExists(atPath: backupURL.path) else {
                // Already moved back (by an earlier attempt) only if the destination holds the
                // previous version. Otherwise the previous version is gone: there is nothing to put
                // back, and the plugin stays blocked.
                try Self.requirePreviousVersion(update, at: bundleURL)
                return
            }
            if fm.fileExists(atPath: bundleURL.path) {
                _ = try fm.replaceItemAt(bundleURL, withItemAt: backupURL)
            } else {
                try fm.moveItem(at: backupURL, to: bundleURL)
            }
            checkpoint(.bundleMoved, at: bundleURL)
            return
        }
        // A first install: take the new bundle away, but only if it is the one this install put
        // there (an earlier attempt may have removed it already).
        guard (try? fm.attributesOfItem(atPath: bundleURL.path)) != nil else {
            return
        }
        let data = try Data(contentsOf: bundleURL.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(DylibPluginManifest.self, from: data)
        guard manifest.id == update.pluginID else {
            throw PluginTransactionError.inProgress(update.pluginID)
        }
        try fm.removeItem(at: bundleURL)
        checkpoint(.bundleMoved, at: bundleURL)
    }

    /// The previous record, keeping whether the user has turned the plugin on or off meanwhile.
    private func restoreRecord(_ update: PendingPluginUpdate, in store: PluginStore) throws {
        let current = store.record(forID: update.pluginID)
        guard var previous = update.previousRecord else {
            if current != nil {
                try store.remove(id: update.pluginID)
            }
            return
        }
        if let current {
            previous.enabled = current.enabled
        }
        try store.add(previous)
    }

    /// The plugin was uninstalled: its pending update and backup go too.
    func discard(_ bundleURL: URL) {
        failures.removeValue(forKey: Self.key(bundleURL))
        guard let transaction = transactions.removeValue(forKey: Self.key(bundleURL)) else {
            return
        }
        let directory = bundleURL.deletingLastPathComponent()
        persistLogging(directory: directory)
        if let backupFolder = transaction.update.backupFolder {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(backupFolder))
        }
    }

    private func setPhase(_ phase: PluginTransactionPhase, for bundleURL: URL) throws {
        let key = Self.key(bundleURL)
        guard var transaction = transactions[key] else {
            return
        }
        checkpoint(.willRecord(phase), at: bundleURL)
        let earlier = transaction.update.phase
        transaction.update.phase = phase
        transactions[key] = transaction
        do {
            try persist(directory: bundleURL.deletingLastPathComponent())
        } catch {
            transaction.update.phase = earlier
            transactions[key] = transaction
            throw error
        }
        checkpoint(.recorded(phase), at: bundleURL)
    }

    private static func reportLockConflict(pluginID: String, source: String) {
        let message = "plugins-lock.yml was changed for \(source) while the update of \(pluginID) was undone, so its"
            + " entry was kept as it is. Check that it names the version you want."
        logger.warning("\(message)")
        Task { @MainActor in
            ToastManager.shared.post(ToastRequest(
                title: "plugins-lock.yml kept", message: message, icon: "exclamationmark.triangle",
                level: .warning, duration: 10
            ))
        }
    }

    // MARK: Persistence

    private func transactionKeys(in directory: URL) -> [String] {
        let directoryKey = Self.key(directory)
        return transactions.keys.filter { Self.key(URL(fileURLWithPath: $0).deletingLastPathComponent()) == directoryKey }
    }

    private func persist(directory: URL) throws {
        let updates = transactionKeys(in: directory).sorted().compactMap { transactions[$0]?.update }
        try PendingPluginUpdateFile.write(updates, in: directory)
    }

    /// For steps after which nothing can be undone anyway (dropping a finished entry): a stale
    /// entry is settled again at the next startup.
    private func persistLogging(directory: URL) {
        do {
            try persist(directory: directory)
        } catch {
            logger.error("Could not record pending plugin updates: \(error.localizedDescription)")
        }
    }
}

// MARK: - Recovery

extension PluginUpdateBackups {
    /// At startup, before anything else touches `pluginsDirectory`: read what a previous run left
    /// unfinished and settle what can be settled without loading code. An update whose metadata
    /// was committed stays pending, so loading the plugin keeps it or undoes it (`settle`); one
    /// that loaded has its backup deleted; anything earlier, or an undo that was cut off, is undone
    /// now. Running this again on the same files does the same. Returns the backup folders still
    /// needed, which `removeLeftovers` must keep, or nil when the record cannot be read: then
    /// nothing may be deleted, installs and removals wait, and bundles with a kept previous version
    /// are not loaded.
    func recoverPending(
        in pluginsDirectory: URL,
        store: PluginStore,
        lockStore: PluginsManifestStore
    ) -> Set<String>? {
        let directoryKey = Self.key(pluginsDirectory)
        // As in a fresh process: only what the file says is pending.
        for key in transactionKeys(in: pluginsDirectory) {
            transactions.removeValue(forKey: key)
            failures.removeValue(forKey: key)
        }
        unreadableDirectories.removeValue(forKey: directoryKey)
        readDirectories.remove(directoryKey)
        let pending: [PendingPluginUpdate]
        do {
            pending = try PendingPluginUpdateFile.read(in: pluginsDirectory)
        } catch {
            logger.error("Could not read pending plugin updates; keeping every backup: \(error.localizedDescription)")
            unreadableDirectories[directoryKey] = error.localizedDescription
            return nil
        }
        readDirectories.insert(directoryKey)
        for update in pending {
            let bundleURL = pluginsDirectory.appendingPathComponent(update.bundleFolder)
            transactions[Self.key(bundleURL)] = Transaction(update: update, store: store, lockStore: lockStore)
        }
        for update in pending {
            recover(update, bundleURL: pluginsDirectory.appendingPathComponent(update.bundleFolder))
        }
        return Set(pending.compactMap(\.backupFolder))
    }

    private func recover(_ update: PendingPluginUpdate, bundleURL: URL) {
        let fm = FileManager.default
        switch update.phase {
        case .staged:
            recoverStaged(update, bundleURL: bundleURL)
        case .rollingBack,
             .swapped:
            _ = rollBack(bundleURL)
        case .metadataCommitted:
            // Settled when the plugin is loaded (or stays pending while it is turned off). A new
            // bundle that is gone can never load, so the previous version comes back now.
            if (try? fm.attributesOfItem(atPath: bundleURL.path)) == nil {
                _ = rollBack(bundleURL)
            }
        case .loaded:
            // The backup is deleted only if the new version is in place; if it is missing or
            // damaged, the previous version comes back.
            finishLoaded(bundleURL)
        case .restored:
            drop(bundleURL)
        }
    }

    /// The journal was written before the swap; whether the swap happened shows on disk. Without
    /// a backup, an update was not swapped only if the destination still holds the previous
    /// version; otherwise its backup is gone, and the entry stays (the plugin is not loaded).
    private func recoverStaged(_ update: PendingPluginUpdate, bundleURL: URL) {
        let directory = bundleURL.deletingLastPathComponent()
        guard let backupFolder = update.backupFolder else {
            if (try? FileManager.default.attributesOfItem(atPath: bundleURL.path)) != nil {
                _ = rollBack(bundleURL)
            } else {
                drop(bundleURL)
            }
            return
        }
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(backupFolder).path) {
            _ = rollBack(bundleURL)
            return
        }
        do {
            try Self.requirePreviousVersion(update, at: bundleURL)
            drop(bundleURL)
        } catch {
            logger.error("Cannot settle the update of \(update.pluginID): \(error.localizedDescription)")
            failures[Self.key(bundleURL)] = "\(update.pluginID): \(error.localizedDescription)"
        }
    }

    /// Throws unless the bundle at `bundleURL` is the version the update replaced, as recorded
    /// when it was staged.
    private static func requirePreviousVersion(_ update: PendingPluginUpdate, at bundleURL: URL) throws {
        guard let previous = update.previousBundle, PluginBundleIdentity(of: bundleURL) == previous else {
            throw PluginTransactionError.previousVersionMissing(update.pluginID)
        }
    }

    /// Why installs or updates in `pluginsDirectory` could not be finished or undone, one message
    /// each, for startup to report.
    func recoveryFailures(in pluginsDirectory: URL) -> [String] {
        transactionKeys(in: pluginsDirectory).sorted().compactMap { failures[$0] }
    }

    /// Delete staging folders and backups left by an install that did not finish (the app quit
    /// or crashed). Called once at startup, before anything is installed. Only folders named the
    /// way the installer names them are removed; anything else that merely starts the same way
    /// (a local plugin, a user's file) is left alone, and so is every backup in `keeping` (those
    /// a pending update still needs).
    nonisolated static func removeLeftovers(in pluginsDirectory: URL, keeping: Set<String> = []) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: pluginsDirectory.path) else {
            return
        }
        // Staging folders are the prefix and a UUID; backups are `.<bundle name>.statusplugin.previous`.
        let staging = /^\.staging-[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}$/
        let backup = /^\.[a-zA-Z0-9][a-zA-Z0-9._-]*\.statusplugin\.previous$/
        for name in names where name.wholeMatch(of: staging) != nil || name.wholeMatch(of: backup) != nil {
            guard !keeping.contains(name) else {
                continue
            }
            let url = pluginsDirectory.appendingPathComponent(name)
            // Not followed: a link with an installer-like name is not the installer's.
            guard (try? fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory else {
                continue
            }
            try? fm.removeItem(at: url)
        }
    }
}
