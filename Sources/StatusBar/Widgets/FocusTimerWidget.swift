import Combine
import StatusBarKit
import SwiftUI

// MARK: - FocusTimerEvent

enum FocusTimerEvent {
    static let started = "focus_timer_started"
    static let stopped = "focus_timer_stopped"
    static let completed = "focus_timer_completed"
}

extension IPCEventEnvelope {
    static func focusTimerStarted(mode: String, durationSeconds: Int) -> Self {
        IPCEventEnvelope(
            event: FocusTimerEvent.started,
            payload: .object([
                "mode": .string(mode),
                "durationSeconds": .number(Double(durationSeconds)),
            ])
        )
    }

    static func focusTimerStopped() -> Self {
        IPCEventEnvelope(event: FocusTimerEvent.stopped)
    }

    static func focusTimerCompleted(mode: String) -> Self {
        IPCEventEnvelope(
            event: FocusTimerEvent.completed,
            payload: .object(["mode": .string(mode)])
        )
    }
}

// MARK: - FocusTimerWidget

@MainActor
@Observable
final class FocusTimerWidget: StatusBarWidget, EventEmitting {
    let id = "focus-timer"
    let position: WidgetPosition = .right
    let updateInterval: TimeInterval? = 2
    var sfSymbolName: String {
        "timer"
    }

    private var timer: AnyCancellable?
    private var popupPanel: PopupPanel?

    enum TimerState {
        case idle
        case running(mode: String, endTime: Date)
        case completed(at: Date)
    }

    /// Semantic tint of the bar label. Resolved to a `Theme` color at render time so it
    /// follows the system appearance and color preferences instead of freezing a value.
    enum DisplayTint {
        case idle
        case active
        case warning
        case done
    }

    private var state: TimerState = .idle
    private var displayText = "--:--"
    private var displayTint: DisplayTint = .idle
    private var bounceCounter = 0
    private var showCustomSlider = false
    private var customMinutes: Double = 25

    // MARK: - UserDefaults Keys

    private enum Keys {
        static let mode = "focusTimer.mode"
        static let endTime = "focusTimer.endTime"
        static let customMinutes = "focusTimer.customMinutes"
    }

    func start() {
        restoreState()
    }

    private func startTickTimer() {
        guard timer == nil else {
            return
        }
        timer = Timer.publish(every: 1, tolerance: 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.update() }
    }

    func stop() {
        timer?.cancel()
        popupPanel?.hidePopup()
    }

    func startTimer(mode: String, duration: TimeInterval) {
        let endTime = Date().addingTimeInterval(duration)
        state = .running(mode: mode, endTime: endTime)
        bounceCounter += 1
        NSSound(named: "Tink")?.play()
        startTickTimer()
        update()
        refreshPopup()
        saveState(mode: mode, endTime: endTime)
        emit(.focusTimerStarted(mode: mode, durationSeconds: Int(duration)))
    }

    func stopTimer() {
        timer?.cancel()
        timer = nil
        state = .idle
        displayText = "--:--"
        displayTint = .idle
        NSSound(named: "Purr")?.play()
        refreshPopup()
        clearSavedState()
        emit(.focusTimerStopped())
    }

    func toggleCustomSlider() {
        showCustomSlider.toggle()
        NSSound(named: "Pop")?.play()
        refreshPopup()
    }

    func setCustomMinutes(_ value: Double) {
        customMinutes = value
        UserDefaults.standard.set(value, forKey: Keys.customMinutes)
    }

    // MARK: - State Persistence

    private func saveState(mode: String, endTime: Date) {
        let defaults = UserDefaults.standard
        defaults.set(mode, forKey: Keys.mode)
        defaults.set(endTime.timeIntervalSince1970, forKey: Keys.endTime)
    }

    private func clearSavedState() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Keys.mode)
        defaults.removeObject(forKey: Keys.endTime)
    }

    private func restoreState() {
        let defaults = UserDefaults.standard

        // Always restore custom minutes preference
        if defaults.object(forKey: Keys.customMinutes) != nil {
            customMinutes = defaults.double(forKey: Keys.customMinutes)
        }

        // Restore running timer if present
        guard let mode = defaults.string(forKey: Keys.mode) else {
            return
        }
        let endTimeInterval = defaults.double(forKey: Keys.endTime)
        guard endTimeInterval > 0 else {
            return
        }

        let endTime = Date(timeIntervalSince1970: endTimeInterval)
        let remaining = endTime.timeIntervalSinceNow

        if remaining > 0 {
            // Timer still running — resume countdown
            state = .running(mode: mode, endTime: endTime)
            startTickTimer()
            update()
        } else {
            // Timer already expired — show completion briefly
            state = .completed(at: Date())
            displayText = "Done"
            displayTint = .done
            startTickTimer()
            clearSavedState()
        }
    }

    private func refreshPopup() {
        popupPanel?.updateContent(makePopupContent())
        popupPanel?.resizeToFitContent()
    }

    private func makePopupContent() -> FocusTimerPopupContent {
        FocusTimerPopupContent(
            widget: self,
            showCustomSlider: showCustomSlider,
            customMinutes: customMinutes
        )
    }

    private func update() {
        switch state {
        case .idle:
            displayText = "--:--"
            displayTint = .idle

        case let .running(mode, endTime):
            let remaining = endTime.timeIntervalSinceNow
            if remaining <= 0 {
                state = .completed(at: Date())
                displayText = "Done"
                displayTint = .done
                NSSound(named: "Glass")?.play()
                clearSavedState()
                emit(.focusTimerCompleted(mode: mode))
                return
            }

            let minutes = Int(remaining) / 60
            let seconds = Int(remaining) % 60
            displayText = String(format: "%02d:%02d", minutes, seconds)

            if remaining <= 300 {
                displayTint = .warning
            } else {
                displayTint = .active
            }

        case let .completed(at):
            if Date().timeIntervalSince(at) >= 3 {
                timer?.cancel()
                timer = nil
                state = .idle
                displayText = "--:--"
                displayTint = .idle
            }
        }
    }

    private var displayColor: Color {
        switch displayTint {
        case .active: Theme.primary
        case .done: Theme.green
        case .idle: Theme.secondary
        case .warning: Theme.yellow
        }
    }

    private var accessibilityTimerValue: String {
        switch state {
        case .idle: "Idle"
        case .running: displayText
        case .completed: "Done"
        }
    }

    func body() -> some View {
        HStack(spacing: 5) {
            Image(systemName: timerSFSymbol)
                .font(Theme.sfIconFont)
                .foregroundColor(displayColor)
                .symbolRenderingMode(.hierarchical)
                .symbolEffect(.bounce, value: bounceCounter)
            Text(displayText)
                .font(Theme.monoFont)
                .foregroundColor(displayColor)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture { [weak self] in
            self?.togglePopup()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Focus Timer")
        .accessibilityValue(accessibilityTimerValue)
    }

    private var timerSFSymbol: String {
        switch state {
        case .idle: "timer"
        case .running: "timer"
        case .completed: "checkmark.circle.fill"
        }
    }

    private func togglePopup() {
        if popupPanel?.isVisible == true {
            popupPanel?.hidePopup()
        } else {
            showPopup()
        }
    }

    private func showPopup() {
        if popupPanel == nil {
            popupPanel = PopupPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200))
        }

        guard let (barFrame, screen) = PopupPanel.barTriggerFrame(width: 80) else {
            return
        }

        popupPanel?.showPopup(relativeTo: barFrame, on: screen, content: makePopupContent())
    }
}

// MARK: - FocusTimerPopupContent

struct FocusTimerPopupContent: View {
    weak var widget: FocusTimerWidget?
    let showCustomSlider: Bool
    let customMinutes: Double

    @State
    private var rippleTrigger = 0
    @State
    private var sliderValue: Double

    init(widget: FocusTimerWidget, showCustomSlider: Bool, customMinutes: Double) {
        self.widget = widget
        self.showCustomSlider = showCustomSlider
        self.customMinutes = customMinutes
        _sliderValue = State(initialValue: customMinutes)
    }

    var body: some View {
        VStack(spacing: 0) {
            PopupSectionHeader("Presets")

            VStack(spacing: 2) {
                PopupRow(icon: "laptopcomputer", iconColor: .blue, label: "Coding") {
                    Text("50 min")
                        .font(.system(size: 11, weight: .regular, design: .rounded).monospacedDigit())
                        .foregroundStyle(.tertiary)
                } action: {
                    widget?.startTimer(mode: "Coding", duration: 3_000)
                }
                PopupRow(icon: "eye", iconColor: .cyan, label: "Review") {
                    Text("20 min")
                        .font(.system(size: 11, weight: .regular, design: .rounded).monospacedDigit())
                        .foregroundStyle(.tertiary)
                } action: {
                    widget?.startTimer(mode: "Review", duration: 1_200)
                }
                PopupRow(icon: "cup.and.saucer.fill", iconColor: .green, label: "Break") {
                    Text("10 min")
                        .font(.system(size: 11, weight: .regular, design: .rounded).monospacedDigit())
                        .foregroundStyle(.tertiary)
                } action: {
                    widget?.startTimer(mode: "Break", duration: 600)
                }
                PopupRow(
                    icon: "slider.horizontal.3",
                    iconColor: .purple,
                    label: "Custom"
                ) {
                    Image(systemName: showCustomSlider ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                } action: {
                    widget?.toggleCustomSlider()
                }

                // Custom slider
                if showCustomSlider {
                    VStack(spacing: 8) {
                        HStack {
                            Text("\(Int(sliderValue)) min")
                                .font(.system(size: 13, weight: .semibold, design: .rounded).monospacedDigit())
                                .foregroundColor(.purple)
                            Spacer()
                        }

                        Slider(value: $sliderValue, in: 1 ... 120, step: 1)
                            .tint(.purple)
                            .onChange(of: sliderValue) { _, newValue in
                                widget?.setCustomMinutes(newValue)
                            }

                        HStack {
                            Text("1 min")
                                .font(.system(size: 10, design: .rounded))
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Text("120 min")
                                .font(.system(size: 10, design: .rounded))
                                .foregroundStyle(.tertiary)
                        }

                        Button {
                            rippleTrigger += 1
                            widget?.startTimer(mode: "Custom", duration: sliderValue * 60)
                        } label: {
                            Text("Start")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 6))
                        }
                        .buttonStyle(ScalePressButtonStyle())
                        .modifier(RippleEffect(trigger: rippleTrigger, color: .purple))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
            }
            .padding(.horizontal, 6)

            PopupDivider()

            VStack(spacing: 2) {
                PopupRow(icon: "stop.fill", iconColor: Theme.red, label: "Stop Timer") {
                    widget?.stopTimer()
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
        .frame(width: 230)
    }
}

// MARK: - ScalePressButtonStyle

private struct ScalePressButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .animation(.spring(duration: 0.2, bounce: 0.4), value: configuration.isPressed)
    }
}

// MARK: - RippleEffect

private struct RippleEffect: ViewModifier {
    var trigger: Int
    var color: Color

    func body(content: Content) -> some View {
        content
            .keyframeAnimator(initialValue: Ripple(), trigger: trigger) { content, value in
                content.overlay {
                    ZStack {
                        Circle()
                            .stroke(color.opacity(value.opacity1), lineWidth: 2)
                            .scaleEffect(value.scale1)
                        Circle()
                            .stroke(color.opacity(value.opacity2), lineWidth: 1.5)
                            .scaleEffect(value.scale2)
                    }
                    .allowsHitTesting(false)
                }
            } keyframes: { _ in
                KeyframeTrack(\.scale1) {
                    CubicKeyframe(2.5, duration: 0.6)
                }
                KeyframeTrack(\.opacity1) {
                    CubicKeyframe(0.6, duration: 0.05)
                    CubicKeyframe(0, duration: 0.55)
                }
                KeyframeTrack(\.scale2) {
                    LinearKeyframe(0, duration: 0.12)
                    CubicKeyframe(2.0, duration: 0.55)
                }
                KeyframeTrack(\.opacity2) {
                    LinearKeyframe(0, duration: 0.12)
                    CubicKeyframe(0.4, duration: 0.05)
                    CubicKeyframe(0, duration: 0.5)
                }
            }
    }

    private struct Ripple {
        var scale1: CGFloat = 0
        var opacity1: Double = 0
        var scale2: CGFloat = 0
        var opacity2: Double = 0
    }
}
