@testable import StatusBar
import SwiftUI
import Testing

@MainActor
struct SliderValueDigitsTests {
    private final class Setting {
        var value = 0.0
    }

    /// The inputs are what SwiftUI's slider gives at these positions with a step of 0.05.
    @Test("A slider stores the digits its label shows", arguments: [
        (0.15000000000000002, 0.15),
        (0.6000000000000001, 0.6),
        (0.9500000000000001, 0.95),
        (0.5, 0.5),
    ])
    func storesShownDigits(fromSlider: Double, shown: Double) {
        let setting = Setting()
        let slider = Binding(get: { setting.value }, set: { setting.value = $0 })

        slider.rounded(toFractionDigits: 2).wrappedValue = fromSlider

        #expect(setting.value == shown)
    }
}
