import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar", category: "PluginsManager")

// MARK: - PluginsSyncResult

struct PluginsSyncResult {
    var installed: [String] = []
    var updated: [String] = []
    var uninstalled: [String] = []
    var skipped: [String] = []
    /// Sources the user declined in the confirmation dialog. Not failures: nothing went wrong, and
    /// the next sync asks again.
    var declined: [String] = []
    /// Failures: checksum mismatches, download, file and install errors.
    var errors: [(source: String, message: String)] = []
    /// Plugins no longer declared in plugins.yml that were kept, with their lock entries, because
    /// another entry was declined or failed (it may be meant to replace them). The next sync
    /// that goes through removes them.
    var postponedRemovals: [String] = []

    var hasErrors: Bool {
        !errors.isEmpty
    }

    var changedSomething: Bool {
        !installed.isEmpty || !updated.isEmpty || !uninstalled.isEmpty
    }

    /// A plugin this sync installed or updated did not end up running: count it as failed.
    mutating func recordActivationFailure(pluginID: String, message: String) {
        installed.removeAll { $0 == pluginID }
        updated.removeAll { $0 == pluginID }
        errors.append((source: pluginID, message: message))
    }

    /// Short human-readable summary for toasts and UI labels. "Already up to date" only when
    /// nothing changed, failed or was declined.
    var summary: String {
        let parts: [String] = [
            installed.isEmpty ? nil : "\(installed.count) installed",
            updated.isEmpty ? nil : "\(updated.count) updated",
            uninstalled.isEmpty ? nil : "\(uninstalled.count) removed",
            errors.isEmpty ? nil : "\(errors.count) failed",
            declined.isEmpty ? nil : "\(declined.count) declined",
            postponedRemovals.isEmpty ? nil : "\(postponedRemovals.count) removal(s) postponed",
        ].compactMap(\.self)
        return parts.isEmpty ? "Already up to date" : parts.joined(separator: ", ")
    }

    /// The summary plus the first failure, which usually says what to do (e.g. a checksum
    /// mismatch names plugins-lock.yml), for a toast that has room for one message.
    var summaryWithFirstError: String {
        guard let first = errors.first else {
            return summary
        }
        return "\(summary). \(first.source): \(first.message)"
    }
}

// MARK: - PluginsManager

/// Orchestrates plugins.yml + plugins-lock.yml + registry.json. Mirrors npm/pnpm semantics:
/// plugins.yml is the user intent, plugins-lock.yml is the resolved snapshot, registry.json
/// is the runtime state (enabled / installedAt / isLocal).
@MainActor
@Observable
final class PluginsManager {
    static let shared = PluginsManager()

    let manifestStore: PluginsManifestStore
    let pluginStore: PluginStore
    let installer: GitHubPluginInstaller
    /// Asks the user before a newly downloaded plugin version is placed on disk.
    let confirmer: any PluginInstallConfirming

    /// True when plugins.yml has been edited externally since the last successful sync.
    private(set) var isDirty: Bool = false

    /// In-flight sync tasks by mode (frozen or not) — used to coalesce concurrent sync() callers
    /// that asked for the same mode.
    private var inFlightSyncs: [Bool: Task<PluginsSyncResult, any Error>] = [:]

    /// Tail of the serialized mutation chain (add / remove). New mutators await this so
    /// concurrent CLI installs / uninstalls cannot interleave their manifest+lock writes.
    /// `Result<Void, Never>` so a failed predecessor never propagates and blocks the queue.
    private var mutationTail: Task<Void, Never>?

    private init() {
        manifestStore = .shared
        pluginStore = .shared
        installer = .shared
        confirmer = AlertPluginInstallConfirmer()
    }

    /// Testable initializer accepting DI for manifest store, plugin store, installer, and confirmer.
    init(
        manifestStore: PluginsManifestStore,
        pluginStore: PluginStore,
        installer: GitHubPluginInstaller,
        confirmer: any PluginInstallConfirming
    ) {
        self.manifestStore = manifestStore
        self.pluginStore = pluginStore
        self.installer = installer
        self.confirmer = confirmer
    }

    // MARK: - Bootstrap

    /// Called once from `AppDelegate` after `ConfigLoader.bootstrap()` and before
    /// `DylibPluginLoader.loadAll(into:)`. Loads files, performs first-run migration,
    /// and starts FS watching.
    func bootstrap() {
        manifestStore.load()
        do {
            try manifestStore.ensureReadable()
        } catch {
            // Deferred to the next main-actor turn: bootstrap runs before the bar window that
            // anchors the toast tray exists, and a toast posted now would never appear.
            Task { @MainActor in
                ToastManager.shared.post(ToastRequest(
                    title: "Plugin changes paused",
                    message: "The file was left unchanged. " + error.localizedDescription,
                    icon: "exclamationmark.triangle",
                    level: .error,
                    duration: 12
                ))
            }
        }
        do {
            if try migrateIfNeeded() {
                ToastManager.shared.post(ToastRequest(
                    title: "plugins.yml created",
                    message: "Generated from existing plugin registry. Run sync to record checksums.",
                    icon: "doc.text",
                    level: .info,
                    duration: 5
                ))
            }
        } catch {
            logger.error("Plugin manifest migration failed: \(error.localizedDescription)")
        }
        manifestStore.onExternalEdit = { [weak self] in
            self?.handleExternalEdit()
        }
        manifestStore.startWatching()
    }

    func teardown() {
        manifestStore.stopWatching()
    }

    // MARK: - Migration

    /// On first run with an existing `registry.json` and no `plugins.yml`, generate
    /// `plugins.yml` and `plugins-lock.yml` from the GitHub-installed plugins in the registry.
    /// Local (`isLocal == true`) plugins are intentionally excluded. An existing plugins-lock.yml
    /// is never replaced: its entries (and their checksum pins) are kept, and only plugins it does
    /// not list yet are added. Nothing is written while it cannot be read.
    /// - Returns: True when a new manifest (and lock) was written.
    @discardableResult
    func migrateIfNeeded() throws -> Bool {
        if manifestStore.manifestExists {
            return false
        }
        // The registry lives in the plugins folder: while others can write to it (or could until
        // just now), what it lists is not trusted enough to declare in plugins.yml.
        try installer.checkPluginsDirectoryIfPresent()
        // PluginStore is loaded lazily by DylibPluginLoader; load it now so migration sees current state.
        do {
            try pluginStore.load()
        } catch {
            logger.warning("Could not load plugin registry for migration: \(error.localizedDescription)")
        }
        let githubPlugins = pluginStore.plugins.filter { !$0.isLocal && $0.githubURL != nil }
        guard !githubPlugins.isEmpty else {
            return false
        }
        try manifestStore.ensureReadable()

        var manifestEntries: [PluginsManifestEntry] = []
        var lock = manifestStore.currentLock
        for record in githubPlugins {
            guard let source = PluginsManifestEntry.source(fromGitHubURL: record.githubURL) else {
                continue
            }
            let normalizedVersion = GitHubPluginInstaller.normalizeVersion(record.version)
            manifestEntries.append(PluginsManifestEntry(source: source, version: normalizedVersion))
            guard lock.entry(forSource: source) == nil else {
                continue
            }
            // assetURL/zipSHA256 are unknown at migration time — the next non-frozen sync fills them in.
            lock.plugins.append(PluginsLockEntry(
                source: source,
                resolvedVersion: normalizedVersion,
                pluginID: record.id,
                bundleName: record.bundleName,
                assetURL: nil,
                zipSHA256: nil,
                resolvedAt: record.installedAt
            ))
        }

        if lock != manifestStore.currentLock || !manifestStore.lockExists {
            try manifestStore.saveLock(lock)
        }
        try manifestStore.saveManifest(PluginsManifest(plugins: manifestEntries))
        logger.info("Migrated \(githubPlugins.count) plugin(s) to plugins.yml + plugins-lock.yml")
        return true
    }

    // MARK: - Sync

    /// Reconcile installed plugins with `plugins.yml`. Installs missing plugins, updates
    /// outdated ones, removes plugins that are no longer declared, and refreshes the lockfile.
    /// Concurrent callers share a single in-flight sync to avoid duplicate downloads.
    /// - Parameter frozen: When true, resolves only from `plugins-lock.yml` and never contacts GitHub.
    func sync(frozen: Bool = false) async throws -> PluginsSyncResult {
        // Coalesce concurrent sync callers that asked for the same mode (they want the same
        // result, no point doing the work twice). A frozen sync never joins an ordinary one,
        // which contacts GitHub and may install new versions, nor the other way round: the other
        // mode queues behind it. Every sync also queues behind any in-flight add/remove via the
        // shared mutation chain so a sync mid-install doesn't clobber the lockfile from a stale
        // snapshot.
        if let existing = inFlightSyncs[frozen] {
            return try await existing.value
        }
        let task = Task<PluginsSyncResult, any Error> { @MainActor [weak self] () throws -> PluginsSyncResult in
            guard let self else {
                return PluginsSyncResult()
            }
            defer { self.inFlightSyncs[frozen] = nil }
            return try await self.serializeMutation { [self] in
                try await runSync(frozen: frozen)
            }
        }
        inFlightSyncs[frozen] = task
        return try await task.value
    }

    private func runSync(frozen: Bool) async throws -> PluginsSyncResult {
        let manifest = manifestStore.currentManifest
        let lock = manifestStore.currentLock
        try PluginUpdateBackups.shared.checkMutationsAllowed(in: installer.pluginsDirectory)
        try checkManifestDeclared()
        try Self.checkSources(manifest: manifest, lock: lock)

        var result = PluginsSyncResult()
        var placed: [EntryOutcome] = []
        do {
            let newLockEntries = try await applyEntries(
                manifest: manifest, lock: lock, frozen: frozen, result: &result, placed: &placed
            )
            let keptEntries = try uninstallDrift(manifest: manifest, lock: lock, result: &result)
            // Rewrite the lock only when it changed: a sync that skipped or declined everything
            // leaves the file (or its absence) as it was.
            let newLock = PluginsLock(plugins: newLockEntries + keptEntries)
            if newLock != lock {
                try manifestStore.saveLock(newLock)
            }
            try commitPlacements(placed)
        } catch {
            // The new versions are not recorded: put back what they replaced (frozen or not).
            undoPlacements(placed)
            throw error
        }
        isDirty = false
        return result
    }

    /// Apply each plugins.yml entry; returns the lock entries to write. `placed` collects the
    /// installs and updates, for `undoPlacements` if the sync cannot be recorded.
    private func applyEntries(
        manifest: PluginsManifest,
        lock: PluginsLock,
        frozen: Bool,
        result: inout PluginsSyncResult,
        placed: inout [EntryOutcome]
    ) async throws -> [PluginsLockEntry] {
        var newLockEntries: [PluginsLockEntry] = []
        for entry in manifest.plugins {
            do {
                let outcome = try await applyEntry(entry, lock: lock, frozen: frozen)
                newLockEntries.append(outcome.lockEntry)
                switch outcome.action {
                case .skipped:
                    result.skipped.append(outcome.lockEntry.pluginID)
                case .installed:
                    result.installed.append(outcome.lockEntry.pluginID)
                    placed.append(outcome)
                case .updated:
                    result.updated.append(outcome.lockEntry.pluginID)
                    placed.append(outcome)
                }
            } catch {
                // The user edited plugins.yml or plugins-lock.yml meanwhile: stop before anything
                // else changes, and leave the lock as they wrote it.
                if case PluginsManifestError.changedDuringOperation = error {
                    throw error
                }
                if case PluginsManagerError.installDeclined = error {
                    result.declined.append(entry.source)
                } else {
                    logger.error("Sync failed for \(entry.source): \(error.localizedDescription)")
                    result.errors.append((source: entry.source, message: error.localizedDescription))
                }
                // Preserve the previous lock entry if any, so partial failures don't lose state
                // (in particular its checksum, whatever case the source is written in).
                if let existing = lock.entry(forSource: entry.source) {
                    newLockEntries.append(existing)
                }
            }
        }
        return newLockEntries
    }

    // MARK: - GUI helpers

    /// Outcome of `add(source:version:)`. `action` lets callers skip a hot-reload when nothing
    /// on disk changed — without it, repeating `sbar plugins install foo` would tear down + rebuild
    /// the live widgets at the same version, losing per-widget runtime state.
    struct AddResult {
        enum Action { case installed, updated, skipped }
        let record: InstalledPluginRecord
        let action: Action
    }

    /// Append (or update) an entry in plugins.yml and immediately install the plugin.
    /// Installs first and only persists the manifest if the install succeeds, so a failed
    /// network request never leaves a poisoned entry in plugins.yml.
    /// - Parameter replacingLocal: Id of the local plugin the user asked to replace with this
    ///   source's version (the Update button in Preferences). Nil everywhere else: then an install
    ///   that would replace a local plugin is refused.
    @discardableResult
    func add(source: String, version: String, replacingLocal: String? = nil) async throws -> AddResult {
        try await serializeMutation { [self] in
            try await unsafeAdd(source: source, version: version, replacingLocal: replacingLocal)
        }
    }

    private func unsafeAdd(source: String, version: String, replacingLocal: String?) async throws -> AddResult {
        try PluginUpdateBackups.shared.checkMutationsAllowed(in: installer.pluginsDirectory)
        try checkManifestDeclared()
        let entry = PluginsManifestEntry(source: source, version: version)
        guard entry.parseGitHubSource() != nil else {
            throw PluginsManifestError.invalidSource(source)
        }

        try Self.checkSources(manifest: manifestStore.currentManifest, lock: manifestStore.currentLock)
        let replacement = replacingLocal.map { pluginID in
            LocalPluginReplacement(
                pluginID: pluginID,
                previousManifestEntry: manifestStore.currentManifest.plugins.first { $0.sourceKey == entry.sourceKey },
                newManifestEntry: entry
            )
        }
        // Install first so a failure does not pollute plugins.yml.
        let outcome = try await applyEntry(
            entry, lock: manifestStore.currentLock, frozen: false, replacingLocal: replacement
        )
        do {
            try record(outcome, for: entry)
            if outcome.action != .skipped {
                try commitPlacements([outcome])
            }
        } catch {
            if outcome.action != .skipped {
                undoPlacements([outcome])
            }
            throw error
        }
        let action: AddResult.Action = switch outcome.action {
        case .installed: .installed
        case .updated: .updated
        case .skipped: .skipped
        }
        return AddResult(record: outcome.record, action: action)
    }

    /// Write an added plugin's resolved version to plugins-lock.yml, then its entry to plugins.yml.
    /// The lock goes first: if it cannot be written, neither file changed.
    private func record(_ outcome: EntryOutcome, for entry: PluginsManifestEntry) throws {
        // GitHub repo names are case-insensitive — match the existing manifest/lock entry
        // case-insensitively so re-installing with a different casing updates rather than
        // duplicating, matching the drift-comparison convention used in runSync().
        let target = entry.sourceKey

        var updatedLock = manifestStore.currentLock
        if let index = updatedLock.plugins.firstIndex(where: { $0.sourceKey == target }) {
            updatedLock.plugins[index] = outcome.lockEntry
        } else {
            updatedLock.plugins.append(outcome.lockEntry)
        }
        try manifestStore.saveLock(updatedLock)

        // Update the existing entry if present, otherwise append.
        var manifest = manifestStore.currentManifest
        if let index = manifest.plugins.firstIndex(where: { $0.sourceKey == target }) {
            manifest.plugins[index] = entry
        } else {
            manifest.plugins.append(entry)
        }
        try manifestStore.saveManifest(manifest)
    }

    /// Remove a plugin by its plugins.yml source ("github:owner/repo"). Resolves to a pluginID
    /// via the lockfile (preferred) or the installed registry, then delegates to `remove(pluginID:)`.
    /// Matching is case-insensitive because GitHub repository names are case-insensitive — this
    /// mirrors the drift-detection logic in `runSync()`.
    /// When neither pluginStore nor any other ground-truth source has a record but the lockfile
    /// does (e.g., the plugin failed to load at boot), the manifest+lock entries are removed
    /// directly so the user can recover via CLI without hand-editing plugins.yml.
    /// `async` so it can wait for an in-flight `add()` to finish before mutating the manifest.
    func remove(source: String) async throws {
        try await serializeMutation { [self] in
            try unsafeRemove(source: source)
        }
    }

    private func unsafeRemove(source: String) throws {
        try PluginUpdateBackups.shared.checkMutationsAllowed(in: installer.pluginsDirectory)
        try checkManifestDeclared()
        try Self.checkSources(manifest: manifestStore.currentManifest, lock: manifestStore.currentLock)
        let target = PluginsManifestEntry.sourceKey(source)
        let matches = pluginStore.plugins.filter {
            PluginsManifestEntry.source(fromGitHubURL: $0.githubURL).map(PluginsManifestEntry.sourceKey) == target
        }
        // A local plugin's source is only the homepage its manifest names, so the plugin installed
        // from the repository comes first.
        if let record = matches.first(where: { !$0.isLocal }) ?? matches.first {
            try unsafeRemove(pluginID: record.id)
            return
        }
        if manifestStore.currentLock.plugins.contains(where: { $0.sourceKey == target }) {
            // Orphan lock entry (no matching registry record). Clear manifest+lock without
            // calling installer.uninstall — there's nothing on disk to remove.
            var manifest = manifestStore.currentManifest
            manifest.plugins.removeAll { $0.sourceKey == target }
            try manifestStore.saveManifest(manifest)
            var lock = manifestStore.currentLock
            lock.plugins.removeAll { $0.sourceKey == target }
            try manifestStore.saveLock(lock)
            return
        }
        throw PluginsManagerError.unknownSource(source)
    }

    /// Remove a plugin: delete the bundle from disk, then drop the entry from manifest + lock + registry.
    /// Bundle removal runs first so a permission error leaves the runtime state recoverable.
    /// Local plugins (`isLocal == true`) are not managed by plugins.yml: their bundle goes to the Trash,
    /// their registry record is dropped, and plugins.yml and plugins-lock.yml are left as they are.
    /// `async` so it can wait for an in-flight `add()` to finish before mutating the manifest.
    func remove(pluginID: String) async throws {
        try await serializeMutation { [self] in
            try unsafeRemove(pluginID: pluginID)
        }
    }

    private func unsafeRemove(pluginID: String) throws {
        try PluginUpdateBackups.shared.checkMutationsAllowed(in: installer.pluginsDirectory)
        guard var record = pluginStore.record(forID: pluginID) else {
            throw PluginsManagerError.unknownPlugin(pluginID)
        }
        if let local = try undoLocalReplacement(of: record) {
            record = local
        }
        if record.isLocal {
            try installer.uninstall(pluginID: pluginID)
            DylibPluginLoader.shared.markForRemoval(pluginID: pluginID, from: WidgetRegistry.shared)
            return
        }
        try checkManifestDeclared()
        try Self.checkSources(manifest: manifestStore.currentManifest, lock: manifestStore.currentLock)
        guard let source = PluginsManifestEntry.source(fromGitHubURL: record.githubURL) else {
            throw PluginsManagerError.unknownPlugin(pluginID)
        }

        // Delete bundle + registry record first (this can throw).
        try manifestStore.ensureUnchanged()
        try installer.uninstall(pluginID: pluginID)
        // Only then tear down the live widgets and update the manifest/lock files.
        DylibPluginLoader.shared.markForRemoval(pluginID: pluginID, from: WidgetRegistry.shared)

        // Case-insensitive match: plugins.yml may have been hand-edited with a different
        // casing than the registry's githubURL. Without this, the bundle is gone but the
        // manifest entry survives, and next sync re-installs the plugin.
        let target = PluginsManifestEntry.sourceKey(source)
        var manifest = manifestStore.currentManifest
        manifest.plugins.removeAll { $0.sourceKey == target }
        try manifestStore.saveManifest(manifest)

        var lock = manifestStore.currentLock
        lock.plugins.removeAll { $0.sourceKey == target }
        try manifestStore.saveLock(lock)
    }

    /// plugins.yml decides what a sync removes. A missing or blank file (deleted by a dotfiles
    /// tool, truncated by an editor) is not "no plugins" while plugins are installed from it or
    /// pinned in plugins-lock.yml: a sync would uninstall them all, and an install or removal
    /// would write a plugins.yml that leaves them out. Removing every plugin takes an explicit
    /// `plugins: []`.
    private func checkManifestDeclared() throws {
        guard !manifestStore.manifestDeclared,
              pluginStore.plugins.contains(where: { !$0.isLocal }) || !manifestStore.currentLock.plugins.isEmpty
        else {
            return
        }
        throw PluginsManagerError.manifestNotDeclared
    }

    // MARK: - Mutation serialization

    /// Run `work` after any prior add/remove/sync finishes. Prevents races where one mutator
    /// yields on a GitHub download while a sibling mutator writes the manifest/lock from a stale
    /// snapshot. The await chain is placed *inside* the new task body — not in the caller — so
    /// two callers queued behind the same predecessor still serialize against each other when
    /// the predecessor completes. Every mutation starts by reading plugins.yml and plugins-lock.yml
    /// from disk again and is refused while either is unreadable: an empty stand-in manifest would
    /// make a sync uninstall everything, an empty stand-in lock would drop the checksum pins, and
    /// a write would replace the user's file. A file that changes on disk while the mutation runs
    /// stops it before its next install, removal or write (`ensureUnchanged()`).
    /// `readsFiles`: false for work that changes no file the mutation baseline covers (loading,
    /// turning a plugin on or off), which must still wait for a sync or install in progress.
    private func serializeMutation<T: Sendable>(
        readsFiles: Bool = true,
        _ work: @MainActor @escaping () async throws -> T
    ) async throws -> T {
        let previous = mutationTail
        let task = Task<T, any Error> { @MainActor [manifestStore] in
            _ = await previous?.value
            guard readsFiles else {
                return try await work()
            }
            try manifestStore.beginMutation()
            defer { manifestStore.endMutation() }
            return try await work()
        }
        // The tail erases the result type and ignores errors so a failed predecessor
        // never blocks the queue.
        mutationTail = Task<Void, Never> { _ = try? await task.value }
        return try await task.value
    }

    // MARK: - Private

    /// Outcome of applying a single manifest entry during sync.
    private struct EntryOutcome {
        enum Action { case skipped, installed, updated }
        let lockEntry: PluginsLockEntry
        let record: InstalledPluginRecord
        let action: Action
    }

    /// Resolve a single manifest entry, installing or skipping as needed.
    private func applyEntry(
        _ entry: PluginsManifestEntry,
        lock: PluginsLock,
        frozen: Bool,
        replacingLocal: LocalPluginReplacement? = nil
    ) async throws -> EntryOutcome {
        guard let repository = entry.parseGitHubSource() else {
            throw PluginsManifestError.invalidSource(entry.source)
        }
        // GitHub names are case-insensitive: re-typing the source with different casing must
        // find the same entry, or its checksum would be skipped and then dropped.
        let existingLock = lock.entry(forSource: entry.source)

        if frozen {
            return try await applyFromLock(entry: entry, existingLock: existingLock, repository: repository)
        }

        // Decide the target version.
        let targetVersion: String = if entry.isLatest {
            try await installer.latestTagName(owner: repository.owner, repo: repository.repo)
        } else {
            GitHubPluginInstaller.normalizeVersion(entry.version)
        }

        // Skip when registry + lock already match the resolved version.
        if let existingLock,
           let record = upToDateRecord(for: existingLock, targetVersion: targetVersion)
        {
            return EntryOutcome(lockEntry: existingLock, record: record, action: .skipped)
        }

        let installVersion: String? = entry.isLatest ? nil : entry.version
        let install = try await installer.install(
            from: repository,
            version: installVersion,
            verifyZip: { [manifestStore] version, zipSHA256 in
                // The download is the long wait: an edit made meanwhile stops the install here.
                try manifestStore.ensureUnchanged()
                try Self.verifyLockedZip(version: version, zipSHA256: zipSHA256, against: existingLock)
            },
            confirm: { [self] candidate in
                try await checkBeforeInstall(candidate, lockEntry: existingLock)
            },
            lock: PluginLockContext(store: manifestStore, source: entry.source, previousEntry: existingLock),
            replacingLocal: replacingLocal
        )

        // The entry the installer recorded as the intended new state, so undoing it can tell it
        // from a later edit.
        let lockEntry = install.lockEntry ?? PluginsLockEntry(
            source: entry.source,
            resolvedVersion: install.record.version,
            pluginID: install.record.id,
            bundleName: install.record.bundleName,
            assetURL: install.assetURL,
            zipSHA256: install.zipSHA256,
            resolvedAt: Date()
        )
        // From what was placed, not from the lock: a lock entry without an installed bundle is a
        // first install, and an installed bundle without a lock entry is an update.
        let action: EntryOutcome.Action = install.replacedExisting ? .updated : .installed
        return EntryOutcome(lockEntry: lockEntry, record: install.record, action: action)
    }

    /// Trust on first use: once plugins-lock.yml records a zip SHA-256 for a version, every later
    /// download of that version must hash the same. A different hash means the release asset was
    /// replaced after it was first installed. A version the lock has not seen yet (a new plugin,
    /// an update, or an entry migrated without a checksum) passes, and its hash gets recorded.
    /// The hash is the one computed over the downloaded zip, never the manifest's own `sha256`.
    /// The installer runs this right after the download, before the zip is extracted.
    static func verifyLockedZip(version: String, zipSHA256: String, against lockEntry: PluginsLockEntry?) throws {
        guard let lockEntry,
              let lockedSHA = lockEntry.zipSHA256,
              GitHubPluginInstaller.normalizeVersion(lockEntry.resolvedVersion) == version
        else {
            return
        }
        guard lockedSHA.lowercased() == zipSHA256 else {
            throw PluginsManagerError.lockedZipChanged(version: version, expected: lockedSHA, actual: zipSHA256)
        }
    }

    /// Return the registry record matching a lock entry when the installed copy is already at the
    /// target version and the lock has the asset/SHA needed for future frozen-mode restores.
    private func upToDateRecord(
        for lockEntry: PluginsLockEntry,
        targetVersion: String
    ) -> InstalledPluginRecord? {
        guard lockEntry.resolvedVersion == targetVersion,
              lockEntry.assetURL != nil,
              lockEntry.zipSHA256 != nil
        else {
            return nil
        }
        return installedRecord(matching: lockEntry, version: targetVersion)
    }

    /// The registry record for a lock entry when what is installed really is that entry: the
    /// record has the version and comes from the same source, and its bundle is in place and
    /// loadable. Otherwise nil, so the plugin is installed again (and checked against the pin):
    /// a deleted bundle, or a record of the same id and version from another source, must not
    /// pass as up to date.
    private func installedRecord(matching lockEntry: PluginsLockEntry, version: String) -> InstalledPluginRecord? {
        // A local plugin (`make dev`) never stands in for a managed one, even with the same
        // homepage, id and version.
        guard let record = pluginStore.record(forID: lockEntry.pluginID),
              !record.isLocal,
              GitHubPluginInstaller.normalizeVersion(record.version) == version,
              let recordSource = PluginsManifestEntry.source(fromGitHubURL: record.githubURL),
              PluginsManifestEntry.sourceKey(recordSource) == lockEntry.sourceKey,
              installer.installedBundleIsIntact(bundleName: record.bundleName, pluginID: record.id)
        else {
            return nil
        }
        return record
    }

    /// Run before a sync, install or removal changes anything. Every source declared in
    /// plugins.yml must parse: a sync removes installed plugins that are not declared, so a
    /// mistyped declaration would uninstall its plugin. A plugins-lock.yml source must parse too,
    /// or its pin could not be matched to its declaration. Sources are compared as `sourceKey`, so
    /// two entries that name one repository (in another case, or with `.git`) would share one
    /// pin; refuse to guess which one is meant.
    static func checkSources(manifest: PluginsManifest, lock: PluginsLock) throws {
        if let malformed = manifest.plugins.first(where: { $0.parseGitHubSource() == nil }) {
            throw PluginsManifestError.invalidSource(malformed.source)
        }
        if let malformed = lock.plugins.first(where: { GitHubRepository(source: $0.source) == nil }) {
            throw PluginsManifestError.invalidSource(malformed.source)
        }
        if let duplicate = firstDuplicate(manifest.plugins.map(\.source)) {
            throw PluginsManagerError.duplicateSource(duplicate, file: "plugins.yml")
        }
        if let duplicate = firstDuplicate(lock.plugins.map(\.source)) {
            throw PluginsManagerError.duplicateSource(duplicate, file: "plugins-lock.yml")
        }
    }

    private static func firstDuplicate(_ sources: [String]) -> String? {
        var seen: Set<String> = []
        return sources.first { !seen.insert(PluginsManifestEntry.sourceKey($0)).inserted }
    }

    /// Frozen-mode application: resolve strictly from the lockfile and verify the SHA-256.
    private func applyFromLock(
        entry: PluginsManifestEntry,
        existingLock: PluginsLockEntry?,
        repository: GitHubRepository
    ) async throws -> EntryOutcome {
        guard let lockEntry = existingLock else {
            throw PluginsManagerError.frozenMissingLockEntry(entry.source)
        }
        guard let assetURL = lockEntry.assetURL, let expectedSHA = lockEntry.zipSHA256 else {
            throw PluginsManagerError.frozenIncompleteLockEntry(entry.source)
        }

        if let record = installedRecord(matching: lockEntry, version: lockEntry.resolvedVersion) {
            return EntryOutcome(lockEntry: lockEntry, record: record, action: .skipped)
        }

        let install = try await installer.installFromLock(
            repository: repository,
            assetURL: assetURL,
            expectedSHA256: expectedSHA,
            resolvedVersion: GitHubPluginInstaller.normalizeVersion(lockEntry.resolvedVersion),
            pluginID: lockEntry.pluginID,
            beforeExtracting: manifestStore.ensureUnchanged,
            confirm: { [self] candidate in
                try await checkBeforeInstall(candidate, lockEntry: lockEntry)
            },
            lock: PluginLockContext(
                store: manifestStore, source: entry.source, previousEntry: lockEntry, newEntry: lockEntry
            )
        )
        let action: EntryOutcome.Action = install.replacedExisting ? .updated : .installed
        return EntryOutcome(lockEntry: lockEntry, record: install.record, action: action)
    }

    // MARK: - External edit handling

    private func handleExternalEdit() {
        do {
            try manifestStore.reload()
            isDirty = true
            ToastManager.shared.post(ToastRequest(
                title: "plugins.yml changed",
                message: "Run 'Sync Plugins' to apply",
                icon: "doc.badge.gearshape",
                level: .info,
                duration: 6
            ))
        } catch {
            // Don't update isDirty — the old in-memory manifest is still valid; surface the parse error.
            logger.error("Failed to reload plugins.yml: \(error.localizedDescription)")
            ToastManager.shared.post(ToastRequest(
                title: "plugins.yml has a parse error",
                message: error.localizedDescription,
                icon: "exclamationmark.triangle",
                level: .warning,
                duration: 8
            ))
        }
    }
}

// MARK: - Manifest DTOs (for IPC)

extension PluginsManager {
    /// Snapshot suitable for the `pluginsList` IPC response.
    func manifestEntryDTOs() -> [PluginManifestEntryDTO] {
        let manifest = manifestStore.currentManifest
        let lock = manifestStore.currentLock
        return manifest.plugins.map { entry in
            let lockEntry = lock.entry(forSource: entry.source)
            return PluginManifestEntryDTO(
                source: entry.source,
                declaredVersion: entry.version,
                resolvedVersion: lockEntry?.resolvedVersion,
                zipSHA256: lockEntry?.zipSHA256,
                pluginID: lockEntry?.pluginID,
                restartRequired: lockEntry.map { isWaitingForRestart(pluginID: $0.pluginID) } ?? false
            )
        }
    }
}

// MARK: - Install checks

extension PluginsManager {
    /// Runs after a plugin is downloaded and validated and before it is placed on disk: the lock's
    /// checksum first, then the user's approval unless the lock already vouches for this exact zip.
    /// The dialog can stay open for a long time, so the files are checked again after it.
    func checkBeforeInstall(_ candidate: InstallCandidate, lockEntry: PluginsLockEntry?) async throws {
        try Self.verifyLockedZip(version: candidate.version, zipSHA256: candidate.zipSHA256, against: lockEntry)
        let installed = pluginStore.record(forID: candidate.pluginID)
        // The installer refuses to replace a local plugin before this runs, unless the user asked
        // for it. The local copy cannot be downloaded again, so that always asks.
        let replacedLocal = installed?.isLocal == true ? installed : nil
        if replacedLocal != nil || PluginInstallConfirmation.isRequired(
            for: candidate, lockEntry: lockEntry, installedVersion: installed?.version
        ) {
            let request = PluginInstallConfirmation(
                candidate: candidate, lockEntry: lockEntry, installedVersion: installed?.version,
                replacedLocalBundle: replacedLocal.map { "\($0.bundleName).statusplugin" }
            )
            guard await confirmer.confirm(request) else {
                logger.info("User declined installing \(candidate.pluginID) \(candidate.version)")
                throw PluginsManagerError.installDeclined(candidate.pluginID)
            }
        }
        // Every path, with or without a dialog: an edit made while the download was unpacked (or
        // the dialog was open) stops the install before anything is placed.
        try manifestStore.ensureUnchanged()
    }
}

// MARK: - Loading

extension PluginsManager {
    /// Load (or reload) a plugin that was just installed or updated, unless it is turned off. Runs
    /// in the mutation queue, after the install recorded its metadata, so its update is kept when
    /// it loads and undone when it does not, and never while another sync or install is placing
    /// files.
    func activate(_ record: InstalledPluginRecord) async -> PluginActivation {
        do {
            return try await serializeMutation(readsFiles: false) { [self] in
                activateNow(pluginID: record.id)
            }
        } catch {
            return .failed(error)
        }
    }

    /// Turn a plugin on or off, in the mutation queue. Turning it on loads it unless it is already
    /// running, and settles an update that was placed while it was off: when the update does not
    /// load and is undone, the version put back is loaded instead, since the user asked for the
    /// plugin to run. The result says how that went; nil when nothing was loaded.
    func setEnabled(_ enabled: Bool, pluginID: String) async throws -> PluginActivation? {
        try await serializeMutation(readsFiles: false) { [self] in
            pluginStore.setEnabled(enabled, for: pluginID)
            guard enabled, !DylibPluginLoader.shared.isLoaded(pluginID) else {
                return nil
            }
            let activation = activateNow(pluginID: pluginID)
            if case let .rolledBack(error, previousRunning: false) = activation,
               case .loaded = activateNow(pluginID: pluginID)
            {
                return .rolledBack(error, previousRunning: true)
            }
            return activation
        }
    }

    /// Whether the installed version of a plugin only loads after a restart; false when it is not
    /// installed.
    func isWaitingForRestart(pluginID: String) -> Bool {
        guard let record = pluginStore.record(forID: pluginID) else {
            return false
        }
        return DylibPluginLoader.shared.isWaitingForRestart(
            pluginID: record.id, bundleURL: installer.bundleURL(forBundleName: record.bundleName),
            enabled: record.enabled, store: pluginStore
        )
    }

    private func activateNow(pluginID: String) -> PluginActivation {
        guard let current = pluginStore.record(forID: pluginID) else {
            return .failed(PluginsManagerError.unknownPlugin(pluginID))
        }
        return DylibPluginLoader.shared.activate(
            pluginID: current.id, bundleURL: installer.bundleURL(forBundleName: current.bundleName),
            enabled: current.enabled, into: .shared, store: pluginStore
        )
    }
}

// MARK: - Drift and undo

extension PluginsManager {
    /// Drift: registry has non-local plugins that are not declared in plugins.yml → uninstall.
    /// GitHub repository names are case-insensitive, so normalize for comparison.
    /// A declined or failed entry may be the replacement for an undeclared plugin (the source was
    /// edited to point at a new repository): then the old plugins stay, and their lock entries are
    /// returned to be kept, until a sync goes through, so declining leaves the installation as it
    /// was.
    private func uninstallDrift(
        manifest: PluginsManifest,
        lock: PluginsLock,
        result: inout PluginsSyncResult
    ) throws -> [PluginsLockEntry] {
        let declaredSources = Set(manifest.plugins.map(\.sourceKey))
        let postponeRemovals = !result.declined.isEmpty || !result.errors.isEmpty
        // A plugin this sync installed or updated is never removed here, whatever its record says.
        let placed = Set(result.installed + result.updated)
        for record in pluginStore.plugins where !record.isLocal && !placed.contains(record.id) {
            guard let source = PluginsManifestEntry.source(fromGitHubURL: record.githubURL),
                  !declaredSources.contains(PluginsManifestEntry.sourceKey(source))
            else {
                continue
            }
            if postponeRemovals {
                result.postponedRemovals.append(record.id)
                continue
            }
            try manifestStore.ensureUnchanged()
            do {
                // The local plugin a pending update replaced is not a sync's to remove.
                guard try undoLocalReplacement(of: record) == nil else {
                    continue
                }
                try installer.uninstall(pluginID: record.id)
                DylibPluginLoader.shared.markForRemoval(pluginID: record.id, from: WidgetRegistry.shared)
                result.uninstalled.append(record.id)
            } catch {
                logger.error("Failed to uninstall drift plugin \(record.id): \(error.localizedDescription)")
                result.errors.append((source: source, message: error.localizedDescription))
            }
        }
        return postponeRemovals ? lock.plugins.filter { !declaredSources.contains($0.sourceKey) } : []
    }

    /// When `record` replaced a local plugin and has not loaded yet (it is turned off), its backup is
    /// the only copy of the local plugin. Removing `record` would delete that too, so put the local
    /// plugin back first. Returns its record, or nil when there is nothing to undo.
    private func undoLocalReplacement(of record: InstalledPluginRecord) throws -> InstalledPluginRecord? {
        let bundleURL = installer.bundleURL(forBundleName: record.bundleName)
        guard PluginUpdateBackups.shared.replacesLocalPlugin(at: bundleURL) else {
            return nil
        }
        if case let .failed(_, error) = PluginUpdateBackups.shared.rollBack(bundleURL) {
            throw error
        }
        return pluginStore.record(forID: record.id)
    }

    /// The new versions are recorded in the registry and plugins-lock.yml (and plugins.yml for an
    /// install): mark their updates committed, so loading them keeps them. Until this is on disk,
    /// a restart undoes them.
    private func commitPlacements(_ outcomes: [EntryOutcome]) throws {
        for outcome in outcomes {
            try PluginUpdateBackups.shared.markMetadataCommitted(
                installer.bundleURL(forBundleName: outcome.record.bundleName)
            )
        }
    }

    /// Installs and updates whose new version could not be recorded in plugins.yml or
    /// plugins-lock.yml are undone from what `PluginUpdateBackups` recorded: an update gets its
    /// previous bundle, registry record and lock entry back, a first install is removed. No plugin
    /// is left running code the lock does not vouch for, and no recorded checksum is lost.
    private func undoPlacements(_ outcomes: [EntryOutcome]) {
        for outcome in outcomes {
            let bundleURL = installer.bundleURL(forBundleName: outcome.record.bundleName)
            switch PluginUpdateBackups.shared.rollBack(bundleURL) {
            case .noBackup,
                 .restored:
                break
            case let .failed(pluginID, error):
                logger.error("Could not undo the update of \(pluginID): \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - PluginsManagerError

enum PluginsManagerError: Error, LocalizedError {
    case unknownPlugin(String)
    case unknownSource(String)
    case frozenMissingLockEntry(String)
    case frozenIncompleteLockEntry(String)
    case lockedZipChanged(version: String, expected: String, actual: String)
    case duplicateSource(String, file: String)
    case manifestNotDeclared
    case installDeclined(String)

    var errorDescription: String? {
        switch self {
        case let .unknownPlugin(id):
            "Unknown plugin: \(id)"
        case let .unknownSource(source):
            "No installed plugin matches source \(source)"
        case let .frozenMissingLockEntry(source):
            "frozen sync: no lockfile entry for \(source) — run a regular sync first"
        case let .frozenIncompleteLockEntry(source):
            "frozen sync: lockfile entry for \(source) is missing asset URL or checksum — run a regular sync first"
        case let .lockedZipChanged(version, expected, actual):
            "The download of version \(version) does not match the SHA-256 in plugins-lock.yml"
                + " (expected \(expected), got \(actual)). The release asset may have been replaced,"
                + " so the plugin was not installed. If you trust the new file, remove the plugin's entry"
                + " from plugins-lock.yml and sync again."
        case .manifestNotDeclared:
            "plugins.yml is missing or empty, but plugins are installed from it or recorded in plugins-lock.yml,"
                + " so nothing was synced, installed or removed. Restore plugins.yml, or write `plugins: []` in it"
                + " to remove every plugin it installed."
        case let .duplicateSource(source, file):
            "\(file) lists \(source) more than once (names are compared without case). Keep one entry and sync again."
        case let .installDeclined(id):
            "Installing \(id) was cancelled"
        }
    }
}
