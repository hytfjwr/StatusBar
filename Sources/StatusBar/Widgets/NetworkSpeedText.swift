import AppKit
import SwiftUI

// MARK: - NetworkSpeedText

struct NetworkSpeedText: NSViewRepresentable {
    let speeds: @MainActor () -> (upload: String, download: String)

    func makeNSView(context: Context) -> NetworkSpeedTextView {
        NetworkSpeedTextView(speeds: speeds)
    }

    func updateNSView(_ view: NetworkSpeedTextView, context: Context) {}
}

// MARK: - NetworkSpeedTextView

final class NetworkSpeedTextView: NSView {
    private let speeds: @MainActor () -> (upload: String, download: String)

    init(speeds: @escaping @MainActor () -> (upload: String, download: String)) {
        self.speeds = speeds
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel("Network")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Together with the colors in `draw(_:)`, this matches SwiftUI's `.secondary` text on glass.
    override var allowsVibrancy: Bool {
        true
    }

    /// AppKit runs this again when an observable value read here changes, so a new speed needs
    /// no SwiftUI update, which would redraw the whole bar.
    override func draw(_ dirtyRect: NSRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .right
        paragraph.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: PreferencesModel.shared.smallFontSize, weight: .regular),
            .foregroundColor: AppearanceService.shared.isDark
                ? NSColor(white: 1, alpha: 0.3)
                : NSColor(white: 0, alpha: 0.4),
            .paragraphStyle: paragraph,
        ]
        let (upload, download) = speeds()
        for (text, bottom) in [(upload, bounds.midY), (download, bounds.minY)] {
            let line = NSAttributedString(string: text, attributes: attributes)
            let size = line.size()
            // SwiftUI starts text on a whole pixel.
            let roundingGap = backingAlignedRect(NSRect(origin: .zero, size: size), options: .alignAllEdgesOutward)
                .width - size.width
            line.draw(in: NSRect(x: 0, y: bottom, width: bounds.width - roundingGap, height: size.height))
        }
    }

    override func accessibilityValue() -> Any? {
        let (upload, download) = speeds()
        return "Upload \(upload) Download \(download)"
    }
}
