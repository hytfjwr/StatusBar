import Foundation
@testable import StatusBar
import Testing

struct AppUpdateServiceRelaunchLogTests {

    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RelaunchLogTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    @Test("The log lives in the per-user temporary directory, not /tmp")
    func logIsInUserTemporaryDirectory() {
        let url = AppUpdateService.relaunchLogURL
        #expect(url.deletingLastPathComponent().standardizedFileURL == FileManager.default.temporaryDirectory.standardizedFileURL)
        #expect(!url.path.hasPrefix("/tmp/"))
    }

    @Test("A new log is created with mode 0600")
    func createsWithOwnerOnlyMode() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("relaunch.log")

        let fd = AppUpdateService.openRelaunchLog(at: url)
        #expect(fd >= 0)
        close(fd)

        #expect(try permissions(of: url) == 0o600)
    }

    @Test("An existing log is truncated and tightened to 0600")
    func truncatesAndTightensExistingLog() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("relaunch.log")
        try Data("previous run".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        let fd = AppUpdateService.openRelaunchLog(at: url)
        #expect(fd >= 0)
        close(fd)

        #expect(try permissions(of: url) == 0o600)
        #expect(try Data(contentsOf: url).isEmpty)
    }

    @Test("The returned descriptor blocks on write like a normal file")
    func clearsNonBlocking() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let fd = AppUpdateService.openRelaunchLog(at: dir.appendingPathComponent("relaunch.log"))
        try #require(fd >= 0)
        defer { close(fd) }

        #expect(fcntl(fd, F_GETFL) & O_NONBLOCK == 0)
    }

    @Test("A FIFO at the log path is refused without blocking", arguments: [false, true])
    func refusesFIFO(withReader: Bool) throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("relaunch.log")
        try #require(mkfifo(url.path, 0o600) == 0)
        // Without a reader, a blocking open for writing would hang; with one, it would succeed.
        let reader = withReader ? open(url.path, O_RDONLY | O_NONBLOCK) : -1
        defer {
            if reader >= 0 {
                close(reader)
            }
        }
        try #require(reader >= 0 || !withReader)

        #expect(AppUpdateService.openRelaunchLog(at: url) == -1)
    }

    @Test("A symlink at the log path is not followed")
    func refusesSymlink() throws {
        let dir = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("target")
        try Data("keep".utf8).write(to: target)
        let url = dir.appendingPathComponent("relaunch.log")
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)

        #expect(AppUpdateService.openRelaunchLog(at: url) == -1)
        #expect(try Data(contentsOf: target) == Data("keep".utf8))
    }
}
