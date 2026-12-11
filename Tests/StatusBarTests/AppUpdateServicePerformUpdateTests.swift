import Foundation
@testable import StatusBar
import Synchronization
import Testing

// MARK: - FakeHomebrew

/// Simulates the parts of Homebrew `performUpdate` relies on: `brew update`
/// refreshes the tap unless another process holds the update lock,
/// `brew upgrade` installs whatever the tap lists, and `brew info` reports both.
private final class FakeHomebrew: Sendable {
    struct State {
        /// Version the local tap lists.
        var tap: String
        /// Version the tap on GitHub lists; `brew update` copies it into `tap`.
        var remoteTap: String
        var installed: String?
        var updateLockHeld = false
        var updateExitCode: Int32 = 0
        /// When false, `brew upgrade` exits 0 without installing anything.
        var upgradeInstalls = true
        var infoFailsAfterUpgrade = false
        var calls: [String] = []
    }

    static let lockMessage = """
    Error: Another `brew update` process is already running.
    Please wait for it to finish or terminate it to continue.

    """

    let state: Mutex<State>

    init(_ state: State) {
        self.state = Mutex(state)
    }

    var calls: [String] {
        state.withLock(\.calls)
    }

    var homebrew: AppUpdateService.Homebrew {
        AppUpdateService.Homebrew(
            locate: { "/opt/homebrew/bin/brew" },
            run: { [self] _, arguments, _ in respond(to: arguments) }
        )
    }

    private func respond(to arguments: [String]) -> AppUpdateService.BrewOutput {
        state.withLock { state in
            let command = arguments.first ?? ""
            state.calls.append(command)
            switch command {
            case "update":
                if state.updateLockHeld {
                    return .init(exitCode: 1, stdout: "", stderr: Self.lockMessage)
                }
                if state.updateExitCode != 0 {
                    return .init(exitCode: state.updateExitCode, stdout: "", stderr: "Error: Fetching failed\n")
                }
                state.tap = state.remoteTap
                return .init(exitCode: 0, stdout: "Updated 1 tap (hytfjwr/tap).\n", stderr: "")
            case "upgrade":
                if state.upgradeInstalls {
                    state.installed = state.tap
                }
                return .init(exitCode: 0, stdout: "", stderr: "")
            case "info":
                if state.infoFailsAfterUpgrade, state.calls.contains("upgrade") {
                    return .init(exitCode: 1, stdout: "", stderr: "Error: info failed\n")
                }
                return .init(exitCode: 0, stdout: Self.infoJSON(tap: state.tap, installed: state.installed), stderr: "")
            default:
                return .init(exitCode: 1, stdout: "", stderr: "unexpected command \(command)\n")
            }
        }
    }

    static func infoJSON(tap: String, installed: String?) -> String {
        let installedJSON = installed.map { "\"\($0)\"" } ?? "null"
        return """
        {"formulae":[],"casks":[{"token":"statusbar","full_token":"hytfjwr/tap/statusbar",\
        "tap":"hytfjwr/tap","version":"\(tap)","installed":\(installedJSON),"outdated":false}]}
        """
    }
}

// MARK: - AppUpdateServicePerformUpdateTests

@MainActor
struct AppUpdateServicePerformUpdateTests {
    private func makeService(_ homebrew: AppUpdateService.Homebrew) -> AppUpdateService {
        AppUpdateService(
            homebrew: homebrew,
            currentVersion: "0.20.0",
            defaults: UserDefaults(suiteName: "AppUpdateServicePerformUpdateTests-\(UUID().uuidString)")!
        )
    }

    private func failureMessage(_ service: AppUpdateService) -> String? {
        guard case let .failed(message) = service.updatePhase else {
            return nil
        }
        return message
    }

    @Test("A held update lock with a stale tap fails before upgrading and names the lock")
    func lockHeldStaleTapFails() async throws {
        let brew = FakeHomebrew(.init(tap: "0.20.0", remoteTap: "0.20.1", installed: "0.20.0", updateLockHeld: true))
        let service = makeService(brew.homebrew)

        await service.performUpdate(to: "0.20.1")

        let message = try #require(failureMessage(service))
        #expect(message.contains("Another brew update is running"))
        #expect(message.contains("v0.20.0"))
        #expect(brew.calls == ["update", "info"])
        #expect(service.updateLog.contains("/opt/homebrew/var/homebrew/locks/update"))
        #expect(!service.updateLog.contains("Update complete!"))
    }

    @Test("brew update refreshes the tap, then the upgrade is verified and completes")
    func refreshedTapCompletes() async {
        let brew = FakeHomebrew(.init(tap: "0.20.0", remoteTap: "0.20.1", installed: "0.20.0"))
        let service = makeService(brew.homebrew)

        await service.performUpdate(to: "0.20.1")

        #expect(service.updatePhase == .complete)
        #expect(brew.calls == ["update", "info", "upgrade", "info"])
        #expect(service.updateLog.contains("Installed v0.20.1."))
    }

    @Test("A held lock does not block the update when the tap is already current")
    func lockHeldCurrentTapCompletes() async {
        let brew = FakeHomebrew(.init(tap: "0.20.1", remoteTap: "0.20.1", installed: "0.20.0", updateLockHeld: true))
        let service = makeService(brew.homebrew)

        await service.performUpdate(to: "0.20.1")

        #expect(service.updatePhase == .complete)
        #expect(brew.calls == ["update", "info", "upgrade", "info"])
    }

    @Test("An upgrade that exits 0 without installing the target is not reported as complete")
    func upgradeWithoutInstallFails() async throws {
        let brew = FakeHomebrew(.init(tap: "0.20.1", remoteTap: "0.20.1", installed: "0.20.0", upgradeInstalls: false))
        let service = makeService(brew.homebrew)

        await service.performUpdate(to: "0.20.1")

        let message = try #require(failureMessage(service))
        #expect(message.contains("v0.20.0 is still installed, not v0.20.1"))
        #expect(!service.updateLog.contains("Update complete!"))
    }

    @Test("A failed brew update with a stale tap fails and points at brew update")
    func failedUpdateStaleTapFails() async throws {
        let brew = FakeHomebrew(.init(tap: "0.20.0", remoteTap: "0.20.1", installed: "0.20.0", updateExitCode: 1))
        let service = makeService(brew.homebrew)

        await service.performUpdate(to: "0.20.1")

        let message = try #require(failureMessage(service))
        #expect(message.contains("Homebrew's tap still lists v0.20.0, not v0.20.1"))
        #expect(message.contains("brew update"))
        #expect(service.updateLog.contains("brew update exited with code 1"))
        #expect(!brew.calls.contains("upgrade"))
    }

    @Test("When the installed version cannot be read after the upgrade, it is not reported as complete")
    func unreadableInstalledVersionFails() async throws {
        let brew = FakeHomebrew(.init(
            tap: "0.20.1",
            remoteTap: "0.20.1",
            installed: "0.20.0",
            infoFailsAfterUpgrade: true
        ))
        let service = makeService(brew.homebrew)

        await service.performUpdate(to: "0.20.1")

        let message = try #require(failureMessage(service))
        #expect(message.hasPrefix("Couldn't confirm that v0.20.1 was installed"))
    }

    @Test("Missing Homebrew fails without running anything")
    func missingHomebrewFails() async {
        let service = makeService(AppUpdateService.Homebrew(
            locate: { nil },
            run: { _, _, _ in
                Issue.record("brew must not run")
                return .init(exitCode: 1, stdout: "", stderr: "")
            }
        ))

        await service.performUpdate(to: "0.20.1")

        #expect(service.updatePhase == .failed("Homebrew not found"))
    }

    @Test("Cancelling during brew update stops it and runs nothing after it")
    func cancelDuringUpdate() async {
        let calls = Mutex<[String]>([])
        let started = AsyncStream<Void>.makeStream()
        let service = makeService(AppUpdateService.Homebrew(
            locate: { "/opt/homebrew/bin/brew" },
            run: { _, arguments, _ in
                calls.withLock { $0.append(arguments.first ?? "") }
                started.continuation.yield()
                // Like runProcess: return only once cancellation has stopped the child.
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                return .init(exitCode: 143, stdout: "", stderr: "")
            }
        ))

        let update = Task { await service.performUpdate(to: "0.20.1") }
        var iterator = started.stream.makeAsyncIterator()
        await iterator.next()
        service.cancelUpdate()
        await update.value

        #expect(service.updatePhase == nil)
        #expect(calls.withLock(\.self) == ["update"])
    }

    // MARK: - Parsing helpers

    @Test("parseCaskVersions reads the tap and installed versions from brew info")
    func parseCaskVersions() {
        let json = FakeHomebrew.infoJSON(tap: "0.20.1", installed: "0.20.0")
        #expect(AppUpdateService.parseCaskVersions(json) == .init(tap: "0.20.1", installed: "0.20.0"))
        let notInstalled = FakeHomebrew.infoJSON(tap: "0.20.1", installed: nil)
        #expect(AppUpdateService.parseCaskVersions(notInstalled) == .init(tap: "0.20.1", installed: nil))
        #expect(AppUpdateService.parseCaskVersions("Error: not JSON") == nil)
        #expect(AppUpdateService.parseCaskVersions(#"{"formulae":[],"casks":[]}"#) == nil)
    }

    @Test("isUpdateLockHeld recognises Homebrew's lock error")
    func lockDetection() {
        #expect(AppUpdateService.isUpdateLockHeld(.init(exitCode: 1, stdout: "", stderr: FakeHomebrew.lockMessage)))
        #expect(!AppUpdateService.isUpdateLockHeld(.init(exitCode: 1, stdout: "", stderr: "Error: Fetching failed")))
    }

    @Test("updateLockPath sits under the Homebrew prefix")
    func lockPath() {
        #expect(AppUpdateService.updateLockPath(brewPath: "/opt/homebrew/bin/brew")
            == "/opt/homebrew/var/homebrew/locks/update")
        #expect(AppUpdateService.updateLockPath(brewPath: "/usr/local/bin/brew")
            == "/usr/local/var/homebrew/locks/update")
    }
}

// MARK: - RunProcessTests

/// Runs real child processes through `AppUpdateService.runProcess`.
struct RunProcessTests {
    private static func isRunning(_ pid: pid_t) -> Bool {
        kill(pid, 0) == 0
    }

    /// Polls until `pid` is gone; the reparented child may linger as a zombie briefly.
    private static func waitUntilGone(_ pid: pid_t) async -> Bool {
        for _ in 0 ..< 100 {
            if !isRunning(pid) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return false
    }

    @Test("Exit code, stdout and stderr are returned separately")
    func capturesOutput() async throws {
        let streamed = Mutex("")
        let output = try await AppUpdateService.runProcess(
            "/bin/sh",
            ["-c", "echo out; echo err >&2; exit 3"]
        ) { text in streamed.withLock { $0 += text } }

        #expect(output == .init(exitCode: 3, stdout: "out\n", stderr: "err\n"))
        #expect(streamed.withLock { $0.contains("out") && $0.contains("err") })
    }

    @Test("A child left running after the process exits is terminated", .timeLimit(.minutes(1)))
    func terminatesLeftoverChildren() async throws {
        let output = try await AppUpdateService.runProcess(
            "/bin/sh",
            ["-c", "sleep 120 >/dev/null 2>&1 & echo $!"]
        ) { _ in }

        let pid = try #require(pid_t(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(output.exitCode == 0)
        #expect(await Self.waitUntilGone(pid))
    }

    @Test("Cancelling terminates the process and its children", .timeLimit(.minutes(1)))
    func cancellationTerminatesGroup() async throws {
        let pids = AsyncStream<pid_t>.makeStream()
        let run = Task {
            try await AppUpdateService.runProcess(
                "/bin/sh",
                ["-c", "sleep 120 >/dev/null 2>&1 & echo $!; wait"]
            ) { text in
                if let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    pids.continuation.yield(pid)
                }
            }
        }

        var iterator = pids.stream.makeAsyncIterator()
        let childPid = try #require(await iterator.next())
        run.cancel()
        let output = try await run.value

        #expect(output.exitCode != 0)
        #expect(await Self.waitUntilGone(childPid))
    }
}
