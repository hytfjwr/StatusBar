import AppKit
import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar", category: "AppUpdateService")

// MARK: - AppUpdateService

@MainActor
@Observable
final class AppUpdateService {
    static let shared = AppUpdateService()

    enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String)
        case error(String)
    }

    enum UpdatePhase: Equatable {
        case preparing
        case refreshing
        case updating
        case verifying
        case complete
        case failed(String)

        var label: String {
            switch self {
            case .preparing: "Preparing…"
            case .refreshing: "Updating Homebrew…"
            case .updating: "Updating via Homebrew…"
            case .verifying: "Checking the installed version…"
            case .complete: "Update complete!"
            case let .failed(message): "Failed: \(message)"
            }
        }
    }

    private(set) var state: UpdateState = .idle

    /// Release metadata fetched from GitHub for the latest available version.
    /// `nil` when no update is available or the GitHub fetch failed.
    private(set) var releaseInfo: ReleaseInfo?

    /// Version the user explicitly dismissed via Skip. Suppresses update UI
    /// until a strictly newer version is detected.
    private(set) var skippedVersion: String?

    /// Last time we checked (persisted across launches for auto-check throttling).
    private(set) var lastCheckDate: Date?

    // Update execution state
    private(set) var updatePhase: UpdatePhase?
    private(set) var updateLog: String = ""
    private(set) var updateProgress: Double = 0
    private var updateTask: Task<Void, Never>?

    nonisolated private static let brewCask = "statusbar"
    nonisolated private static let githubOwner = "hytfjwr"
    nonisolated private static let githubRepo = "StatusBar"

    /// The cask definition `brew upgrade` installs from, read straight from GitHub.
    /// Reading it remotely keeps the check independent of the local tap clone,
    /// which goes stale whenever `brew update` cannot run (for example while
    /// another process holds Homebrew's update lock).
    nonisolated private static let caskURLString =
        "https://raw.githubusercontent.com/\(githubOwner)/homebrew-tap/HEAD/Casks/\(brewCask).rb"

    private static let lastCheckKey = "appUpdate.lastCheckTimestamp"
    private static let skippedVersionKey = "appUpdate.skippedVersion"

    /// Minimum interval between automatic checks (1 hour).
    private static let autoCheckInterval: TimeInterval = 3_600

    private let source: Source
    private let homebrew: Homebrew
    private let currentVersion: String
    private let defaults: UserDefaults

    init(
        source: Source = .live,
        homebrew: Homebrew = .live,
        currentVersion: String = AppUpdateService.appVersion,
        defaults: UserDefaults = .standard
    ) {
        self.source = source
        self.homebrew = homebrew
        self.currentVersion = currentVersion
        self.defaults = defaults
        let ts = defaults.double(forKey: Self.lastCheckKey)
        if ts > 0 {
            lastCheckDate = Date(timeIntervalSince1970: ts)
        }
        skippedVersion = defaults.string(forKey: Self.skippedVersionKey)
    }

    /// True when an update is available *and* the user has not skipped that exact version.
    /// Drives all UI surfaces: About button, sidebar dot, AppleMenu badge.
    var isUpdateAvailable: Bool {
        guard case let .available(version) = state else {
            return false
        }
        return version != skippedVersion
    }

    // MARK: - Public API

    /// Check for updates. Called manually from UI or automatically on launch.
    func checkForUpdates() async {
        state = .checking
        releaseInfo = nil

        do {
            let latestVersion = try await source.latestVersion()

            recordCheck()

            if Self.isNewer(latestVersion, than: currentVersion) {
                state = .available(version: latestVersion)
                releaseInfo = await source.releaseInfo(latestVersion)
            } else {
                state = .upToDate
            }
        } catch {
            // Never fall back to "Up to date": without the latest version we cannot know.
            logger.warning("Update check failed: \(error.localizedDescription)")
            state = .error("Couldn't check for updates: \(error.localizedDescription)")
        }
    }

    /// Suppress update prompts for this exact version until a newer one ships.
    func skip(version: String) {
        skippedVersion = version
        defaults.set(version, forKey: Self.skippedVersionKey)
    }

    /// Clear any previously skipped version (used for testing / manual reset).
    func clearSkipped() {
        skippedVersion = nil
        defaults.removeObject(forKey: Self.skippedVersionKey)
    }

    /// Auto-check on launch if enough time has passed.
    func checkIfNeeded() async {
        if let last = lastCheckDate,
           Date().timeIntervalSince(last) < Self.autoCheckInterval
        {
            return
        }
        await checkForUpdates()
    }

    // MARK: - Update Execution

    /// Install `targetVersion` via Homebrew.
    ///
    /// Reports `.complete` only once Homebrew says `targetVersion` (or newer)
    /// is installed. `brew upgrade` alone cannot be trusted for that: its
    /// automatic `brew update` gives up without failing the upgrade when another
    /// process holds Homebrew's update lock, and it is skipped entirely for 24
    /// hours after any update. With a stale tap, `brew upgrade` installs nothing
    /// and still exits 0.
    func performUpdate(to targetVersion: String) async {
        updateTask?.cancel()
        let task = Task { await runUpdate(to: targetVersion) }
        updateTask = task
        await task.value
    }

    /// Cancel the running update, stopping any `brew` process it started.
    func cancelUpdate() {
        updateTask?.cancel()
        updateTask = nil
        updatePhase = nil
    }

    /// Reset update state for a fresh attempt.
    func resetUpdateState() {
        updatePhase = nil
        updateLog = ""
        updateProgress = 0
    }

    private func runUpdate(to targetVersion: String) async {
        updatePhase = .preparing
        updateLog = ""
        updateProgress = 0.1

        guard let brewPath = homebrew.locate() else {
            appendLog("Error: Homebrew not found.")
            appendLog("Install from https://brew.sh or verify your installation.")
            updatePhase = .failed("Homebrew not found")
            return
        }
        appendLog("Found Homebrew at \(brewPath)")

        do {
            try await installUpdate(to: targetVersion, brewPath: brewPath)
        } catch is CancellationError {
            // cancelUpdate() already cleared the phase.
        } catch {
            guard !Task.isCancelled else {
                return
            }
            fail(error.localizedDescription)
        }
    }

    private func installUpdate(to targetVersion: String, brewPath: String) async throws {
        // Refresh the tap ourselves so a failure is visible, instead of relying
        // on the auto-update inside `brew upgrade`, which hides it.
        updatePhase = .refreshing
        updateProgress = 0.2
        appendLog("$ brew update")
        let update = try await runBrew(brewPath, ["update"])
        let lockHeld = update.exitCode != 0 && Self.isUpdateLockHeld(update)
        if lockHeld {
            let message = "Another process holds Homebrew's update lock (\(Self.updateLockPath(brewPath: brewPath))), "
                + "so the tap was not refreshed."
            appendLog(message)
            logger.warning("\(message, privacy: .public)")
        } else if update.exitCode != 0 {
            let message = "brew update exited with code \(update.exitCode); the tap may be out of date."
            appendLog(message)
            logger.warning("\(message, privacy: .public)")
        }

        updateProgress = 0.35
        if let tapVersion = try await caskVersions(brewPath)?.tap, Self.isNewer(targetVersion, than: tapVersion) {
            fail(Self.staleTapMessage(tapVersion: tapVersion, targetVersion: targetVersion, lockHeld: lockHeld))
            return
        }

        updatePhase = .updating
        updateProgress = 0.4
        appendLog("$ brew upgrade --cask \(Self.brewCask)")
        let upgrade = try await runBrew(brewPath, ["upgrade", "--cask", Self.brewCask])
        guard upgrade.exitCode == 0 else {
            fail("brew exited with code \(upgrade.exitCode)")
            return
        }

        updatePhase = .verifying
        updateProgress = 0.95
        guard let versions = try await caskVersions(brewPath) else {
            fail("Couldn't confirm that v\(targetVersion) was installed: brew info gave no version.")
            return
        }
        guard let installed = versions.installed else {
            fail("brew upgrade finished, but Homebrew lists \(Self.brewCask) as not installed.")
            return
        }
        guard !Self.isNewer(targetVersion, than: installed) else {
            fail(Self.notInstalledMessage(installed: installed, targetVersion: targetVersion, lockHeld: lockHeld))
            return
        }

        updateProgress = 1.0
        appendLog("Installed v\(installed).")
        appendLog("Update complete!")
        updatePhase = .complete
    }

    /// Runs `brew`, streaming its output into the log, and throws
    /// `CancellationError` once the update has been cancelled.
    private func runBrew(_ brewPath: String, _ arguments: [String], logOutput: Bool = true) async throws -> BrewOutput {
        let output = try await homebrew.run(brewPath, arguments) { [weak self] text in
            guard logOutput else {
                return
            }
            Task { @MainActor [weak self] in
                guard let self, !(updateTask?.isCancelled ?? true) else {
                    return
                }
                updateLog += text
                if updateProgress < 0.9 {
                    updateProgress = min(updateProgress + 0.02, 0.9)
                }
            }
        }
        try Task.checkCancellation()
        return output
    }

    /// Versions of the cask as the local tap and the Caskroom see them,
    /// or `nil` (logged) when `brew info` gives no usable answer.
    private func caskVersions(_ brewPath: String) async throws -> CaskVersions? {
        let info = try await runBrew(brewPath, ["info", "--json=v2", "--cask", Self.brewCask], logOutput: false)
        guard info.exitCode == 0, let versions = Self.parseCaskVersions(info.stdout) else {
            appendLog("brew info exited with code \(info.exitCode) without a readable version.")
            if !info.stderr.isEmpty {
                appendLog(info.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
            return nil
        }
        appendLog("Homebrew tap lists v\(versions.tap); installed: \(versions.installed.map { "v\($0)" } ?? "none").")
        return versions
    }

    private func fail(_ message: String) {
        appendLog("Error: \(message)")
        logger.error("Update failed: \(message, privacy: .public)")
        updatePhase = .failed(message)
    }

    /// Relaunch the app after an update.
    ///
    /// Uses `posix_spawn` with `POSIX_SPAWN_SETSID` to place the relaunch
    /// helper shell in a brand-new session, fully detached from this process.
    /// A plain `Process()` (NSTask) leaves the child in the same process group,
    /// which can cause it to be killed when the parent terminates.
    static func relaunchApp() {
        let bundlePath = Bundle.main.bundlePath
        let isAppBundle = bundlePath.hasSuffix(".app")
        let pid = ProcessInfo.processInfo.processIdentifier

        let targetPath = isAppBundle ? bundlePath : ProcessInfo.processInfo.arguments[0]
        let launchCmd = if isAppBundle {
            // Prefer /Applications symlink which survives `brew upgrade` path changes.
            // Fall back to the original path ($2) for non-Homebrew installs.
            #"if [ -e "/Applications/StatusBar.app" ]; then open "/Applications/StatusBar.app"; else open "$2"; fi"#
        } else {
            #""$2" &"#
        }

        // The shell script waits for the current process to fully exit before
        // relaunching to avoid the single-instance guard killing the new process.
        // Timeout after ~10s (50 × 0.2s) to avoid spinning forever.
        // Diagnostic output goes to `relaunchLogURL`, opened here and handed to the
        // helper as stdout/stderr, so the path never appears in the script.
        let script = """
        echo "relaunch: started at $(date), waiting for PID $1"
        i=0; while kill -0 "$1" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.2; i=$((i+1)); done
        echo "relaunch: PID $1 exited after ${i} polls"
        \(launchCmd)
        echo "relaunch: launch exit code $? at $(date)"
        """

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        // POSIX_SPAWN_SETSID: create the child in a new session so it is
        // completely independent of the parent's process group.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

        let argv: [String?] = ["/bin/sh", "-c", script, "--", "\(pid)", targetPath, nil]
        var cArgv = argv.map { $0.flatMap { strdup($0) } }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        let logFD = openRelaunchLog(at: relaunchLogURL)
        if logFD >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, logFD, STDOUT_FILENO)
            posix_spawn_file_actions_adddup2(&fileActions, logFD, STDERR_FILENO)
        } else {
            // Relaunch without the log rather than let the helper write to the app's own stdout/stderr.
            logger.error("Could not open the relaunch log (errno \(errno)); relaunching without it")
            posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_adddup2(&fileActions, STDOUT_FILENO, STDERR_FILENO)
        }

        var childPid: pid_t = 0
        let spawnResult = posix_spawn(
            &childPid, "/bin/sh", &fileActions, &attr,
            &cArgv, environ
        )

        cArgv.compactMap(\.self).forEach { free($0) }
        posix_spawnattr_destroy(&attr)
        posix_spawn_file_actions_destroy(&fileActions)
        if logFD >= 0 {
            close(logFD)
        }

        if spawnResult != 0 {
            logger.error("posix_spawn failed with code \(spawnResult)")
        } else {
            logger.info("Spawned relaunch helper (child PID \(childPid))")
        }

        // Close regular NSWindows (Preferences, Update, Onboarding) before
        // terminating. NSPanel subclasses (BarWindow, PopupPanel) are left alone.
        // Without this, NSApp.terminate can stall on SwiftUI hosting-view teardown
        // inside titled windows, preventing the app from actually exiting.
        for window in NSApp.windows where !(window is NSPanel) {
            window.close()
        }

        NSApp.terminate(nil)
    }

    /// Lives in the per-user temporary directory (`$TMPDIR`, mode 0700), not the shared `/tmp`,
    /// where another user could pre-create or symlink a fixed name.
    nonisolated static var relaunchLogURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("statusbar-relaunch.log")
    }

    /// Opens the relaunch log for writing, truncated and readable only by the user.
    /// Returns the file descriptor, or -1 when the path is not a regular file owned by the user
    /// or any step fails.
    nonisolated static func openRelaunchLog(at url: URL) -> Int32 {
        // O_NONBLOCK: opening an existing FIFO for writing would otherwise block until a reader appears.
        // No O_TRUNC: nothing is truncated before fstat shows it is the user's own regular file.
        // O_CLOEXEC keeps this descriptor out of the helper; the dup2'd stdout/stderr copies are not close-on-exec.
        let fd = open(url.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else {
            return -1
        }
        var info = stat()
        let flags = fcntl(fd, F_GETFL)
        guard fstat(fd, &info) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              // The mode passed to open() applies only when the file is created; tighten a file left by an older build.
              fchmod(fd, S_IRUSR | S_IWUSR) == 0,
              ftruncate(fd, 0) == 0,
              flags >= 0, fcntl(fd, F_SETFL, flags & ~O_NONBLOCK) == 0
        else {
            let error = errno
            close(fd)
            errno = error
            return -1
        }
        return fd
    }

    // MARK: - Version

    static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }

    nonisolated static func isNewer(_ latest: String, than current: String) -> Bool {
        if let latestVersion = SemanticVersion(latest), let currentVersion = SemanticVersion(current) {
            return latestVersion > currentVersion
        }
        return latest != current
    }

    /// Extracts the `version "x.y.z"` stanza from a Homebrew cask definition.
    nonisolated static func parseCaskVersion(_ caskSource: String) -> String? {
        let pattern = /^\s*version\s+"([^"]+)"/.anchorsMatchLineEndings()
        guard let match = caskSource.firstMatch(of: pattern) else {
            return nil
        }
        return String(match.1)
    }

    /// True when `brew update` stopped because another process holds its lock.
    nonisolated static func isUpdateLockHeld(_ output: BrewOutput) -> Bool {
        (output.stderr + output.stdout).contains("Another `brew update` process is already running")
    }

    /// Path of the lock `brew update` takes: `<prefix>/var/homebrew/locks/update`
    /// for brew installed at `<prefix>/bin/brew`.
    nonisolated static func updateLockPath(brewPath: String) -> String {
        let prefix = URL(fileURLWithPath: brewPath).deletingLastPathComponent().deletingLastPathComponent()
        return prefix.appending(path: "var/homebrew/locks/update").path
    }

    nonisolated static func staleTapMessage(tapVersion: String, targetVersion: String, lockHeld: Bool) -> String {
        let stale = "Homebrew's tap still lists v\(tapVersion), not v\(targetVersion)"
        return lockHeld
            ? "Another brew update is running, so \(stale). Try again after it finishes."
            : "\(stale). Run \"brew update\" in Terminal, then try again."
    }

    nonisolated static func notInstalledMessage(installed: String, targetVersion: String, lockHeld: Bool) -> String {
        let message = "brew upgrade finished, but v\(installed) is still installed, not v\(targetVersion)."
        return lockHeld
            ? message + " Another brew update held Homebrew's update lock; try again after it finishes."
            : message
    }

    /// Reads the cask's versions from `brew info --json=v2 --cask` output.
    nonisolated static func parseCaskVersions(_ json: String) -> CaskVersions? {
        struct Info: Decodable {
            struct Cask: Decodable {
                let version: String
                let installed: String?
            }

            let casks: [Cask]
        }
        guard let cask = try? JSONDecoder().decode(Info.self, from: Data(json.utf8)).casks.first else {
            return nil
        }
        return CaskVersions(tap: cask.version, installed: cask.installed)
    }

    // MARK: - Private

    private func appendLog(_ text: String) {
        updateLog += text + "\n"
    }

    private func recordCheck() {
        let now = Date()
        lastCheckDate = now
        defaults.set(now.timeIntervalSince1970, forKey: Self.lastCheckKey)
    }

    nonisolated fileprivate static func fetchLatestCaskVersion() async throws -> String {
        guard let url = URL(string: caskURLString) else {
            throw UpdateError.versionNotFound
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw UpdateError.badResponse(http.statusCode)
        }
        guard let caskSource = String(bytes: data, encoding: .utf8),
              let version = parseCaskVersion(caskSource)
        else {
            throw UpdateError.versionNotFound
        }
        return version
    }

    nonisolated fileprivate static func fetchReleaseInfo(version: String) async -> ReleaseInfo? {
        let tag = "v\(version)"
        let urlString = "https://api.github.com/repos/\(Self.githubOwner)/\(Self.githubRepo)/releases/tags/\(tag)"
        guard let url = URL(string: urlString) else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                logger.warning("GitHub release fetch returned non-200 for \(tag)")
                return nil
            }
            let release = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
            let publishedAt = release.publishedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
            // Pick the largest asset — for this repo, the .app ZIP is by far the biggest.
            let sizeBytes = release.assets?.map(\.size).max()
            return ReleaseInfo(version: version, sizeBytes: sizeBytes, publishedAt: publishedAt)
        } catch {
            logger.warning("GitHub release fetch failed for \(tag): \(error.localizedDescription)")
            return nil
        }
    }
}

// MARK: AppUpdateService.UpdateError

extension AppUpdateService {
    enum UpdateError: LocalizedError {
        case badResponse(Int)
        case versionNotFound

        var errorDescription: String? {
            switch self {
            case let .badResponse(status): "GitHub returned HTTP \(status)"
            case .versionNotFound: "the Homebrew cask has no version"
            }
        }
    }
}

// MARK: AppUpdateService.Source

extension AppUpdateService {
    /// Where the update check gets its data. Tests substitute their own.
    struct Source: Sendable {
        var latestVersion: @Sendable () async throws -> String
        var releaseInfo: @Sendable (_ version: String) async -> ReleaseInfo?

        static let live = Self(
            latestVersion: { try await AppUpdateService.fetchLatestCaskVersion() },
            releaseInfo: { await AppUpdateService.fetchReleaseInfo(version: $0) }
        )
    }
}

// MARK: AppUpdateService.ReleaseInfo

extension AppUpdateService {
    struct ReleaseInfo: Equatable {
        let version: String
        let sizeBytes: Int64?
        let publishedAt: Date?

        var formattedSize: String? {
            guard let sizeBytes else {
                return nil
            }
            return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
        }

        var formattedDate: String? {
            guard let publishedAt else {
                return nil
            }
            return publishedAt.formatted(date: .abbreviated, time: .omitted)
        }
    }
}

// MARK: - GitHubReleaseResponse

private struct GitHubReleaseResponse: Decodable {
    let publishedAt: String?
    let assets: [Asset]?

    struct Asset: Decodable {
        let size: Int64
    }

    enum CodingKeys: String, CodingKey {
        case publishedAt = "published_at"
        case assets
    }
}
