import Foundation
@testable import StatusBar
import Testing

// MARK: - PluginsSyncCoalescingTests

@MainActor
struct PluginsSyncCoalescingTests {
    typealias Env = PluginsSyncEnv

    @Test("A frozen sync requested during an ordinary sync runs on its own, after it")
    func frozenDoesNotJoinOrdinarySync() async throws {
        let env = try Env.make()
        defer { env.cleanup() }
        let id = "com.test.weather"
        try env.client.publish(
            owner: "alice", repo: "weather", tag: "1.0.0",
            zip: PluginArchiveTestSupport.makePluginZip(id: id, folder: "x")
        )
        try env.write(manifest: [PluginsManifestEntry(source: "github:alice/weather", version: "1.0.0")])

        let gate = AsyncGate()
        env.client.onFetch { _ in await gate.wait() }
        let manager = env.manager
        let ordinary = Task { try await manager.sync() }
        while env.client.requests.isEmpty {
            await Task.yield()
        }
        let frozen = Task { try await manager.sync(frozen: true) }
        await Task.yield()
        await gate.open()

        let ordinaryResult = try await ordinary.value
        let frozenResult = try await frozen.value
        #expect(ordinaryResult.installed == [id])
        // Had it joined, it would report the ordinary sync's install. It ran from the lock the
        // ordinary sync wrote, so the plugin is already in place.
        #expect(frozenResult.installed.isEmpty)
        #expect(frozenResult.skipped == [id])
    }

}

// MARK: - AsyncGate

/// Holds callers until `open()`.
actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}
