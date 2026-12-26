@testable import StatusBar
import StatusBarKit
import Testing

// MARK: - GraphDataPointsTests

/// Serialized because every test changes `PreferencesModel.shared.graphDataPoints` and the
/// graph's update interval.
@MainActor
@Suite(.serialized)
struct GraphDataPointsTests {

    enum Graph: CaseIterable {
        case cpu
        case memory

        @MainActor
        var settings: any WidgetConfigProvider {
            switch self {
            case .cpu: CPUGraphSettings.shared
            case .memory: MemoryGraphSettings.shared
            }
        }
    }

    /// The parts of a graph widget the tests drive.
    @MainActor
    private struct Driver {
        let start: () -> Void
        let stop: () -> Void
        let update: () -> Void
        let values: () -> [Double]

        init(_ graph: Graph) {
            switch graph {
            case .cpu:
                let widget = CPUGraphWidget()
                start = widget.start
                stop = widget.stop
                update = widget.update
                values = { widget.graphValues }
            case .memory:
                let widget = MemoryGraphWidget()
                start = widget.start
                stop = widget.stop
                update = widget.update
                values = { widget.graphValues }
            }
        }

        func update(times: Int) {
            for _ in 0 ..< times {
                update()
            }
        }

        /// Waits for the widget to react to a changed setting.
        func waitForCount(_ count: Int) async throws {
            for _ in 0 ..< 100 where values().count != count {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    /// Runs `body` with a started widget, then restores the shared settings.
    ///
    /// Only `body` adds points: on a busy Mac the widget's own timer could fire before the widget
    /// reacts to a changed setting, and push out a point the test expects to keep.
    private func withWidget(
        _ graph: Graph, dataPoints: Int, _ body: (Driver) async throws -> Void
    ) async rethrows {
        let prefs = PreferencesModel.shared
        let original = prefs.graphDataPoints
        prefs.graphDataPoints = dataPoints
        // applyConfig, unlike setting the property, never asks for the config file to be written.
        let settings = graph.settings
        let originalInterval = settings.exportConfig().filter { $0.key == "updateInterval" }
        settings.applyConfig(["updateInterval": .double(3_600)])
        let driver = Driver(graph)
        driver.start()
        defer {
            driver.stop()
            prefs.graphDataPoints = original
            settings.applyConfig(originalInterval)
        }
        try await body(driver)
    }

    @Test("Graph keeps as many points as the setting says", arguments: Graph.allCases, [20, 65, 100])
    func usesSetting(graph: Graph, dataPoints: Int) async {
        await withWidget(graph, dataPoints: dataPoints) { driver in
            driver.update(times: 120)
            #expect(driver.values().count == dataPoints)
        }
    }

    @Test("Raising the setting while running keeps the history and lets it grow", arguments: Graph.allCases)
    func raiseWhileRunning(graph: Graph) async throws {
        try await withWidget(graph, dataPoints: 30) { driver in
            driver.update(times: 40)
            let before = driver.values()

            PreferencesModel.shared.graphDataPoints = 65
            // The number of points does not change yet, so there is nothing to poll for.
            try await Task.sleep(for: .milliseconds(50))
            #expect(Array(driver.values().prefix(before.count)) == before)

            driver.update(times: 100)
            #expect(driver.values().count == 65)
        }
    }

    @Test("Lowering the setting while running drops the oldest points at once", arguments: Graph.allCases)
    func lowerWhileRunning(graph: Graph) async throws {
        try await withWidget(graph, dataPoints: 65) { driver in
            driver.update(times: 80)
            let before = driver.values()

            PreferencesModel.shared.graphDataPoints = 20
            try await driver.waitForCount(20)
            #expect(driver.values() == Array(before.suffix(20)))
        }
    }

    @Test("A setting changed while the widget is stopped applies on start", arguments: Graph.allCases)
    func changeWhileStopped(graph: Graph) async {
        await withWidget(graph, dataPoints: 65) { driver in
            driver.update(times: 80)
            driver.stop()
            PreferencesModel.shared.graphDataPoints = 20
            driver.start()
            #expect(driver.values().count == 20)
        }
    }

    @Test("An out-of-range setting is limited instead of crashing", arguments: Graph.allCases, [
        (Int.min, 2), (-1, 2), (0, 2), (1, 2), (Int.max, 1_000),
    ])
    func limitsOutOfRange(graph: Graph, setting: (dataPoints: Int, expected: Int)) async {
        await withWidget(graph, dataPoints: setting.dataPoints) { driver in
            driver.update(times: 1_010)
            #expect(driver.values().count == setting.expected)
        }
    }

    @Test("A resized buffer keeps the newest points in order", arguments: [
        (2, [4, 5]), (3, [3, 4, 5]), (5, [1, 2, 3, 4, 5]), (8, [1, 2, 3, 4, 5]),
    ] as [(Int, [Double])])
    func keepsNewestHistory(dataPoints: Int, expected: [Double]) {
        let buffer = GraphDataBuffer(dataPoints: dataPoints, history: [1, 2, 3, 4, 5])
        #expect(buffer.values() == expected)

        buffer.push(6)
        #expect(buffer.values() == Array((expected + [6]).suffix(dataPoints)))
    }
}
