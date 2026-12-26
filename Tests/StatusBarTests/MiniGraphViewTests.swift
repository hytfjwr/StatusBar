import AppKit
import Observation
@testable import StatusBar
import Testing

@MainActor
struct MiniGraphViewTests {
    @Observable
    final class Source {
        var values = [0, 0.5]
    }

    @Test("A new value redraws the graph and changes what VoiceOver reads")
    func newValueUpdatesGraph() {
        let source = Source()
        let graph = MiniGraphLayerView(label: "CPU Usage") { (source.values, .red) }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 40, height: 20),
            styleMask: .borderless,
            backing: .buffered,
            defer: true
        )
        window.contentView = graph
        window.layoutIfNeeded()
        #expect(graph.line.path?.boundingBox.maxY == 10)

        source.values = [0, 1]
        window.layoutIfNeeded()

        #expect(graph.line.path?.boundingBox.maxY == 20)
        #expect(graph.accessibilityValue() as? String == "100%")
    }
}
