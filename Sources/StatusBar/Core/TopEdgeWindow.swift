import AppKit

/// An invisible strip along the top edge of a screen. It calls `onRest` when the pointer stays there
/// for the auto-hide dwell time. macOS does the tracking, so moving the pointer elsewhere does not
/// wake the app.
final class TopEdgeWindow: NSPanel {
    private let onRest: () -> Void
    private var dwellTimer: Timer?

    init(screenFrame: NSRect, onRest: @escaping () -> Void) {
        self.onRest = onRest
        let height: CGFloat = 2
        super.init(
            contentRect: NSRect(
                x: screenFrame.minX, y: screenFrame.maxY - height, width: screenFrame.width, height: height
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        // Above the bar and other windows at the top edge, which would block the tracking
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        // Clicks go through to the menu bar. The tracking area still works.
        ignoresMouseEvents = true
        contentView?.addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        dwellTimer?.invalidate()
        let dwellTime = PreferencesModel.shared.autoHideDwellTime
        dwellTimer = Timer.scheduledTimer(withTimeInterval: dwellTime, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.onRest()
            }
        }
    }

    override func mouseExited(with event: NSEvent) {
        dwellTimer?.invalidate()
    }
}
