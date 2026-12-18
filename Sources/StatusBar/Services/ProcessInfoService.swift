import Foundation
import StatusBarKit

// MARK: - ProcessInfoService

/// Top-process lookup backed by `ps`. Intended for on-demand popup display
/// only — never poll this in the background.
enum ProcessInfoService {
    struct ProcessSample: Equatable, Identifiable {
        let pid: Int
        let name: String
        let cpuPercent: Double
        let residentBytes: UInt64
        var id: Int {
            pid
        }
    }

    enum SortKey {
        case cpu
        case memory
    }

    /// `ps` already sorts by the key and the popups show only the top few rows
    /// (`topByCPU` / `topByMemory`), so only the first rows are parsed.
    static let rowLimit = 40

    /// Runs `ps` and returns the top rows sorted by the given key. Returns `[]` on failure.
    static func sample(sortedBy key: SortKey) async -> [ProcessSample] {
        // argv form: no shell is involved, so nothing in the command line is interpreted.
        guard let output = try? await ShellCommand.run("/bin/ps", arguments: psArguments(sortedBy: key), timeout: 3) else {
            return []
        }
        let rows = output.split(separator: "\n").prefix(rowLimit).joined(separator: "\n")
        return parsePSOutput(rows)
    }

    nonisolated static func psArguments(sortedBy key: SortKey) -> [String] {
        ["-Aeo", "pid=,pcpu=,rss=,comm=", key == .cpu ? "-r" : "-m"]
    }

    /// Parses `ps -Areo pid=,pcpu=,rss=,comm=` output. Pure function for testability.
    nonisolated static func parsePSOutput(_ output: String) -> [ProcessSample] {
        output.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let parts = trimmed.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard parts.count == 4,
                  let pid = Int(parts[0]),
                  let cpuPercent = Double(parts[1]),
                  let rssKB = UInt64(parts[2])
            else {
                return nil
            }
            let comm = String(parts[3])
            let name = URL(fileURLWithPath: comm).lastPathComponent
            return ProcessSample(pid: pid, name: name, cpuPercent: cpuPercent, residentBytes: rssKB * 1_024)
        }
    }

    nonisolated static func topByCPU(_ samples: [ProcessSample], limit: Int = 5) -> [ProcessSample] {
        samples.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(limit).map(\.self)
    }

    nonisolated static func topByMemory(_ samples: [ProcessSample], limit: Int = 5) -> [ProcessSample] {
        samples.sorted { $0.residentBytes > $1.residentBytes }.prefix(limit).map(\.self)
    }
}
