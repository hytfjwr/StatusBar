import AppKit
import SwiftUI

// MARK: - MiniGraphView

struct MiniGraphView: NSViewRepresentable {
    let label: String
    let graph: @MainActor () -> (values: [Double], color: Color)

    func makeNSView(context: Context) -> MiniGraphLayerView {
        MiniGraphLayerView(label: label, graph: graph)
    }

    func updateNSView(_ view: MiniGraphLayerView, context: Context) {}
}

// MARK: - MiniGraphLayerView

final class MiniGraphLayerView: NSView {
    let line = CAShapeLayer()
    private let area = CAShapeLayer()
    private let graph: @MainActor () -> (values: [Double], color: Color)

    init(label: String, graph: @escaping @MainActor () -> (values: [Double], color: Color)) {
        self.graph = graph
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = true
        line.fillColor = nil
        line.lineWidth = 1.2
        layer?.addSublayer(line)
        layer?.addSublayer(area)

        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// AppKit runs this again when an observable value read here changes, so a new sample needs
    /// no SwiftUI update, which would redraw the whole bar.
    override func layout() {
        super.layout()
        let (values, color) = graph()
        let stepX = bounds.width / CGFloat(max(values.count - 1, 1))
        let points = values.count < 2 ? [] : values.enumerated().map { index, value in
            CGPoint(x: CGFloat(index) * stepX, y: bounds.height * CGFloat(value))
        }
        let linePath = CGMutablePath()
        linePath.addLines(between: points)
        let areaPath = CGMutablePath()
        areaPath.addLines(between: points + [CGPoint(x: bounds.width, y: 0), .zero])

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        line.path = linePath
        line.strokeColor = NSColor(color).cgColor
        area.path = areaPath
        area.fillColor = NSColor(color.opacity(0.08)).cgColor
        for shape in [line, area] {
            shape.contentsScale = window?.backingScaleFactor ?? 1
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func accessibilityValue() -> Any? {
        "\(Int((graph().values.last ?? 0) * 100))%"
    }
}
