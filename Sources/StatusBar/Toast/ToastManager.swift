import AppKit
import StatusBarKit

// MARK: - ToastManager

@MainActor
@Observable
final class ToastManager {
    static let shared = ToastManager()

    private(set) var toasts: [ToastItem] = []
    /// Monotonically increasing counter; bumped on add/remove only.
    /// Used as animation value to avoid array allocation per render.
    private(set) var layoutVersion: Int = 0
    private var dismissTasks: [String: Task<Void, any Error>] = [:]
    private let maxVisible = 4

    private var panel: ToastTrayPanel?
    private weak var anchorWindow: BarWindow?
    private weak var anchorScreen: NSScreen?

    private init() {}

    // MARK: - Setup

    func reposition(anchoredTo barWindow: BarWindow, on screen: NSScreen) {
        anchorWindow = barWindow
        anchorScreen = screen
        repositionPanel()
    }

    // MARK: - Post

    @discardableResult
    func post(_ request: ToastRequest, action: (@MainActor () -> Void)? = nil) -> String {
        let resolvedAction = action ?? resolveShellAction(request.actionShellCommand)

        let item = ToastItem(
            request: request,
            action: resolvedAction
        )

        // Evict oldest if at capacity (without repositioning per eviction)
        while toasts.count >= maxVisible {
            evict(id: toasts[0].id)
        }

        toasts.append(item)
        layoutVersion += 1
        scheduleDismiss(for: item)
        showPanel()
        repositionPanel()

        return item.id
    }

    // MARK: - Dismiss

    func dismiss(id: String) {
        cancelDismissTask(for: id)

        guard let index = toasts.firstIndex(where: { $0.id == id }) else {
            return
        }
        toasts.remove(at: index)
        layoutVersion += 1

        if toasts.isEmpty {
            hidePanel()
        } else {
            repositionPanel()
        }
    }

    func dismissAll() {
        for task in dismissTasks.values {
            task.cancel()
        }
        dismissTasks.removeAll()
        toasts.removeAll()
        layoutVersion += 1
        hidePanel()
    }

    // MARK: - Progress

    func updateProgress(id: String, value: Double) {
        guard let index = toasts.firstIndex(where: { $0.id == id }) else {
            return
        }
        toasts[index].progress = min(max(value, 0), 1)
    }

    func updateTint() {
        panel?.updateTint()
    }

    // MARK: - Private

    /// Remove a toast without repositioning. Used during batch eviction.
    private func evict(id: String) {
        cancelDismissTask(for: id)
        guard let index = toasts.firstIndex(where: { $0.id == id }) else {
            return
        }
        toasts.remove(at: index)
    }

    private func cancelDismissTask(for id: String) {
        dismissTasks[id]?.cancel()
        dismissTasks[id] = nil
    }

    private func resolveShellAction(_ command: String?) -> (@MainActor () -> Void)? {
        guard let command else {
            return nil
        }
        return {
            Task.detached {
                try? await ShellCommand.run(command)
            }
        }
    }

    private func scheduleDismiss(for item: ToastItem) {
        guard item.request.duration > 0 else {
            return
        }
        let id = item.id
        dismissTasks[id] = Task { [weak self] in
            try await Task.sleep(for: .seconds(item.request.duration))
            self?.dismiss(id: id)
        }
    }

    private func showPanel() {
        guard panel == nil, let anchorScreen else {
            return
        }
        let trayPanel = ToastTrayPanel()
        trayPanel.setContent(ToastTrayView())
        panel = trayPanel
        repositionPanel()

        trayPanel.show(displayAsleep: anchorScreen.isDisplayAsleep)
    }

    private func hidePanel() {
        guard let panel else {
            return
        }
        // If self.panel is kept until the animation finishes, a post() that arrives within
        // that 0.25s window hits the `guard panel == nil` in showPanel() and fails to create
        // a new panel, so nothing is shown.
        // Stash the panel and clear self.panel immediately so subsequent post() calls can
        // spawn a fresh panel.
        self.panel = nil
        panel.close(displayAsleep: anchorScreen?.isDisplayAsleep ?? false)
    }

    private func repositionPanel() {
        guard let panel, let barWindow = anchorWindow, let screen = anchorScreen else {
            return
        }
        panel.reposition(anchoredBelow: barWindow.frame, on: screen)
    }
}

private extension NSScreen {
    var isDisplayAsleep: Bool {
        guard let id = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return false
        }
        return CGDisplayIsAsleep(id) != 0
    }
}
