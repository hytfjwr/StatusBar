import Foundation
import OSLog
import StatusBarKit

private let logger = Logger(subsystem: "com.statusbar", category: "WidgetLayoutStore")

// MARK: - WidgetLayoutStoring

/// Where `WidgetRegistry` loads and saves its layout. Tests pass their own store so they never
/// reach `ConfigLoader.shared`, which writes the user's config.yml.
@MainActor
protocol WidgetLayoutStoring {
    func load() -> [WidgetLayoutEntry]
    func save()
}

// MARK: - WidgetLayoutStore

/// Persists widget layout entries via ConfigLoader (YAML).
@MainActor
final class WidgetLayoutStore: WidgetLayoutStoring {
    func load() -> [WidgetLayoutEntry] {
        ConfigLoader.shared.currentConfig.widgets.map(\.asEntry)
    }

    func save() {
        ConfigLoader.shared.scheduleWrite()
    }
}
