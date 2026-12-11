import Foundation
import Synchronization

// MARK: - AppUpdateService.Homebrew

extension AppUpdateService {
    struct BrewOutput: Equatable {
        var exitCode: Int32
        var stdout: String
        var stderr: String
    }

    /// Versions of the cask as `brew info` reports them.
    struct CaskVersions: Equatable {
        /// The version the local tap would install.
        let tap: String
        /// The installed version, `nil` when the cask is not installed.
        let installed: String?
    }

    /// How the update runs Homebrew. Tests substitute their own.
    struct Homebrew: Sendable {
        var locate: @Sendable () -> String?
        var run: @Sendable (
            _ brewPath: String,
            _ arguments: [String],
            _ onOutput: @escaping @Sendable (String) -> Void
        ) async throws -> BrewOutput

        static let live = Self(
            locate: { AppUpdateService.findBrewPath() },
            run: { brewPath, arguments, onOutput in
                try await AppUpdateService.runProcess(
                    brewPath,
                    arguments,
                    environment: AppUpdateService.brewEnvironment(),
                    onOutput: onOutput
                )
            }
        )
    }

    nonisolated static func findBrewPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/brew", // Apple Silicon
            "/usr/local/bin/brew", // Intel
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    nonisolated static func brewEnvironment() -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        // performUpdate runs `brew update` itself and checks the result. The
        // automatic update inside `brew upgrade` would only retry it and hide
        // a failure.
        environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
        environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        return environment
    }

    /// Runs an executable to completion and returns its exit code and output.
    ///
    /// `Process` starts the child as the leader of a new process group. When
    /// the task is cancelled, and again once the child exits, the whole group
    /// gets SIGTERM, so helpers such as the `git` and `curl` processes that
    /// `brew update` starts are not left running. Cancellation does not throw:
    /// the call returns once the child has exited.
    nonisolated static func runProcess(
        _ path: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        onOutput: @escaping @Sendable (String) -> Void
    ) async throws -> BrewOutput {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        if let environment {
            process.environment = environment
        }
        process.standardInput = FileHandle.nullDevice
        let stdout = OutputReader(onOutput: onOutput)
        let stderr = OutputReader(onOutput: onOutput)
        process.standardOutput = stdout.pipe
        process.standardError = stderr.pipe

        let group = ChildProcessGroup()
        let exitCode: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                process.terminationHandler = { finished in
                    group.exited()
                    continuation.resume(returning: finished.terminationStatus)
                }
                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(throwing: error)
                    return
                }
                group.started(pid: process.processIdentifier)
            }
        } onCancel: {
            group.cancel()
        }

        // The pipes reach EOF once every process holding them has exited.
        return await BrewOutput(exitCode: exitCode, stdout: stdout.text(), stderr: stderr.text())
    }
}

// MARK: - ChildProcessGroup

/// Signals a child's process group, whichever of start, cancel and exit
/// happens first.
private final class ChildProcessGroup: Sendable {
    private struct State {
        var pid: pid_t = 0
        var cancelled = false
        var exited = false
    }

    private let state = Mutex(State())

    func started(pid: pid_t) {
        let (cancelled, exited) = state.withLock { state in
            state.pid = pid
            return (state.cancelled, state.exited)
        }
        if cancelled {
            Self.terminate(pid, includingLeader: !exited)
        } else if exited {
            Self.terminate(pid, includingLeader: false)
        }
    }

    func cancel() {
        let (pid, exited) = state.withLock { state in
            state.cancelled = true
            return (state.pid, state.exited)
        }
        if pid > 0, !exited {
            Self.terminate(pid, includingLeader: true)
        }
    }

    func exited() {
        let pid = state.withLock { state in
            state.exited = true
            return state.pid
        }
        if pid > 0 {
            Self.terminate(pid, includingLeader: false)
        }
    }

    /// Sends SIGTERM to the group led by `pid`. When the child is not a group
    /// leader the group does not exist and `includingLeader` signals the child
    /// alone. Never signals this app's own group, whose id is not the child's pid.
    private static func terminate(_ pid: pid_t, includingLeader: Bool) {
        if killpg(pid, SIGTERM) != 0, includingLeader {
            kill(pid, SIGTERM)
        }
    }
}

// MARK: - OutputReader

/// Collects everything written to a pipe until EOF, passing each chunk on as it arrives.
private final class OutputReader: Sendable {
    private struct State {
        var data = Data()
        var done = false
        var waiter: CheckedContinuation<Data, Never>?
    }

    let pipe = Pipe()
    private let state = Mutex(State())

    init(onOutput: @escaping @Sendable (String) -> Void) {
        pipe.fileHandleForReading.readabilityHandler = { [self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                let (data, waiter) = state.withLock { state in
                    state.done = true
                    defer { state.waiter = nil }
                    return (state.data, state.waiter)
                }
                waiter?.resume(returning: data)
                return
            }
            state.withLock { $0.data.append(chunk) }
            onOutput(Self.string(from: chunk))
        }
    }

    /// Everything written to the pipe, once it reaches EOF.
    func text() async -> String {
        let data = await withCheckedContinuation { continuation in
            let ready: Data? = state.withLock { state in
                if state.done {
                    return state.data
                }
                state.waiter = continuation
                return nil
            }
            if let ready {
                continuation.resume(returning: ready)
            }
        }
        return Self.string(from: data)
    }

    /// Decodes output as UTF-8, falling back to Latin-1 (which accepts any
    /// bytes) for a chunk that ends inside a multi-byte character.
    private static func string(from data: Data) -> String {
        String(bytes: data, encoding: .utf8) ?? String(bytes: data, encoding: .isoLatin1) ?? ""
    }
}
