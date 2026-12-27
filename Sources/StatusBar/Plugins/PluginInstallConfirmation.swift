import AppKit

// MARK: - PluginInstallConfirmation

/// What the user is asked to approve before a downloaded plugin version is placed on disk and loaded.
struct PluginInstallConfirmation {
    let pluginID: String
    /// `owner/repo` on GitHub.
    let repository: String
    let version: String
    /// The installed version this replaces, or else the version plugins-lock.yml records; nil for
    /// a first install.
    let previousVersion: String?
    let zipSHA256: String
    /// Folder name of the local plugin this replaces; nil when it replaces none.
    let replacedLocalBundle: String?

    @MainActor
    init(
        candidate: InstallCandidate,
        lockEntry: PluginsLockEntry?,
        installedVersion: String? = nil,
        replacedLocalBundle: String? = nil
    ) {
        pluginID = candidate.pluginID
        repository = "\(candidate.owner)/\(candidate.repo)"
        version = candidate.version
        previousVersion = installedVersion.map(GitHubPluginInstaller.normalizeVersion)
            ?? lockEntry.map { GitHubPluginInstaller.normalizeVersion($0.resolvedVersion) }
        zipSHA256 = candidate.zipSHA256
        self.replacedLocalBundle = replacedLocalBundle
    }

    /// Title of the approve button.
    var action: String {
        if replacedLocalBundle != nil {
            return "Replace"
        }
        return previousVersion == nil ? "Install" : "Update"
    }

    var title: String {
        "\(action) \(replacedLocalBundle == nil ? "" : "local ")plugin \(pluginID)?"
    }

    var details: String {
        let isLocal = replacedLocalBundle != nil
        let versionChange = previousVersion.map { "\($0)\(isLocal ? " (local)" : "") → \(version)" } ?? version
        var lines = [
            "Repository: github.com/\(repository)",
            "Version: \(versionChange)",
            "SHA-256: \(shortSHA256)…",
            "",
        ]
        if let replacedLocalBundle {
            lines.insert("Replaces: plugins/\(replacedLocalBundle) (local copy)", at: 0)
            lines += [
                "The local copy is deleted once the new version loads. If it does not load, the local copy is put back.",
                "",
            ]
        }
        lines.append("Plugins run with full app permissions. Only install from sources you trust.")
        return lines.joined(separator: "\n")
    }

    /// Enough of the hash to compare by eye with plugins-lock.yml or the publisher's notes.
    var shortSHA256: String {
        String(zipSHA256.prefix(12))
    }

    /// Whether loading `candidate` needs the user's approval. It goes ahead without asking only
    /// when plugins-lock.yml already vouches for exactly this download (an entry for the same
    /// source, compared as one repository, plugin id and version whose recorded checksum equals
    /// the zip's) and it does not change the installed version: a restore of a missing or damaged
    /// plugin, including onto a new machine with no plugin installed. Everything else asks,
    /// whether it comes from Preferences, `sbar plugins install`, or a sync (frozen or not): a
    /// first install, a change from the installed version (even to a version the lock records),
    /// and an entry migrated from the registry, whose first checksum is not recorded yet (the
    /// download could already be a replaced asset). `installedVersion` is the version of the
    /// installed, non-local plugin with this id, nil when none is installed.
    @MainActor
    static func isRequired(
        for candidate: InstallCandidate,
        lockEntry: PluginsLockEntry?,
        installedVersion: String? = nil
    ) -> Bool {
        if let installedVersion, GitHubPluginInstaller.normalizeVersion(installedVersion) != candidate.version {
            return true
        }
        guard let lockEntry,
              let lockedSHA = lockEntry.zipSHA256,
              lockEntry.sourceKey == PluginsManifestEntry.sourceKey(candidate.source),
              lockEntry.pluginID == candidate.pluginID,
              GitHubPluginInstaller.normalizeVersion(lockEntry.resolvedVersion) == candidate.version
        else {
            return true
        }
        return lockedSHA.lowercased() != candidate.zipSHA256.lowercased()
    }
}

// MARK: - PluginInstallConfirming

/// Asks the user to approve a plugin install. A protocol so tests can answer without showing UI.
@MainActor
protocol PluginInstallConfirming {
    /// Returns true when the user accepts.
    func confirm(_ request: PluginInstallConfirmation) async -> Bool
}

// MARK: - AlertPluginInstallConfirmer

/// Asks with a modal alert in the app, whichever path the install came from (Preferences,
/// `sbar plugins install`, which waits for the answer, or `sbar plugins sync`, which returns at
/// once and reports by notification). Cancel is the default button, so a Return key meant for
/// the app that was in front does not approve a dialog it did not expect. An alert nobody answers
/// within `timeout` counts as declined, so a request from another process cannot stay pending and
/// be accepted by a click much later.
@MainActor
struct AlertPluginInstallConfirmer: PluginInstallConfirming {
    var timeout: TimeInterval = 120

    /// Approval only from the approve button (the second one; Cancel is first and the default),
    /// and only within the time limit, measured on a monotonic clock. The timer that closes the
    /// alert can fire late (the run loop was busy), so the answer is checked here as well.
    static func isApproval(_ response: NSApplication.ModalResponse, elapsed: Duration, timeout: TimeInterval) -> Bool {
        response == .alertSecondButtonReturn && elapsed < .seconds(timeout)
    }

    func confirm(_ request: PluginInstallConfirmation) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = request.title
        alert.informativeText = request.details
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\r"
        let approve = alert.addButton(withTitle: request.action)
        approve.keyEquivalent = ""

        // Requests from `sbar plugins install` arrive while another app is in front.
        NSApp.activate(ignoringOtherApps: true)
        let expiry = Timer(timeInterval: timeout, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.abortModal() }
        }
        RunLoop.main.add(expiry, forMode: .modalPanel)
        defer { expiry.invalidate() }
        let clock = ContinuousClock()
        let shown = clock.now
        let response = alert.runModal()
        return Self.isApproval(response, elapsed: clock.now - shown, timeout: timeout)
    }
}
