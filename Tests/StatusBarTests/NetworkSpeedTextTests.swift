import AppKit
import Observation
@testable import StatusBar
import Testing

@MainActor
struct NetworkSpeedTextTests {
    @Observable
    final class Source {
        var speeds = (upload: "0 kB/s", download: "0 kB/s")
        @ObservationIgnored
        var drawnUploads: [String] = []
    }

    @Test("A new speed redraws the text and changes what VoiceOver reads")
    func newSpeedUpdatesText() {
        let source = Source()
        let text = NetworkSpeedTextView {
            source.drawnUploads.append(source.speeds.upload)
            return source.speeds
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 58, height: 26),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.contentView = text
        CATransaction.flush()

        source.speeds = (upload: "1 kB/s", download: "2 kB/s")
        CATransaction.flush()

        #expect(source.drawnUploads == ["0 kB/s", "1 kB/s"])
        #expect(text.accessibilityValue() as? String == "Upload 1 kB/s Download 2 kB/s")
    }
}
