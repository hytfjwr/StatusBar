import Foundation
@testable import StatusBar
import Testing

@MainActor
struct AppUpdateServiceTests {

    private struct FetchFailed: Error {}

    private static let cask = """
    cask "statusbar" do
      version "0.20.1"
      sha256 "422ce8c93d60610f51ea9648a1bd907a58d9e4ddd9a97f4d63f87a629d7b3124"

      url "https://github.com/hytfjwr/StatusBar/releases/download/v#{version}/StatusBar.zip"
      depends_on macos: :tahoe
    end
    """

    private func makeService(
        currentVersion: String,
        latestVersion: @escaping @Sendable () async throws -> String
    ) -> (AppUpdateService, UserDefaults) {
        let defaults = UserDefaults(suiteName: "AppUpdateServiceTests-\(UUID().uuidString)")!
        let source = AppUpdateService.Source(
            latestVersion: latestVersion,
            releaseInfo: { AppUpdateService.ReleaseInfo(version: $0, sizeBytes: nil, publishedAt: nil) }
        )
        return (AppUpdateService(source: source, currentVersion: currentVersion, defaults: defaults), defaults)
    }

    // MARK: - Cask parsing

    @Test("parseCaskVersion reads the version stanza of a cask")
    func parseCaskVersion() {
        #expect(AppUpdateService.parseCaskVersion(Self.cask) == "0.20.1")
    }

    @Test("parseCaskVersion ignores interpolated #{version} and returns nil without a stanza")
    func parseCaskVersionMissing() {
        let source = """
        cask "statusbar" do
          url "https://example.com/v#{version}/StatusBar.zip"
        end
        """
        #expect(AppUpdateService.parseCaskVersion(source) == nil)
    }

    // MARK: - Check outcome

    @Test("A newer cask version is reported as available")
    func newerVersionIsAvailable() async {
        let (service, _) = makeService(currentVersion: "0.20.0") { "0.20.1" }
        await service.checkForUpdates()
        #expect(service.state == .available(version: "0.20.1"))
        #expect(service.releaseInfo?.version == "0.20.1")
        #expect(service.lastCheckDate != nil)
    }

    @Test("The same version is reported as up to date")
    func sameVersionIsUpToDate() async {
        let (service, _) = makeService(currentVersion: "0.20.1") { "0.20.1" }
        await service.checkForUpdates()
        #expect(service.state == .upToDate)
        #expect(service.releaseInfo == nil)
    }

    @Test("A failed fetch is an error, never up to date, and does not throttle the next check")
    func failedFetchIsNotUpToDate() async {
        let (service, defaults) = makeService(currentVersion: "0.20.0") { throw FetchFailed() }
        await service.checkForUpdates()
        guard case let .error(message) = service.state else {
            Issue.record("expected .error, got \(service.state)")
            return
        }
        #expect(message.hasPrefix("Couldn't check for updates"))
        #expect(service.lastCheckDate == nil)
        #expect(defaults.double(forKey: "appUpdate.lastCheckTimestamp") == 0)
    }

    @Test("isNewer compares semantically, not lexically")
    func isNewerSemantic() {
        #expect(AppUpdateService.isNewer("0.20.1", than: "0.20.0"))
        #expect(AppUpdateService.isNewer("0.100.0", than: "0.20.0"))
        #expect(!AppUpdateService.isNewer("0.20.0", than: "0.20.1"))
        #expect(!AppUpdateService.isNewer("0.20.1", than: "0.20.1"))
    }

    // MARK: - ReleaseInfo formatting

    @Test("ReleaseInfo formats size and date when both present")
    func releaseInfoFormatsValues() {
        let date = Date(timeIntervalSince1970: 1_716_336_000) // 2024-05-22 UTC
        let info = AppUpdateService.ReleaseInfo(
            version: "0.18.0",
            sizeBytes: 12_300_000,
            publishedAt: date
        )

        #expect(info.formattedSize != nil)
        #expect(info.formattedSize?.contains("MB") == true)
        #expect(info.formattedDate != nil)
    }

    @Test("ReleaseInfo returns nil for missing fields")
    func releaseInfoNilFields() {
        let info = AppUpdateService.ReleaseInfo(
            version: "0.18.0",
            sizeBytes: nil,
            publishedAt: nil
        )
        #expect(info.formattedSize == nil)
        #expect(info.formattedDate == nil)
    }

    // MARK: - Skip logic

    @Test("Skip and clearSkipped round-trip through the service")
    func skipRoundTrip() {
        let service = AppUpdateService.shared
        service.clearSkipped()
        service.skip(version: "0.18.0")
        #expect(service.skippedVersion == "0.18.0")

        service.clearSkipped()
        #expect(service.skippedVersion == nil)
    }

    @Test("Skip persists across reads of UserDefaults")
    func skipPersists() {
        let service = AppUpdateService.shared
        service.clearSkipped()
        service.skip(version: "0.19.0")
        let stored = UserDefaults.standard.string(forKey: "appUpdate.skippedVersion")
        #expect(stored == "0.19.0")
        service.clearSkipped()
        #expect(UserDefaults.standard.string(forKey: "appUpdate.skippedVersion") == nil)
    }
}
