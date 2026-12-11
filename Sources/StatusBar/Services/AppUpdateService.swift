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
        case updating
        case complete
        case failed(String)

        var label: String {
            switch self {
            case .preparing: "Preparing…"
            case .updating: "Updating via Homebrew…"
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
    private var updateProcess: Process?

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
    private let currentVersion: String
    private let defaults: UserDefaults

    init(
        source: Source = .live,
        currentVersion: String = AppUpdateService.appVersion,
        defaults: UserDefaults = .standard
    ) {
        self.source = source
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

    /// Perform the actual update via Homebrew.
    func performUpdate() async {
        updatePhase = .preparing
        updateLog = ""
        updateProgress = 0.1

        guard let brewPath = Self.findBrewPath() else {
            appendLog("Error: Homebrew not found.")
            appendLog("Install from https://brew.sh or verify your installation.")
            updatePhase = .failed("Homebrew not found")
            return
        }

        appendLog("Found Homebrew at \(brewPath)")

        updatePhase = .updating
        updateProgress = 0.2

        do {
            appendLog("$ brew upgrade --cask \(Self.brewCask)")
            let exitCode = try await runBrewUpgrade(brewPath: brewPath)

            // Check if cancelled while awaiting
            guard updatePhase != nil else {
                return
            }

            if exitCode == 0 {
                updateProgress = 1.0
                appendLog("Update complete!")
                updatePhase = .complete
            } else {
                appendLog("brew exited with code \(exitCode)")
                updatePhase = .failed("brew exited with code \(exitCode)")
            }
        } catch {
            guard updatePhase != nil else {
                return
            }
            appendLog("Error: \(error.localizedDescription)")
            updatePhase = .failed(error.localizedDescription)
        }
    }

    /// Cancel the running update process.
    func cancelUpdate() {
        updateProcess?.terminate()
        updateProcess = nil
        updatePhase = nil
    }

    /// Reset update state for a fresh attempt.
    func resetUpdateState() {
        updatePhase = nil
        updateLog = ""
        updateProgress = 0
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
        // Diagnostic output goes to /tmp/statusbar-relaunch.log.
        let logFile = "/tmp/statusbar-relaunch.log"
        let script = """
        exec > "\(logFile)" 2>&1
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

        var childPid: pid_t = 0
        let spawnResult = posix_spawn(
            &childPid, "/bin/sh", nil, &attr,
            &cArgv, environ
        )

        cArgv.compactMap(\.self).forEach { free($0) }
        posix_spawnattr_destroy(&attr)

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

    private static func findBrewPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/brew", // Apple Silicon
            "/usr/local/bin/brew", // Intel
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func runBrewUpgrade(brewPath: String) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: brewPath)
        process.arguments = ["upgrade", "--cask", Self.brewCask]

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let fileHandle = pipe.fileHandleForReading

        fileHandle.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            if let output = String(data: data, encoding: .utf8) {
                Task { @MainActor [weak self] in
                    self?.updateLog += output
                    if let self, updateProgress < 0.9 {
                        updateProgress = min(updateProgress + 0.02, 0.9)
                    }
                }
            }
        }

        updateProcess = process
        try process.run()

        let status = await withCheckedContinuation { (continuation: CheckedContinuation<Int32, Never>) in
            process.terminationHandler = { proc in
                continuation.resume(returning: proc.terminationStatus)
            }
        }

        updateProcess = nil
        return status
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
