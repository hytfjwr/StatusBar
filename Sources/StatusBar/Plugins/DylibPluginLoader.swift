import Foundation
import OSLog
import StatusBarKit
import Synchronization

private let logger = Logger(subsystem: "com.statusbar", category: "DylibPluginLoader")

// MARK: - PluginCompatibilityError

enum PluginCompatibilityError: Error, LocalizedError, Equatable {
    /// The plugin's manifest.json `statusBarKitVersion` is not a plain MAJOR.MINOR[.PATCH] version.
    case unreadablePluginVersion(String)
    /// This app's own StatusBarKit version does not parse, so no plugin can be checked.
    case unreadableHostVersion(String)
    case incompatible(required: String, current: String)

    var errorDescription: String? {
        switch self {
        case let .unreadablePluginVersion(value):
            "The plugin's statusBarKitVersion \"\(value)\" is not a version this app can check"
                + " (expected MAJOR.MINOR.PATCH, without a suffix), so the plugin was not installed or loaded."
        case let .unreadableHostVersion(value):
            "This app's StatusBarKit version \"\(value)\" cannot be compared with plugins,"
                + " so no plugin is installed or loaded."
        case let .incompatible(required, current):
            "Incompatible StatusBarKit version: plugin requires \(required), app has \(current)"
        }
    }
}

// MARK: - PluginLoadError

enum PluginLoadError: Error, LocalizedError {
    case manifestNotFound(URL)
    case manifestDecodingFailed(URL, any Error)
    case dylibNotFound(URL)
    case dlopenFailed(String)
    case symbolNotFound(String)
    case pluginBoxCastFailed
    case pluginFactoryFailed
    case invalidManifestField(String, String)
    case duplicatePluginID(String)
    case unexpectedCode([String])
    case unsafeBundleEntry(String)
    case unreadableBundle(String)
    case bundleNotAFolder(String)
    case duplicateBundle(id: String, bundle: String, recordedBundle: String)
    /// The bundle, its manifest or its dylib belongs to another user or others can write to it.
    case unsafeOwnership(path: String)
    /// An install or update of the plugin is not settled (`PluginTransactionError`).
    case updateNotSettled(String)
    /// An official plugin whose code signature did not verify, under `PluginSignaturePolicy.reject`.
    case untrustedSignature(id: String, reason: String)
    /// The process still holds other code for this plugin, so what is on disk cannot be loaded.
    case restartRequired(String)

    var errorDescription: String? {
        func redact(_ url: URL) -> String {
            url.path.replacingOccurrences(
                of: FileManager.default.homeDirectoryForCurrentUser.path,
                with: "~"
            )
        }
        switch self {
        case let .manifestNotFound(url):
            return "manifest.json not found at \(redact(url))"
        case let .manifestDecodingFailed(url, error):
            return "Failed to decode manifest at \(redact(url)): \(error.localizedDescription)"
        case let .dylibNotFound(url):
            return "Plugin dylib not found at \(redact(url))"
        case let .dlopenFailed(message):
            return "dlopen failed: \(message)"
        case let .symbolNotFound(symbol):
            return "Entry symbol '\(symbol)' not found in plugin"
        case .pluginBoxCastFailed:
            return "Failed to cast plugin factory result to PluginBox"
        case .pluginFactoryFailed:
            return "Plugin factory returned nil"
        case let .invalidManifestField(field, _):
            return "Invalid manifest field '\(field)': contains disallowed characters"
        case let .duplicatePluginID(id):
            return "Duplicate plugin ID: '\(id)' is already loaded"
        case let .unexpectedCode(paths):
            return "Plugin bundle contains code other than \(PluginBundleChecks.dylibName): \(paths.joined(separator: ", "))"
        case let .unsafeBundleEntry(path):
            return "Plugin bundle contains a symbolic link or a special file: \(path)"
        case let .unreadableBundle(reason):
            return "Could not read the plugin bundle: \(reason)"
        case let .bundleNotAFolder(name):
            return "The plugin bundle \(name) is a symbolic link or not a folder"
        case let .unsafeOwnership(path):
            return "\(path) belongs to another user or other users can write to it, so the plugin was not loaded."
                + " If you installed this plugin, run: chmod -R go-w on its folder, or reinstall it."
        case let .updateNotSettled(message):
            return message
        case let .untrustedSignature(id, reason):
            return "The code signature of the official plugin \(id) could not be verified (\(reason)),"
                + " so it was not loaded. Update the plugin to its latest release."
        case let .restartRequired(id):
            return "This version of \(id) cannot be loaded until StatusBar restarts:"
                + " the app still holds the code it loaded before."
        case let .duplicateBundle(id, bundle, recordedBundle):
            return "plugins/\(bundle).statusplugin holds \(id), which is installed as plugins/\(recordedBundle)"
                + ".statusplugin, so only that copy is used. Remove one of them."
        }
    }
}

// MARK: - PluginDirectoryError

/// Why plugins are neither loaded from nor installed into the plugins directory.
enum PluginDirectoryError: Error, LocalizedError {
    case notADirectory(String)
    case notOwnedByUser(String)
    case writableByOthers(String, mode: Int)
    case unreadable(String, String)
    /// Others could write to the folder until the app removed their access just now.
    case repaired(String)

    var errorDescription: String? {
        func redact(_ path: String) -> String {
            path.replacingOccurrences(of: FileManager.default.homeDirectoryForCurrentUser.path, with: "~")
        }
        return switch self {
        case let .notADirectory(path):
            "\(redact(path)) is not a folder, so plugins are not loaded or installed."
        case let .notOwnedByUser(path):
            "\(redact(path)) belongs to another user, so plugins are not loaded or installed. "
                + "Use a plugins folder that you own."
        case let .writableByOthers(path, mode):
            "Other users can write to \(redact(path)) (permissions \(String(mode & 0o777, radix: 8))), so plugins "
                + "are not loaded or installed. Run: chmod go-w \(redact(path))"
        case let .unreadable(path, reason):
            "Could not check \(redact(path)), so plugins are not loaded or installed: \(reason)"
        case let .repaired(path):
            "Other users could write to \(redact(path)), so StatusBar removed their write access. Its plugins "
                + "are not loaded or installed until StatusBar restarts: check that every plugin in the folder is "
                + "one you installed, then restart StatusBar."
        }
    }
}

// MARK: - PluginLoadResult

struct PluginLoadResult {
    let manifest: DylibPluginManifest
    let error: PluginLoadError?

    var isSuccess: Bool {
        error == nil
    }
}

// MARK: - PluginActivation

/// What loading a just-installed or updated plugin ended with.
enum PluginActivation {
    /// The new version is running.
    case loaded(DylibPluginManifest)
    /// The update did not load and the version before it was put back on disk. The error is a
    /// `PluginUpdateError`. `previousRunning`: the previous version is running again (it was
    /// running before, and loading it again worked); otherwise it is installed but not loaded.
    case rolledBack(any Error, previousRunning: Bool)
    /// Nothing new is running: a first install that did not load, or an update whose previous
    /// version could not be put back (`PluginUpdateError.restoreFailed`).
    case failed(any Error)
    /// The plugin is turned off in Preferences, so it was installed but not loaded.
    case disabled
    /// The new version (its manifest as on disk) is installed but loads at the next start.
    /// `previousRunning`: the version before it keeps running meanwhile.
    case restartRequired(DylibPluginManifest, previousRunning: Bool)

    /// What to tell the user when the new version of `name` failed to run; nil when it is running,
    /// waits for a restart (`restartMessage`), or the plugin is turned off. `previousVersion` is
    /// the version the registry holds after an update was undone.
    func failureMessage(name: String, newVersion: String, previousVersion: String?) -> String? {
        switch self {
        case .disabled,
             .loaded,
             .restartRequired:
            return nil
        case let .rolledBack(error, previousRunning):
            guard let previousVersion else {
                return error.localizedDescription
            }
            let state = previousRunning ? "is running again" : "is installed but not running"
            return "\(error.localizedDescription) \(name) v\(previousVersion) \(state)."
        case let .failed(error as PluginUpdateError):
            return error.localizedDescription
        case let .failed(error):
            return "\(name) v\(newVersion) was installed but could not be loaded: \(error.localizedDescription)"
        }
    }

    /// What to tell the user when the new version of `name` waits for a restart; nil otherwise.
    func restartMessage(name: String, newVersion: String) -> String? {
        guard case let .restartRequired(_, previousRunning) = self else {
            return nil
        }
        let next = previousRunning
            ? "The previous version keeps running until you restart StatusBar."
            : "Restart StatusBar to load it."
        return "\(name) v\(newVersion) is installed. \(next)"
    }
}

// MARK: - LoadedCode

/// A dylib this process has opened: the plugin, the file and what it held at the time.
private struct LoadedCode: Hashable {
    let pluginID: String
    let path: String
    let sha256: String

    init(pluginID: String, dylibURL: URL) throws {
        self.pluginID = pluginID
        path = dylibURL.resolvingSymlinksInPath().path
        do {
            sha256 = try PluginBundleIdentity.sha256(ofFileAt: dylibURL)
        } catch {
            throw PluginLoadError.unreadableBundle("\(dylibURL.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

// MARK: - DylibPluginLoader

@MainActor
final class DylibPluginLoader {
    static let shared = DylibPluginLoader()

    /// Routes trigger events to plugin widgets based on their subscriptions.
    let eventRouter = EventRouter()

    /// Every dylib opened so far, and never removed from: an image with Swift classes stays mapped
    /// after `dlclose`, and opening its path again returns the old code even when the file has been
    /// replaced. Static because that holds for the whole process.
    private static var loadedCode: Set<LoadedCode> = []

    /// Plugins with an installed version that waits for a restart.
    private(set) var restartPendingIDs: Set<String> = []

    /// Retained dlopen handles keyed by plugin id. Must be released AFTER plugin objects.
    private var loadedHandles: [String: UnsafeMutableRawPointer] = [:]

    /// Retained plugin instances keyed by plugin id.
    private var loadedPlugins: [String: any StatusBarPlugin] = [:]

    /// Dev-loaded plugin IDs, tracked separately from installed plugins.
    private var devPluginIDs: Set<String> = []

    /// Results from the most recent loadAll call.
    private(set) var loadResults: [PluginLoadResult] = []

    /// Official plugins loaded since the most recent loadAll call although their signature did not
    /// verify (`PluginSignaturePolicy.warn`), in load order.
    private(set) var signatureWarnings: [(id: String, failure: PluginSignatureFailure)] = []

    private let signatureVerifier: any PluginSignatureVerifying
    private let signaturePolicy: PluginSignaturePolicy

    /// Tests pass their own verifier and policy; the app uses `shared`.
    init(
        signatureVerifier: any PluginSignatureVerifying = SecPluginSignatureVerifier(),
        signaturePolicy: PluginSignaturePolicy = .officialPlugins
    ) {
        self.signatureVerifier = signatureVerifier
        self.signaturePolicy = signaturePolicy
    }

    /// The plugins directory: ~/.config/statusbar/plugins/
    private var pluginsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/statusbar/plugins")
    }

    // MARK: - Load All

    /// Scan the plugins directory and load all valid .statusplugin bundles.
    func loadAll(into registry: WidgetRegistry) {
        loadAll(into: registry, pluginsDirectory: pluginsDirectory, store: .shared, lockStore: .shared)
    }

    /// `loadAll(into:)` for a given directory, registry and lock file; tests use their own.
    /// Installs and updates a previous run left unfinished (see `PluginUpdateBackups`) are settled
    /// here: one that got as far as its metadata is loaded in its new version, and when that fails
    /// its previous bundle, registry record and lock entry are put back and the previous version
    /// is loaded instead; one that did not is undone before anything loads.
    func loadAll(
        into registry: WidgetRegistry,
        pluginsDirectory dir: URL,
        store: PluginStore,
        lockStore: PluginsManifestStore
    ) {
        let fm = FileManager.default
        loadResults = []
        signatureWarnings = []

        guard fm.fileExists(atPath: dir.path) else {
            return
        }
        do {
            try Self.checkPluginsDirectory(dir)
        } catch {
            // Fail closed: whoever can write to the folder could have put code in it.
            logger.error("Not loading plugins: \(error.localizedDescription)")
            Self.postDeferredToast(title: "Plugins not loaded", message: error.localizedDescription)
            return
        }
        do {
            try store.load()
        } catch {
            // If store is corrupted, skip all plugin loading to prevent
            // re-enabling user-disabled plugins
            logger.error("Plugin store corrupted — skipping all plugin loading: \(error.localizedDescription)")
            return
        }
        Self.recoverPendingUpdates(in: dir, store: store, lockStore: lockStore)

        let contents: [URL]
        do {
            contents = try fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            )
        } catch {
            logger.error("Failed to read plugins directory: \(error.localizedDescription)")
            return
        }

        var results: [PluginLoadResult] = []

        // In name order, so which of two unregistered copies of one plugin gets registered does
        // not depend on directory order.
        let bundles = contents.filter { $0.pathExtension == "statusplugin" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for bundleURL in bundles {
            let bundleName = bundleURL.deletingPathExtension().lastPathComponent
            if let record = store.record(forBundleName: bundleName), !record.enabled {
                continue
            }
            if let duplicate = duplicateOfRecordedBundle(bundleURL, store: store) {
                results.append(duplicate)
                continue
            }
            if let result = loadBundle(at: bundleURL, into: registry, store: store) {
                results.append(result)
            }
        }

        loadResults = results
        postLoadAllNotices(for: results)
    }

    /// Tell the user about plugins that `loadAll` refused for their permissions, and about official
    /// plugins it loaded without a verified signature.
    private func postLoadAllNotices(for results: [PluginLoadResult]) {
        let unsafe = results.compactMap { result -> String? in
            guard case let .unsafeOwnership(path) = result.error else {
                return nil
            }
            return path
        }
        if !unsafe.isEmpty {
            Self.postDeferredToast(
                title: "Plugins not loaded",
                message: "These belong to another user or others can write to them: \(unsafe.joined(separator: ", "))."
                    + " If you installed them, run chmod -R go-w on their folders, or reinstall them."
            )
        }
        if let message = Self.signatureWarningMessage(ids: signatureWarnings.map(\.id)) {
            Self.postDeferredToast(title: "Plugin signatures not verified", message: message)
        }
    }

    /// Settle what an earlier run left unfinished, then clean up. The cleanup comes after the
    /// recovery, which says which backups are still needed; when the record cannot be read nothing
    /// is deleted, and plugins with a kept previous version are refused when loaded.
    private static func recoverPendingUpdates(in dir: URL, store: PluginStore, lockStore: PluginsManifestStore) {
        if let neededBackups = PluginUpdateBackups.shared.recoverPending(in: dir, store: store, lockStore: lockStore) {
            PluginUpdateBackups.removeLeftovers(in: dir, keeping: neededBackups)
            let failures = PluginUpdateBackups.shared.recoveryFailures(in: dir)
            if !failures.isEmpty {
                postDeferredToast(
                    title: "Plugin updates not finished",
                    message: "These plugins are not loaded: " + failures.joined(separator: " ")
                )
            }
        } else {
            postDeferredToast(
                title: "Plugin updates not finished",
                message: PluginTransactionError.journalUnreadable("it is damaged or not a file").localizedDescription
            )
        }
    }

    /// Deferred: loadAll runs before the bar window that anchors the toast tray exists.
    private static func postDeferredToast(title: String, message: String) {
        Task { @MainActor in
            ToastManager.shared.post(ToastRequest(
                title: title,
                message: message,
                icon: "exclamationmark.shield",
                level: .error,
                duration: 12
            ))
        }
    }

    /// Load a single bundle during `loadAll`, syncing or registering the plugin store record.
    /// Returns `nil` for unexpected (non-plugin) errors, which are only logged.
    private func loadBundle(
        at bundleURL: URL,
        into registry: WidgetRegistry,
        store: PluginStore
    ) -> PluginLoadResult? {
        let bundleName = bundleURL.deletingPathExtension().lastPathComponent
        do {
            let manifest: DylibPluginManifest
            do {
                manifest = try loadSettlingUpdate(bundleURL: bundleURL, into: registry, store: store)
            } catch let PluginUpdateError.rolledBack(pluginID, reason) {
                // An update left pending by the last run did not load; its previous version is
                // back in place, so load that.
                logger.warning("Update of \(pluginID) did not load and was undone: \(reason)")
                let undone = "\(pluginID) did not load in its new version, so the previous one was restored."
                do {
                    manifest = try load(bundleURL: bundleURL, into: registry, store: store)
                } catch PluginLoadError.restartRequired {
                    // The new version was opened before it failed, so its code is in the way.
                    restartPendingIDs.insert(pluginID)
                    Self.postDeferredToast(
                        title: "Plugin update undone", message: "\(undone) Restart StatusBar to load it. \(reason)"
                    )
                    throw PluginLoadError.restartRequired(pluginID)
                } catch {
                    Self.postDeferredToast(title: "Plugin update undone", message: "\(undone) \(reason)")
                    throw error
                }
                Self.postDeferredToast(title: "Plugin update undone", message: "\(undone) \(reason)")
            }
            syncStoreRecord(for: bundleName, manifest: manifest, store: store)
            return PluginLoadResult(manifest: manifest, error: nil)
        } catch let error as PluginTransactionError {
            logger.error("Not loading \(bundleName): \(error.localizedDescription)")
            return PluginLoadResult(
                manifest: fallbackManifest(bundleURL), error: .updateNotSettled(error.localizedDescription)
            )
        } catch let error as PluginLoadError {
            logger.error("Failed to load \(bundleName): \(error.localizedDescription)")
            return PluginLoadResult(manifest: fallbackManifest(bundleURL), error: error)
        } catch {
            logger.error("Unexpected error loading \(bundleURL.lastPathComponent): \(error.localizedDescription)")
            return nil
        }
    }

    /// The bundle's manifest for a load result, or a stand-in named after the folder.
    private func fallbackManifest(_ bundleURL: URL) -> DylibPluginManifest {
        let bundleName = bundleURL.deletingPathExtension().lastPathComponent
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        return (try? readManifest(at: manifestURL, followLinks: false)) ?? DylibPluginManifest(
            id: bundleName,
            name: bundleName,
            version: "unknown",
            statusBarKitVersion: "unknown",
            swiftVersion: "unknown"
        )
    }

    /// A folder without a record that holds the id of a plugin recorded in another folder: a copy
    /// placed by hand (`make dev`) next to an installed plugin, or a second copy of one. Only the
    /// recorded folder is used, so the copy is reported instead of loaded, and it never replaces
    /// the recorded plugin's registry entry (or runs while that plugin is turned off).
    private func duplicateOfRecordedBundle(_ bundleURL: URL, store: PluginStore) -> PluginLoadResult? {
        let bundleName = bundleURL.deletingPathExtension().lastPathComponent
        guard store.record(forBundleName: bundleName) == nil,
              let manifest = try? readManifest(at: bundleURL.appendingPathComponent("manifest.json"), followLinks: false),
              let recorded = store.record(forID: manifest.id),
              recorded.bundleName != bundleName
        else {
            return nil
        }
        let error = PluginLoadError.duplicateBundle(
            id: manifest.id, bundle: bundleName, recordedBundle: recorded.bundleName
        )
        logger.error("\(error.localizedDescription)")
        return PluginLoadResult(manifest: manifest, error: error)
    }

    /// Sync or auto-register a plugin store record after successful loading.
    private func syncStoreRecord(for bundleName: String, manifest: DylibPluginManifest, store: PluginStore) {
        if let existing = store.record(forBundleName: bundleName) {
            // Sync name from disk manifest; sync version only for local plugins
            // (GitHub-installed plugins use tag-based versions which may differ from manifest)
            let newName = existing.name != manifest.name ? manifest.name : nil
            let newVersion = existing.isLocal && existing.version != manifest.version
                ? manifest.version : nil
            if newName != nil || newVersion != nil {
                let synced = existing.updating(name: newName, version: newVersion)
                do {
                    try store.add(synced)
                    logger.info("Synced registry for \(bundleName): name=\(synced.name), version=\(synced.version)")
                } catch {
                    logger.warning("Failed to sync registry for \(bundleName): \(error.localizedDescription)")
                }
            }
        } else {
            // Auto-register in PluginStore if not already tracked (e.g. make dev)
            let record = InstalledPluginRecord(
                id: manifest.id,
                name: manifest.name,
                version: manifest.version,
                githubURL: manifest.homepage,
                bundleName: bundleName,
                isLocal: true
            )
            do {
                try store.add(record)
            } catch {
                logger.warning("Failed to auto-register plugin \(bundleName): \(error.localizedDescription)")
            }
        }
    }

    /// Plugins directories this process found writable by others and repaired.
    nonisolated private static let repairedDirectories = Mutex<Set<String>>([])

    /// Throw unless the plugins directory is safe to load code from: a directory (or a symbolic
    /// link to one, as in a dotfiles setup) owned by the current user that no other user can
    /// write to. A directory the app owns has group and world write removed first; a linked
    /// directory is not changed, so it has to be fixed by hand. A directory that had to be
    /// repaired is refused until the app restarts: until now others could add or change the
    /// plugins in it, so its contents are not trusted silently; the error asks the user to check
    /// them. Only the POSIX owner and mode bits are checked, not ACLs or the parent folders.
    nonisolated static func checkPluginsDirectory(_ directory: URL) throws {
        let key = directory.standardizedFileURL.path
        if removeGroupAndWorldWrite(from: directory) {
            repairedDirectories.withLock { _ = $0.insert(key) }
        }
        if repairedDirectories.withLock({ $0.contains(key) }) {
            throw PluginDirectoryError.repaired(directory.path)
        }
        let fm = FileManager.default
        var path = directory.path
        do {
            var attributes = try fm.attributesOfItem(atPath: path)
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                path = directory.resolvingSymlinksInPath().path
                attributes = try fm.attributesOfItem(atPath: path)
            }
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw PluginDirectoryError.notADirectory(path)
            }
            guard (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid() else {
                throw PluginDirectoryError.notOwnedByUser(path)
            }
            let mode = attributes[.posixPermissions] as? Int ?? 0o777
            guard mode & 0o022 == 0 else {
                throw PluginDirectoryError.writableByOthers(path, mode: mode)
            }
        } catch let error as PluginDirectoryError {
            throw error
        } catch {
            throw PluginDirectoryError.unreadable(path, error.localizedDescription)
        }
    }

    /// Take group and world write access away from the plugins directory: anyone who can add a
    /// dylib there gets code loaded into the app. Older versions (and `mkdir -p` in plugin
    /// Makefiles) created it 0755 or looser. Only this directory, which the app creates, is
    /// changed; ~/.config/statusbar belongs to the user. A symbolic link is left alone, since
    /// changing it would change the directory it points to.
    /// - Returns: True when the access was removed (the directory was writable by others).
    @discardableResult
    nonisolated static func removeGroupAndWorldWrite(from directory: URL) -> Bool {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: directory.path),
              attributes[.type] as? FileAttributeType == .typeDirectory,
              let mode = attributes[.posixPermissions] as? Int,
              mode & 0o022 != 0
        else {
            return false
        }
        do {
            try fm.setAttributes([.posixPermissions: mode & ~0o022], ofItemAtPath: directory.path)
            logger.info("Removed group/world write access from \(directory.lastPathComponent)")
            return true
        } catch {
            // The check that follows refuses the directory.
            logger.warning("Could not restrict \(directory.lastPathComponent): \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Load Single

    /// Load a single plugin bundle and register its widgets. This never settles a pending update
    /// (see `loadSettlingUpdate`): a bundle whose install or update is mid-way, or could not be
    /// undone, is refused. `store` says where the plugin was installed from, which decides
    /// whether its signature is checked (`OfficialPlugins`).
    @discardableResult
    func load(bundleURL: URL, into registry: WidgetRegistry, store: PluginStore = .shared) throws -> DylibPluginManifest {
        // Every load from the plugins directory, not only the startup scan: turning a plugin on
        // in Preferences loads it too.
        try Self.checkPluginsDirectory(bundleURL.deletingLastPathComponent())
        try PluginUpdateBackups.shared.checkLoadAllowed(bundleURL)
        return try loadBundleContents(bundleURL: bundleURL, into: registry, store: store)
    }

    /// Load a bundle and settle its pending update, if any (`PluginUpdateBackups.settle`): an
    /// update whose metadata is committed is kept when it loads; when it fails, the previous
    /// version is put back on disk (it is not loaded here) and `PluginUpdateError` is thrown.
    @discardableResult
    func loadSettlingUpdate(
        bundleURL: URL,
        into registry: WidgetRegistry,
        store: PluginStore = .shared
    ) throws -> DylibPluginManifest {
        try Self.checkPluginsDirectory(bundleURL.deletingLastPathComponent())
        return try PluginUpdateBackups.shared.settle(bundleURL) {
            try loadBundleContents(bundleURL: bundleURL, into: registry, store: store)
        }
    }

    private func loadBundleContents(
        bundleURL: URL,
        into registry: WidgetRegistry,
        store: PluginStore
    ) throws -> DylibPluginManifest {
        let (manifest, dylibURL) = try checkBundle(bundleURL, store: store, rejectingLoadedID: true)
        let handle = try openDylib(at: dylibURL, pluginID: manifest.id)

        // dlsym for the factory function
        let symbolName = manifest.entrySymbol
        guard let sym = dlsym(handle, symbolName) else {
            dlclose(handle)
            throw PluginLoadError.symbolNotFound(symbolName)
        }

        // Cast to C function pointer and call
        typealias PluginFactory = @convention(c) () -> UnsafeMutableRawPointer?
        let factory = unsafeBitCast(sym, to: PluginFactory.self)
        guard let rawPtr = factory() else {
            dlclose(handle)
            throw PluginLoadError.pluginFactoryFailed
        }

        // Extract PluginBox
        let anyObject = Unmanaged<AnyObject>.fromOpaque(rawPtr).takeRetainedValue()
        guard let box = anyObject as? PluginBox else {
            dlclose(handle)
            throw PluginLoadError.pluginBoxCastFailed
        }

        // Create plugin on @MainActor (we're already on MainActor)
        let plugin = box.factory()

        // Register
        registry.registerPlugin(plugin)
        eventRouter.registerWidgets(plugin.widgets.map { AnyStatusBarWidget($0) }, pluginID: manifest.id)

        // Retain handle and plugin
        loadedHandles[manifest.id] = handle
        loadedPlugins[manifest.id] = plugin

        logger.info("Loaded plugin: \(manifest.name) v\(manifest.version)")
        return manifest
    }

    // MARK: - Dev Load

    /// Load a plugin in development mode (skips version compatibility checks). A rebuilt dylib
    /// cannot replace one this process has opened before; that needs a restart.
    @discardableResult
    func loadDev(bundleURL: URL, into registry: WidgetRegistry) throws -> DylibPluginManifest {
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let manifest = try readManifest(at: manifestURL, followLinks: true)

        // Validate manifest fields (security: sanitize entrySymbol etc.)
        try validateManifestFields(manifest)

        // Skip version compatibility check for dev mode

        // Reject duplicate plugin IDs to avoid leaking dlopen handles
        guard loadedHandles[manifest.id] == nil else {
            throw PluginLoadError.duplicatePluginID(manifest.id)
        }

        // Find the dylib. A bundle being developed may link to its build output.
        let dylibURL = try PluginBundleChecks.dylibURL(in: bundleURL, allowLegacyName: true, followLinks: true)

        let handle = try openDylib(at: dylibURL, pluginID: manifest.id)

        // dlsym for the factory function
        let symbolName = manifest.entrySymbol
        guard let sym = dlsym(handle, symbolName) else {
            dlclose(handle)
            throw PluginLoadError.symbolNotFound(symbolName)
        }

        // Cast to C function pointer and call
        typealias PluginFactory = @convention(c) () -> UnsafeMutableRawPointer?
        let factory = unsafeBitCast(sym, to: PluginFactory.self)
        guard let rawPtr = factory() else {
            dlclose(handle)
            throw PluginLoadError.pluginFactoryFailed
        }

        // Extract PluginBox
        let anyObject = Unmanaged<AnyObject>.fromOpaque(rawPtr).takeRetainedValue()
        guard let box = anyObject as? PluginBox else {
            dlclose(handle)
            throw PluginLoadError.pluginBoxCastFailed
        }

        let plugin = box.factory()
        registry.registerPlugin(plugin)
        eventRouter.registerWidgets(plugin.widgets.map { AnyStatusBarWidget($0) }, pluginID: manifest.id)

        loadedHandles[manifest.id] = handle
        loadedPlugins[manifest.id] = plugin
        devPluginIDs.insert(manifest.id)

        logger.info("Dev-loaded plugin: \(manifest.name) v\(manifest.version)")
        return manifest
    }

    // MARK: - Query

    /// Whether a plugin is currently loaded in memory.
    func isLoaded(_ pluginID: String) -> Bool {
        loadedPlugins[pluginID] != nil
    }

    /// Whether a plugin was loaded in dev mode.
    func isDevLoaded(_ pluginID: String) -> Bool {
        devPluginIDs.contains(pluginID)
    }

    /// Widget IDs belonging to a loaded plugin.
    func widgetIDs(for pluginID: String) -> [String] {
        loadedPlugins[pluginID]?.widgets.map(\.id) ?? []
    }

    // MARK: - Unload

    /// Mark a plugin for removal. Stops widgets immediately; its code stays mapped until restart.
    func markForRemoval(pluginID: String, from registry: WidgetRegistry) {
        restartPendingIDs.remove(pluginID)
        // Unregister widgets BEFORE dlclose so the registry does not retain
        // AnyStatusBarWidget wrappers whose class metadata lives in the unloaded dylib.
        let oldWidgetIDs = Set(widgetIDs(for: pluginID))
        registry.unregisterWidgets(ids: oldWidgetIDs, preserveLayout: false)
        eventRouter.unregisterPlugin(pluginID)
        teardown(pluginID: pluginID)
    }

    // MARK: - Reload

    /// Unload a plugin and load it again from disk. When what is on disk is other code than the
    /// process holds, nothing is unloaded and `PluginLoadError.restartRequired` is thrown.
    @discardableResult
    func reload(
        pluginID: String,
        bundleURL: URL,
        into registry: WidgetRegistry,
        store: PluginStore = .shared
    ) throws -> DylibPluginManifest {
        // Asked first, so the running version is not taken down for one that cannot be loaded.
        if isLoaded(pluginID), needsRestart(toLoad: bundleURL, store: store) {
            throw PluginLoadError.restartRequired(pluginID)
        }

        // Remove widgets from registry (releases AnyStatusBarWidget closure captures)
        let oldWidgetIDs = Set(widgetIDs(for: pluginID))
        registry.unregisterWidgets(ids: oldWidgetIDs, preserveLayout: true)
        eventRouter.unregisterPlugin(pluginID)

        // Tear down the old plugin and its handle, then load from disk
        teardown(pluginID: pluginID)
        do {
            let manifest = try loadSettlingUpdate(bundleURL: bundleURL, into: registry, store: store)
            logger.info("Reloaded plugin: \(manifest.name) v\(manifest.version)")
            return manifest
        } catch let PluginUpdateError.rolledBack(id, reason) {
            // load() put the previous version back at the same path; load it so its widgets
            // come back instead of waiting for a restart. `isLoaded` tells the caller whether
            // that worked.
            do {
                try load(bundleURL: bundleURL, into: registry, store: store)
                logger.warning("Kept the previous version of \(pluginID) after the update failed to load")
            } catch {
                logger.error("The previous version of \(pluginID) is back but did not load: \(error.localizedDescription)")
            }
            throw PluginUpdateError.rolledBack(pluginID: id, reason: reason)
        }
    }

    /// Load a plugin that was just installed or updated, and start its widgets. A plugin that is
    /// already loaded is reloaded instead: loading it a second time would fail as a duplicate.
    /// When it holds an older version, that one is left running and the new one waits for a
    /// restart. Every install path goes through here so they report the same result.
    /// A plugin turned off in Preferences (`enabled` false) is not loaded: its code does not run
    /// until the user turns it on.
    func activate(
        pluginID: String,
        bundleURL: URL,
        enabled: Bool,
        into registry: WidgetRegistry,
        store: PluginStore = .shared
    ) -> PluginActivation {
        guard enabled else {
            // Turned off while running: its old code is still loaded, and is what turning it on
            // again shows until a restart.
            if isLoaded(pluginID), needsRestart(toLoad: bundleURL, store: store) {
                restartPendingIDs.insert(pluginID)
            }
            return .disabled
        }
        do {
            let manifest = if isLoaded(pluginID) {
                try reload(pluginID: pluginID, bundleURL: bundleURL, into: registry, store: store)
            } else {
                try loadSettlingUpdate(bundleURL: bundleURL, into: registry, store: store)
            }
            startWidgets(of: pluginID, in: registry)
            restartPendingIDs.remove(pluginID)
            return .loaded(manifest)
        } catch PluginLoadError.restartRequired {
            let manifest = fallbackManifest(bundleURL)
            restartPendingIDs.insert(pluginID)
            logger.notice("\(pluginID) v\(manifest.version) is installed and waits for a restart")
            return .restartRequired(manifest, previousRunning: isLoaded(pluginID))
        } catch let error as PluginUpdateError {
            guard case .rolledBack = error else {
                return .failed(error)
            }
            // reload() loads the restored version when the old one was running.
            let previousRunning = isLoaded(pluginID)
            if previousRunning {
                startWidgets(of: pluginID, in: registry)
            }
            restartPendingIDs.remove(pluginID)
            return .rolledBack(error, previousRunning: previousRunning)
        } catch {
            return .failed(error)
        }
    }

    private func startWidgets(of pluginID: String, in registry: WidgetRegistry) {
        registry.finalizeRegistration()
        let ids = Set(widgetIDs(for: pluginID))
        for widget in registry.leftWidgets + registry.centerWidgets + registry.rightWidgets
            where ids.contains(widget.id)
        {
            widget.start()
        }
    }

    /// Release plugin instance and close dylib handle. The image itself may stay mapped
    /// (`loadedCode`).
    private func teardown(pluginID: String) {
        loadedPlugins.removeValue(forKey: pluginID)
        if let handle = loadedHandles.removeValue(forKey: pluginID) {
            dlclose(handle)
        }
    }

    // MARK: - Private Helpers

    private func readManifest(at url: URL, followLinks: Bool) throws -> DylibPluginManifest {
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw PluginLoadError.manifestNotFound(url)
        }
        // Only a regular file: reading a FIFO would block the main actor.
        try PluginBundleChecks.requireRegularFile(url, followLinks: followLinks)
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(DylibPluginManifest.self, from: data)
        } catch {
            throw PluginLoadError.manifestDecodingFailed(url, error)
        }
    }

    /// Validate manifest fields contain only safe characters.
    func validateManifestFields(_ manifest: DylibPluginManifest) throws {
        let idPattern = /^[a-zA-Z0-9._-]+$/
        let symbolPattern = /^[a-zA-Z_][a-zA-Z0-9_]*$/
        let versionPattern = /^[a-zA-Z0-9._-]+$/
        let namePattern = /^[a-zA-Z0-9._\- ]+$/

        if manifest.id.wholeMatch(of: idPattern) == nil {
            throw PluginLoadError.invalidManifestField("id", manifest.id)
        }
        if manifest.entrySymbol.wholeMatch(of: symbolPattern) == nil {
            throw PluginLoadError.invalidManifestField("entrySymbol", manifest.entrySymbol)
        }
        if manifest.version.wholeMatch(of: versionPattern) == nil {
            throw PluginLoadError.invalidManifestField("version", manifest.version)
        }
        if manifest.name.wholeMatch(of: namePattern) == nil {
            throw PluginLoadError.invalidManifestField("name", manifest.name)
        }
    }
}

// MARK: - Opening a dylib

extension DylibPluginLoader {
    /// Everything that is checked before a bundle's dylib is opened. `rejectingLoadedID` is false
    /// when asking about a new version of a plugin that is still loaded.
    private func checkBundle(
        _ bundleURL: URL,
        store: PluginStore,
        rejectingLoadedID: Bool
    ) throws -> (manifest: DylibPluginManifest, dylibURL: URL) {
        try PluginBundleChecks.requireBundleFolder(bundleURL)
        let manifestURL = bundleURL.appendingPathComponent("manifest.json")
        let manifest = try readManifest(at: manifestURL, followLinks: false)

        // Validate manifest fields
        try validateManifestFields(manifest)

        // Version compatibility check
        try PluginBundleChecks.checkCompatibility(of: manifest)

        // Reject duplicate plugin IDs
        guard !rejectingLoadedID || loadedHandles[manifest.id] == nil else {
            throw PluginLoadError.duplicatePluginID(manifest.id)
        }

        // Find the dylib. The manifest's own `sha256` is not checked: the plugin wrote it, so it
        // proves nothing about who built the dylib. Downloads are checked against plugins-lock.yml.
        let dylibURL = try PluginBundleChecks.dylibURL(in: bundleURL, allowLegacyName: true)
        try PluginBundleChecks.checkOwnership(of: bundleURL, dylib: dylibURL)
        try checkSignature(of: manifest, bundleURL: bundleURL, dylibURL: dylibURL, store: store)
        return (manifest, dylibURL)
    }

    /// Whether this process holds code other than `code` for the same plugin or the same file.
    private static func holdsOtherCode(than code: LoadedCode) -> Bool {
        loadedCode.contains {
            ($0.pluginID == code.pluginID || $0.path == code.path) && $0.sha256 != code.sha256
        }
    }

    /// The only way a plugin's dylib is opened, so that nothing is opened unrecorded.
    private func openDylib(at dylibURL: URL, pluginID: String) throws -> UnsafeMutableRawPointer {
        let code = try LoadedCode(pluginID: pluginID, dylibURL: dylibURL)
        // `dlopen` would succeed, but hand back the code loaded before.
        guard !Self.holdsOtherCode(than: code) else {
            throw PluginLoadError.restartRequired(pluginID)
        }
        guard let handle = dlopen(dylibURL.path, RTLD_NOW | RTLD_LOCAL) else {
            let errorMessage = String(cString: dlerror())
            throw PluginLoadError.dlopenFailed(errorMessage)
        }
        // Before anything else can fail: the image may stay mapped whatever happens next.
        Self.loadedCode.insert(code)
        return handle
    }

    /// Whether the bundle passes every check before `dlopen` but holds other code than the process
    /// does. A bundle that fails a check is not this: loading it fails and undoes its update.
    private func needsRestart(toLoad bundleURL: URL, store: PluginStore) -> Bool {
        // The load that follows checks the signature again and records its own warning.
        let warnings = signatureWarnings
        defer { signatureWarnings = warnings }
        do {
            try Self.checkPluginsDirectory(bundleURL.deletingLastPathComponent())
            try PluginUpdateBackups.shared.checkLoadAllowed(bundleURL)
            let (manifest, dylibURL) = try checkBundle(bundleURL, store: store, rejectingLoadedID: false)
            return try Self.holdsOtherCode(than: LoadedCode(pluginID: manifest.id, dylibURL: dylibURL))
        } catch {
            return false
        }
    }

    /// Whether the version installed at `bundleURL` only loads after a restart. Compares the disk
    /// with what this process holds instead of reading `restartPendingIDs`, which does not follow
    /// `sbar plugins sync`: that places versions, and puts old ones back, without activating them.
    func isWaitingForRestart(
        pluginID: String,
        bundleURL: URL,
        enabled: Bool,
        store: PluginStore = .shared
    ) -> Bool {
        if isLoaded(pluginID) {
            return needsRestart(toLoad: bundleURL, store: store)
        }
        // A plugin that is turned off does not load at the next start either.
        guard enabled else {
            return false
        }
        if needsRestart(toLoad: bundleURL, store: store) {
            return true
        }
        // Placed, but nothing has tried to load it yet. One that failed to load is settled and has
        // no phase; one whose update cannot be settled would not load after a restart either.
        let updates = PluginUpdateBackups.shared
        return updates.phase(for: bundleURL) == .metadataCommitted
            && (try? updates.checkLoadAllowed(bundleURL)) != nil
    }
}

// MARK: - Signature check

extension DylibPluginLoader {
    /// Check an official plugin's code signature before its dylib is loaded; other plugins pass
    /// unchecked. Under `.warn` a failure is logged and kept for `loadAll`'s notification; under
    /// `.reject` it throws `PluginLoadError.untrustedSignature`.
    private func checkSignature(
        of manifest: DylibPluginManifest,
        bundleURL: URL,
        dylibURL: URL,
        store: PluginStore
    ) throws {
        // Official when the record of either the id or the folder says so: a bundle cannot leave
        // the check by naming another plugin's id or by sitting in another folder.
        let bundleName = bundleURL.deletingPathExtension().lastPathComponent
        guard OfficialPlugins.isOfficial(store.record(forID: manifest.id))
            || OfficialPlugins.isOfficial(store.record(forBundleName: bundleName))
        else {
            return
        }
        do {
            try signatureVerifier.verify(dylibAt: dylibURL, identifier: manifest.id)
        } catch {
            switch signaturePolicy {
            case .reject:
                logger.error("Not loading official plugin \(manifest.id): signature not verified, \(error.reason)")
                throw PluginLoadError.untrustedSignature(id: manifest.id, reason: error.reason)
            case .warn:
                logger.warning(
                    "Signature of official plugin \(manifest.id) not verified, loading it anyway: \(error.reason)"
                )
                signatureWarnings.append((id: manifest.id, failure: error))
            }
        }
    }

    /// What to tell the user about official plugins that loaded without a verified signature, or
    /// `nil` when there are none. Each id is named once.
    static func signatureWarningMessage(ids: [String]) -> String? {
        var seen: Set<String> = []
        let unique = ids.filter { seen.insert($0).inserted }
        guard !unique.isEmpty else {
            return nil
        }
        return "The code signature of \(unique.joined(separator: ", ")) could not be verified."
            + " Update these plugins to fix this: a future version of StatusBar will not load them otherwise."
    }
}

// MARK: - PluginBundleChecks

/// Checks shared by the installer (before a bundle is placed) and the loader (before dlopen),
/// so the two agree on which bundles are acceptable.
enum PluginBundleChecks {
    /// The only dylib a bundle may ship. The manifest has no field naming it; the plugin
    /// template's Makefile always copies the built dylib to this name.
    static let dylibName = "plugin.dylib"

    /// Whether a plugin built against `pluginKitVersion` can be loaded by a host built against
    /// `hostKitVersion`. See `checkCompatibility(pluginKitVersion:hostKitVersion:)`.
    static func isCompatible(pluginKitVersion: String, hostKitVersion: String = statusBarKitVersion) -> Bool {
        (try? checkCompatibility(pluginKitVersion: pluginKitVersion, hostKitVersion: hostKitVersion)) != nil
    }

    /// The one compatibility check, used by the installer (before anything is replaced) and the
    /// loader alike, so the installer never places a plugin the loader then refuses. It fails
    /// closed: a version that does not parse (including prerelease or build suffixes such as
    /// "1.10.3-beta", which cannot be ordered against a release) is refused, never skipped.
    static func checkCompatibility(
        pluginKitVersion: String,
        hostKitVersion: String = statusBarKitVersion
    ) throws {
        guard let hostVersion = parseVersion(hostKitVersion) else {
            throw PluginCompatibilityError.unreadableHostVersion(hostKitVersion)
        }
        guard let pluginVersion = parseVersion(pluginKitVersion) else {
            throw PluginCompatibilityError.unreadablePluginVersion(pluginKitVersion)
        }
        guard hostVersion.isCompatible(with: pluginVersion) else {
            throw PluginCompatibilityError.incompatible(required: pluginKitVersion, current: hostKitVersion)
        }
    }

    /// A plain MAJOR.MINOR[.PATCH] version, or nil. Checked here rather than left to
    /// `SemanticVersion`, which reads "1.10.3-beta" as 1.10 and "1.x.3" as 1.3.
    static func parseVersion(_ value: String) -> SemanticVersion? {
        value.wholeMatch(of: /[0-9]+\.[0-9]+(\.[0-9]+)?/) == nil ? nil : SemanticVersion(value)
    }

    static func checkCompatibility(of manifest: DylibPluginManifest) throws {
        try checkCompatibility(pluginKitVersion: manifest.statusBarKitVersion)
    }

    /// Return the dylib to load from a bundle. The bundle must ship `plugin.dylib` and no other
    /// code (another dylib, a Mach-O file, or an executable file), so which file gets loaded never
    /// depends on directory order. Every entry must be a regular file or a folder: a symbolic link
    /// could point the dylib (or anything else) outside the bundle, and reading a FIFO or device
    /// would block.
    /// - Parameters:
    ///   - allowLegacyName: Accept a bundle without `plugin.dylib` whose only code is a single
    ///     `.dylib` at the top level. The loader allows this so bundles placed before the name was
    ///     enforced keep loading; the installer does not.
    ///   - followLinks: Accept symbolic links and judge them by what they point at. Only the
    ///     development loader (`sbar plugins dev`) sets this.
    static func dylibURL(in bundleURL: URL, allowLegacyName: Bool, followLinks: Bool = false) throws -> URL {
        if !followLinks {
            try requireBundleFolder(bundleURL)
        }
        let expected = bundleURL.appendingPathComponent(dylibName)
        let hasExpected = FileManager.default.fileExists(atPath: expected.path)
        let others = try codeFiles(in: bundleURL, followLinks: followLinks).filter { $0 != dylibName }

        if hasExpected {
            guard others.isEmpty else {
                throw PluginLoadError.unexpectedCode(others)
            }
            try requireRegularFile(expected, followLinks: followLinks)
            return expected
        }
        if allowLegacyName, others.count == 1, let legacy = others.first,
           !legacy.contains("/"), legacy.hasSuffix(".dylib")
        {
            logger.warning("Loading \(legacy) from \(bundleURL.lastPathComponent): bundles should name it \(dylibName)")
            return bundleURL.appendingPathComponent(legacy)
        }
        guard others.isEmpty else {
            throw PluginLoadError.unexpectedCode(others)
        }
        throw PluginLoadError.dylibNotFound(bundleURL)
    }

    /// Throw unless the bundle folder, its manifest.json and its dylib belong to the current user
    /// and no other user can write to them: anyone who can change them gets code run in the app.
    /// The plugins directory itself is checked separately. Only the POSIX owner and mode bits are
    /// checked, not ACLs.
    static func checkOwnership(of bundleURL: URL, dylib dylibURL: URL) throws {
        for url in [bundleURL, bundleURL.appendingPathComponent("manifest.json"), dylibURL] {
            let attributes: [FileAttributeKey: Any]
            do {
                attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            } catch {
                throw PluginLoadError.unreadableBundle("\(url.lastPathComponent): \(error.localizedDescription)")
            }
            let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
            let mode = attributes[.posixPermissions] as? Int ?? 0o777
            guard owner == getuid(), mode & 0o022 == 0 else {
                let name = bundleURL.lastPathComponent
                let path = url == bundleURL ? name : "\(name)/\(url.lastPathComponent)"
                throw PluginLoadError.unsafeOwnership(path: path)
            }
        }
    }

    /// Throw unless the bundle itself is a folder and not a symbolic link to one. Every other check
    /// looks inside the bundle: through a link they would read, and the loader would load, a folder
    /// somewhere else.
    static func requireBundleFolder(_ bundleURL: URL) throws {
        guard try entryType(of: bundleURL, followLinks: false) == .typeDirectory else {
            throw PluginLoadError.bundleNotAFolder(bundleURL.lastPathComponent)
        }
    }

    /// Throw unless `url` is a regular file (or, with `followLinks`, a link to one).
    static func requireRegularFile(_ url: URL, followLinks: Bool) throws {
        let type = try entryType(of: url, followLinks: followLinks)
        guard type == .typeRegular else {
            throw PluginLoadError.unsafeBundleEntry(url.lastPathComponent)
        }
    }

    /// The file type of `url` itself, or of what it points at with `followLinks`.
    private static func entryType(of url: URL, followLinks: Bool) throws -> FileAttributeType? {
        let fm = FileManager.default
        do {
            // attributesOfItem does not follow a link at the end of the path.
            let type = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            guard type == .typeSymbolicLink, followLinks else {
                return type
            }
            return try fm.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.type] as? FileAttributeType
        } catch {
            throw PluginLoadError.unreadableBundle("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }

    /// Bundle-relative paths of every file that looks like code: a `.dylib` or `.so`, a Mach-O
    /// file under any name, or a file with an execute bit. Throws on a link (unless
    /// `followLinks`), a special file, or anything that cannot be read.
    private static func codeFiles(in bundleURL: URL, followLinks: Bool) throws -> [String] {
        let enumerationError = Mutex<(any Error)?>(nil)
        guard let enumerator = FileManager.default.enumerator(
            at: bundleURL,
            includingPropertiesForKeys: nil,
            errorHandler: { _, error in
                enumerationError.withLock { $0 = $0 ?? error }
                return false
            }
        ) else {
            throw PluginLoadError.dylibNotFound(bundleURL)
        }
        // The enumerator may hand back resolved paths (/private/var for /var), so compare
        // resolved forms. Parents are resolved instead of the file so a link is not followed.
        let basePath = bundleURL.resolvingSymlinksInPath().path + "/"
        var found: [String] = []
        for case let url as URL in enumerator {
            let path = url.deletingLastPathComponent().resolvingSymlinksInPath().path + "/" + url.lastPathComponent
            let relative = path.hasPrefix(basePath) ? String(path.dropFirst(basePath.count)) : url.lastPathComponent
            // A followed link is judged by what it points at, since a link itself always carries
            // execute bits.
            switch try entryType(of: url, followLinks: followLinks) {
            case .typeDirectory:
                continue
            case .typeRegular:
                let target = followLinks ? url.resolvingSymlinksInPath() : url
                if try isCode(named: url, contents: target) {
                    found.append(relative)
                }
            default:
                logger.error("Rejected bundle entry \(relative) in \(bundleURL.lastPathComponent)")
                throw PluginLoadError.unsafeBundleEntry(relative)
            }
        }
        if let error = enumerationError.withLock({ $0 }) {
            throw PluginLoadError.unreadableBundle(error.localizedDescription)
        }
        return found.sorted()
    }

    static let machOMagics: Set<[UInt8]> = [
        [0xFE, 0xED, 0xFA, 0xCE], [0xCE, 0xFA, 0xED, 0xFE], // 32-bit
        [0xFE, 0xED, 0xFA, 0xCF], [0xCF, 0xFA, 0xED, 0xFE], // 64-bit
        [0xCA, 0xFE, 0xBA, 0xBE], [0xBE, 0xBA, 0xFE, 0xCA], // universal
        [0xCA, 0xFE, 0xBA, 0xBF], [0xBF, 0xBA, 0xFE, 0xCA], // universal, 64-bit offsets
    ]

    /// `target` is a regular file. A file that cannot be inspected is an error, not harmless.
    private static func isCode(named url: URL, contents target: URL) throws -> Bool {
        if ["dylib", "so"].contains(url.pathExtension.lowercased()) {
            return true
        }
        do {
            let permissions = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int
            if let permissions, permissions & 0o111 != 0 {
                return true
            }
            let handle = try FileHandle(forReadingFrom: target)
            defer { try? handle.close() }
            let magic = try handle.read(upToCount: 4).map { [UInt8]($0) } ?? []
            return machOMagics.contains(magic)
        } catch {
            throw PluginLoadError.unreadableBundle("\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
