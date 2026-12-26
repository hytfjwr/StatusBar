import AppKit
@testable import StatusBar
import Testing

@MainActor
struct TopEdgeWindowTests {
    @Test("The bar hides when the pointer rests at the top edge, not when it only passes")
    func restsAtTopEdge() async throws {
        let prefs = PreferencesModel.shared
        let original = prefs.autoHideDwellTime
        prefs.autoHideDwellTime = 0.05
        defer { prefs.autoHideDwellTime = original }

        var rests = 0
        let window = TopEdgeWindow(screenFrame: NSRect(x: 0, y: 0, width: 100, height: 100)) { rests += 1 }
        let event = try #require(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil
        ))

        window.mouseEntered(with: event)
        window.mouseExited(with: event)
        try await Task.sleep(for: .milliseconds(200))
        #expect(rests == 0)

        window.mouseEntered(with: event)
        try await Task.sleep(for: .milliseconds(200))
        #expect(rests == 1)
    }
}
