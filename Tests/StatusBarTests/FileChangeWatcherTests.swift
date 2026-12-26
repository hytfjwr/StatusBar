import Foundation
@testable import StatusBar
import Testing

// MARK: - FileChangeWatcherTests

@MainActor
struct FileChangeWatcherTests {
    /// A watcher on a file in its own temp directory, recording what each change report could read.
    @MainActor
    private final class Fixture {
        let directory: URL
        let fileURL: URL
        private(set) var reports: [String] = []
        private(set) var watcher: FileChangeWatcher!

        init() throws {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("statusbar-tests-\(UUID().uuidString)", isDirectory: true)
            fileURL = directory.appendingPathComponent("config.yml")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("initial".utf8).write(to: fileURL)
            watcher = FileChangeWatcher(fileURL: fileURL, debounce: .milliseconds(50)) { [weak self] in
                guard let self else {
                    return
                }
                reports.append((try? String(contentsOf: fileURL, encoding: .utf8)) ?? "")
            }
            watcher.markCurrentVersionSeen()
            watcher.start()
        }

        /// Same inode, new contents: what `cat new.yml > config.yml` does.
        func overwrite(_ contents: String, at url: URL? = nil) throws {
            let handle = try FileHandle(forWritingTo: url ?? fileURL)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(contents.utf8))
            try handle.close()
        }

        /// New inode renamed into place: what `mv new.yml config.yml` does.
        func replace(_ contents: String, modified: Date? = nil) throws {
            let newURL = directory.appendingPathComponent("new.yml")
            try Data(contents.utf8).write(to: newURL)
            if let modified {
                try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: newURL.path)
            }
            #expect(rename(newURL.path, fileURL.path) == 0)
        }

        func waitForReport(of contents: String) async throws -> Bool {
            for _ in 0 ..< 300 {
                if reports.last == contents {
                    return true
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        /// Long enough for a pending event and its debounce to be delivered.
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(400))
        }

        func tearDown() {
            watcher.stop()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    @Test("Reports a file overwritten in place, every time")
    func overwriteInPlace() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.overwrite("first")
        #expect(try await fixture.waitForReport(of: "first"))
        try fixture.overwrite("second")
        #expect(try await fixture.waitForReport(of: "second"))
    }

    @Test("Reports a file replaced by rename, and later overwrites of the new file")
    func replaceThenOverwrite() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.replace("replaced")
        #expect(try await fixture.waitForReport(of: "replaced"))
        try fixture.overwrite("overwritten")
        #expect(try await fixture.waitForReport(of: "overwritten"))
        try fixture.replace("replaced again")
        #expect(try await fixture.waitForReport(of: "replaced again"))
    }

    @Test("Reports a replacement whose modification date is older than the current file's")
    func replaceWithOlderFile() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.replace("older", modified: Date(timeIntervalSinceNow: -86_400))
        #expect(try await fixture.waitForReport(of: "older"))
    }

    @Test("Reports a file deleted and created again, and later overwrites of it")
    func deleteAndRecreate() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try FileManager.default.removeItem(at: fixture.fileURL)
        try await fixture.settle()
        #expect(fixture.reports.isEmpty)

        try Data("recreated".utf8).write(to: fixture.fileURL)
        #expect(try await fixture.waitForReport(of: "recreated"))
        try fixture.overwrite("overwritten")
        #expect(try await fixture.waitForReport(of: "overwritten"))
    }

    @Test("Reports an overwrite of the file a symlink points to")
    func overwriteSymlinkTarget() async throws {
        let fixture = try Fixture()
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("statusbar-tests-\(UUID().uuidString).yml")
        defer {
            fixture.tearDown()
            try? FileManager.default.removeItem(at: target)
        }

        try Data("target".utf8).write(to: target)
        try FileManager.default.removeItem(at: fixture.fileURL)
        try FileManager.default.createSymbolicLink(at: fixture.fileURL, withDestinationURL: target)
        #expect(try await fixture.waitForReport(of: "target"))

        try fixture.overwrite("overwritten", at: target)
        #expect(try await fixture.waitForReport(of: "overwritten"))
    }

    @Test("Does not report our own write, but reports an edit made right after it")
    func ownWrite() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try Data("own".utf8).write(to: fixture.fileURL, options: .atomic)
        fixture.watcher.markCurrentVersionSeen()
        try await fixture.settle()
        #expect(fixture.reports.isEmpty)

        try Data("own again".utf8).write(to: fixture.fileURL, options: .atomic)
        fixture.watcher.markCurrentVersionSeen()
        try fixture.overwrite("external")
        #expect(try await fixture.waitForReport(of: "external"))
        #expect(fixture.reports == ["external"])
    }

    @Test("Waits for the contents when a file is emptied first and written later")
    func emptiedThenWritten() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.overwrite("")
        try await fixture.settle()
        #expect(fixture.reports.isEmpty)

        try fixture.overwrite("written")
        #expect(try await fixture.waitForReport(of: "written"))
        #expect(fixture.reports == ["written"])
    }

    @Test("Does not report changes to other files in the directory")
    func unrelatedFile() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try Data("x".utf8).write(to: fixture.directory.appendingPathComponent("plugins.yml"))
        try await fixture.settle()
        #expect(fixture.reports.isEmpty)
    }

    @Test("Reports nothing after stop")
    func stop() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        fixture.watcher.stop()
        try fixture.overwrite("late")
        try fixture.replace("later")
        try await fixture.settle()
        #expect(fixture.reports.isEmpty)
    }
}
