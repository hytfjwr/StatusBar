import Combine
import StatusBarKit
import SwiftUI

// MARK: - CPUEvent

enum CPUEvent {
    static let updated = "cpu_updated"
    static let high = "cpu_high"
}

extension IPCEventEnvelope {
    static func cpuUpdated(percent: Int) -> Self {
        IPCEventEnvelope(
            event: CPUEvent.updated,
            payload: .object(["percent": .number(Double(percent))])
        )
    }

    static func cpuHigh(usagePercent: Int, threshold: Int, sustainedSeconds: Int) -> Self {
        IPCEventEnvelope(
            event: CPUEvent.high,
            payload: .object([
                "usagePercent": .number(Double(usagePercent)),
                "threshold": .number(Double(threshold)),
                "sustainedSeconds": .number(Double(sustainedSeconds)),
            ])
        )
    }
}

// MARK: - CPUGraphSettings

@MainActor
@Observable
final class CPUGraphSettings: WidgetConfigProvider {
    static let shared = CPUGraphSettings()

    let configID = "cpuGraph"
    private var suppressWrite = false

    static let defaultThresholds: [ThresholdEntry] = [
        ThresholdEntry(above: 0.60, hex: 0xFF9F0A), // yellow
        ThresholdEntry(above: 0.85, hex: 0xFF3B30), // red
    ]

    var updateInterval: Double {
        didSet { notifyIfLive() }
    }

    var displayMode: GraphDisplayMode {
        didSet { notifyIfLive() }
    }

    var thresholds: [ThresholdEntry] {
        didSet { notifyIfLive() }
    }

    private init() {
        let cfg = WidgetConfigRegistry.shared.values(for: "cpuGraph")
        updateInterval = cfg?["updateInterval"]?.doubleValue ?? 2.0
        displayMode = cfg?["displayMode"]?.stringValue
            .flatMap(GraphDisplayMode.init(rawValue:)) ?? .graphOnly
        let decoded = cfg?["thresholds"]?.stringValue
            .map([ThresholdEntry].decoded(from:)) ?? []
        thresholds = decoded.isEmpty ? Self.defaultThresholds : decoded
        WidgetConfigRegistry.shared.register(self)
    }

    func exportConfig() -> [String: ConfigValue] {
        [
            "updateInterval": .double(updateInterval),
            "displayMode": .string(displayMode.rawValue),
            "thresholds": .string(thresholds.encoded()),
        ]
    }

    func applyConfig(_ values: [String: ConfigValue]) {
        suppressWrite = true
        defer { suppressWrite = false }
        if let v = values["updateInterval"]?.doubleValue {
            updateInterval = v
        }
        if let v = values["displayMode"]?.stringValue {
            displayMode = GraphDisplayMode(rawValue: v) ?? displayMode
        }
        if let v = values["thresholds"]?.stringValue {
            let decoded = [ThresholdEntry].decoded(from: v)
            thresholds = decoded.isEmpty ? Self.defaultThresholds : decoded
        }
    }

    private func notifyIfLive() {
        if !suppressWrite {
            WidgetConfigRegistry.shared.notifySettingsChanged()
        }
    }
}

// MARK: - CPUGraphWidget

@MainActor
@Observable
final class CPUGraphWidget: StatusBarWidget, EventEmitting {
    let id = "cpu-graph"
    let position: WidgetPosition = .right
    let updateInterval: TimeInterval? = 2
    var sfSymbolName: String {
        "cpu"
    }

    private var timer: AnyCancellable?
    private var buffer = GraphDataBuffer(dataPoints: PreferencesModel.shared.graphDataPoints)
    private let service = SystemMonitorService.shared
    private(set) var graphValues: [Double] = []
    private var isRunning = false

    private var popupPanel: PopupPanel?
    private var popupCores: [Double] = []
    private var popupProcesses: [ProcessInfoService.ProcessSample] = []
    private var processFetchInFlight = false
    private var processFetchCompleted = false

    func start() {
        isRunning = true
        applyDataPoints()
        restartTimer()
        observeDataPoints()
        observeTimerSettings()
        observeRenderSettings()
    }

    func stop() {
        isRunning = false
        timer?.cancel()
        popupPanel?.hidePopup()
    }

    var hasSettings: Bool {
        true
    }

    var preferredSettingsSize: CGSize? {
        CGSize(width: 400, height: 400)
    }

    func settingsBody() -> some View {
        CPUGraphWidgetSettings()
    }

    private func restartTimer() {
        timer?.cancel()
        let interval = CPUGraphSettings.shared.updateInterval
        timer = Timer.publish(every: interval, tolerance: interval * 0.1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.update() }
    }

    /// Resizes the graph to the current setting, keeping the newest points that fit.
    private func applyDataPoints() {
        buffer = GraphDataBuffer(dataPoints: PreferencesModel.shared.graphDataPoints, history: graphValues)
        graphValues = buffer.values()
    }

    private func observeDataPoints() {
        withObservationTracking {
            _ = PreferencesModel.shared.graphDataPoints
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isRunning else {
                    return
                }
                self.applyDataPoints()
                self.observeDataPoints()
            }
        }
    }

    private func observeTimerSettings() {
        withObservationTracking {
            _ = CPUGraphSettings.shared.updateInterval
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isRunning else {
                    return
                }
                self.restartTimer()
                self.observeTimerSettings()
            }
        }
    }

    private func observeRenderSettings() {
        withObservationTracking {
            _ = CPUGraphSettings.shared.displayMode
            _ = CPUGraphSettings.shared.thresholds
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isRunning else {
                    return
                }
                self.observeRenderSettings()
            }
        }
    }

    func update() {
        let usage = service.cpuUsage()
        buffer.push(usage)
        withAnimation(.numericTransition) {
            graphValues = buffer.values()
        }
        emitRaw(.cpuUpdated(percent: Int(usage * 100)))
        if popupPanel?.isVisible == true {
            refreshPopupData()
        }
    }

    private var latestUsagePercent: Int {
        Int((graphValues.last ?? 0) * 100)
    }

    func body() -> some View {
        let settings = CPUGraphSettings.shared
        let activeColor = settings.thresholds.resolveColor(
            for: graphValues.last ?? 0,
            fallback: Theme.cpuGraph
        )

        HStack(spacing: 4) {
            if settings.displayMode != .numericOnly {
                MiniGraphView(
                    values: graphValues,
                    strokeColor: activeColor,
                    fillColor: activeColor.opacity(0.08)
                )
            }
            if settings.displayMode != .graphOnly {
                Text("\(latestUsagePercent)%")
                    .font(Theme.monoFont)
                    .foregroundStyle(activeColor)
                    .frame(minWidth: 32, alignment: .trailing)
                    .contentTransition(.numericText())
            }
        }
        .onTapGesture { [weak self] in
            self?.togglePopup()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("CPU Usage")
        .accessibilityValue("\(latestUsagePercent)%")
    }

    // MARK: - Popup

    private func togglePopup() {
        if popupPanel?.isVisible == true {
            popupPanel?.hidePopup()
        } else {
            showPopup()
        }
    }

    private func showPopup() {
        if popupPanel == nil {
            popupPanel = PopupPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300))
        }

        guard let (barFrame, screen) = PopupPanel.barTriggerFrame() else {
            return
        }

        refreshPopupData()
        popupPanel?.showPopup(relativeTo: barFrame, on: screen, content: makePopupContent())
    }

    private func refreshPopupData() {
        popupCores = service.perCoreUsage()
        refreshPopup()

        guard !processFetchInFlight else {
            return
        }
        processFetchInFlight = true
        Task { [weak self] in
            let samples = await ProcessInfoService.sample(sortedBy: .cpu)
            guard let self else {
                return
            }
            processFetchInFlight = false
            processFetchCompleted = true
            popupProcesses = ProcessInfoService.topByCPU(samples)
            refreshPopup()
        }
    }

    private func refreshPopup() {
        guard let panel = popupPanel, panel.isVisible else {
            return
        }
        panel.updateContent(makePopupContent())
        panel.resizeToFitContent()
    }

    private func makePopupContent() -> CPUPopupContent {
        CPUPopupContent(
            totalUsage: graphValues.last ?? 0,
            cores: popupCores,
            processes: popupProcesses,
            processesLoaded: processFetchCompleted,
            onOpenActivityMonitor: { [weak self] in
                NSWorkspace.shared.open(
                    URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
                )
                self?.popupPanel?.hidePopup()
            }
        )
    }
}

// MARK: - CPUPopupContent

private struct CPUPopupContent: View {
    let totalUsage: Double
    let cores: [Double]
    let processes: [ProcessInfoService.ProcessSample]
    let processesLoaded: Bool
    let onOpenActivityMonitor: () -> Void

    private func usageColor(_ fraction: Double) -> Color {
        if fraction >= 0.85 {
            return Theme.red
        }
        if fraction >= 0.60 {
            return Theme.yellow
        }
        return Theme.green
    }

    private var coreColumns: [GridItem] {
        [GridItem(.flexible()), GridItem(.flexible())]
    }

    var body: some View {
        VStack(spacing: 0) {
            PopupSectionHeader("CPU")

            VStack(spacing: 6) {
                UsageBarRow(
                    label: "Total",
                    fraction: totalUsage,
                    color: usageColor(totalUsage),
                    valueText: "\(Int(totalUsage * 100))%"
                )

                LazyVGrid(columns: coreColumns, spacing: 6) {
                    ForEach(Array(cores.enumerated()), id: \.offset) { index, usage in
                        UsageBarRow(
                            label: "\(index)",
                            fraction: usage,
                            color: usageColor(usage),
                            valueText: "\(Int(usage * 100))%"
                        )
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 8)

            PopupDivider()
            PopupSectionHeader("Top Processes")

            if processes.isEmpty {
                PopupEmptyState(icon: "cpu", message: processesLoaded ? "Unavailable" : "Loading…")
            } else {
                VStack(spacing: 2) {
                    ForEach(processes) { process in
                        ProcessRow(
                            name: process.name,
                            valueText: String(format: "%.1f%%", process.cpuPercent),
                            valueColor: usageColor(process.cpuPercent / 100)
                        )
                    }
                }
                .padding(.horizontal, 6)
            }

            PopupDivider()
            PopupRow(icon: "chart.bar.xaxis", label: "Open Activity Monitor") {
                onOpenActivityMonitor()
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
        .frame(width: 300)
    }
}

// MARK: - MiniGraphView

struct MiniGraphView: View {
    let values: [Double]
    let strokeColor: Color
    let fillColor: Color

    var body: some View {
        Canvas { context, size in
            guard values.count >= 2 else {
                return
            }

            let stepX = size.width / CGFloat(max(values.count - 1, 1))
            var path = Path()

            for (i, value) in values.enumerated() {
                let x = CGFloat(i) * stepX
                let y = size.height * (1 - CGFloat(value))
                if i == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }

            // Stroke
            context.stroke(path, with: .color(strokeColor), lineWidth: 1.2)

            // Fill
            var fillPath = path
            fillPath.addLine(to: CGPoint(x: CGFloat(values.count - 1) * stepX, y: size.height))
            fillPath.addLine(to: CGPoint(x: 0, y: size.height))
            fillPath.closeSubpath()
            context.fill(fillPath, with: .color(fillColor))
        }
        .frame(width: Theme.graphWidth, height: Theme.graphHeight)
    }
}
