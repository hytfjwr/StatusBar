import Foundation
@testable import StatusBar
import Testing

// MARK: - PluginsManifestWatchTests

/// External edits to plugins.yml as `PluginsManifestStore` reports them, on real files in a temp
/// directory. How the watching itself behaves is covered by `FileChangeWatcherTests`.
@MainActor
struct PluginsManifestWatchTests {
    /// A watching store whose `onExternalEdit` reloads, as `PluginsManager` does.
    @MainActor
    private final class Fixture {
        let store: PluginsManifestStore
        private(set) var edits = 0
        private let temp = PluginTestSupport.makeTempDir()

        init(initial: String = Fixture.yaml("1.0.0")) throws {
            store = PluginsManifestStore(
                manifestURL: temp.url.appendingPathComponent("plugins.yml"),
                lockURL: temp.url.appendingPathComponent("plugins-lock.yml")
            )
            try Data(initial.utf8).write(to: store.manifestURL)
            store.load()
            store.onExternalEdit = { [weak self] in
                self?.edits += 1
                try? self?.store.reload()
            }
            store.startWatching()
        }

        nonisolated static func yaml(_ version: String) -> String {
            "plugins:\n  - source: github:bob/clock\n    version: \(version)\n"
        }

        /// Same inode, new contents: what `cat new.yml > plugins.yml` does.
        func overwrite(version: String) throws {
            let handle = try FileHandle(forWritingTo: store.manifestURL)
            try handle.truncate(atOffset: 0)
            try handle.write(contentsOf: Data(Self.yaml(version).utf8))
            try handle.close()
        }

        /// New inode renamed into place: what `mv new.yml plugins.yml` does.
        func replace(version: String) throws {
            let newURL = temp.url.appendingPathComponent("new.yml")
            try Data(Self.yaml(version).utf8).write(to: newURL)
            #expect(rename(newURL.path, store.manifestURL.path) == 0)
        }

        func waitForManifest(version: String) async throws -> Bool {
            for _ in 0 ..< 300 {
                if store.currentManifest.plugins.map(\.version) == [version] {
                    return true
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            return false
        }

        /// Long enough for a pending event and its debounce to be delivered.
        func settle() async throws {
            try await Task.sleep(for: .milliseconds(600))
        }

        func tearDown() {
            store.stopWatching()
            temp.cleanup()
        }
    }

    @Test("Reports plugins.yml overwritten in place, every time")
    func overwriteInPlace() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.overwrite(version: "2.0.0")
        #expect(try await fixture.waitForManifest(version: "2.0.0"))
        try fixture.overwrite(version: "3.0.0")
        #expect(try await fixture.waitForManifest(version: "3.0.0"))
    }

    @Test("Reports plugins.yml replaced by rename, and later overwrites of the new file")
    func replaceThenOverwrite() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try fixture.replace(version: "2.0.0")
        #expect(try await fixture.waitForManifest(version: "2.0.0"))
        try fixture.overwrite(version: "3.0.0")
        #expect(try await fixture.waitForManifest(version: "3.0.0"))
    }

    @Test("Does not report a deleted plugins.yml, but reports it once it is created again")
    func deleteAndRecreate() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        try FileManager.default.removeItem(at: fixture.store.manifestURL)
        try await fixture.settle()
        #expect(fixture.edits == 0)
        #expect(fixture.store.currentManifest.plugins.map(\.version) == ["1.0.0"])

        try Data(Fixture.yaml("2.0.0").utf8).write(to: fixture.store.manifestURL)
        #expect(try await fixture.waitForManifest(version: "2.0.0"))
    }

    @Test("Does not report the app's own writes, but reports an overwrite of the file it wrote")
    func ownWrites() async throws {
        let fixture = try Fixture()
        defer { fixture.tearDown() }

        for version in ["2.0.0", "3.0.0"] {
            try fixture.store.saveManifest(PluginsManifest(plugins: [
                PluginsManifestEntry(source: "github:bob/clock", version: version),
            ]))
            try fixture.store.saveLock(PluginsLock())
            try await fixture.settle()
        }
        #expect(fixture.edits == 0)

        try fixture.overwrite(version: "4.0.0")
        #expect(try await fixture.waitForManifest(version: "4.0.0"))
    }

    @Test("Does not report a plugins.yml that could not be read at startup until it is edited")
    func unreadableAtStartup() async throws {
        let fixture = try Fixture(initial: "plugins: [not-a-list")
        defer { fixture.tearDown() }

        try await fixture.settle()
        #expect(fixture.edits == 0)

        try fixture.overwrite(version: "2.0.0")
        #expect(try await fixture.waitForManifest(version: "2.0.0"))
    }
}
