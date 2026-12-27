import Foundation
@testable import sbar
import StatusBarIPC
import Testing

struct PluginsCommandOutputTests {
    private func installed(restartRequired: Bool?) -> InstalledPluginDTO {
        InstalledPluginDTO(
            id: "com.acme.weather", name: "Weather", version: "2.0.0", bundleName: "com.acme.weather",
            source: "github:acme/weather", installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            restartRequired: restartRequired
        )
    }

    private func entry(restartRequired: Bool?) -> PluginManifestEntryDTO {
        PluginManifestEntryDTO(
            source: "github:acme/weather", declaredVersion: "latest", resolvedVersion: "2.0.0",
            zipSHA256: "abc", pluginID: "com.acme.weather", restartRequired: restartRequired
        )
    }

    private func object(_ json: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(json.utf8))
    }

    // MARK: - Text

    @Test("install asks for a restart when the new version waits for one")
    func installWaiting() {
        #expect(PluginsInstallCommand.text(installed(restartRequired: true)) == """
        Installed Weather v2.0.0 (github:acme/weather)
        Restart StatusBar to load v2.0.0.
        """)
    }

    @Test("install does not mention a restart otherwise, also when the app does not report it", arguments: [false, nil])
    func installNotWaiting(value: Bool?) {
        #expect(PluginsInstallCommand.text(installed(restartRequired: value))
            == "Installed Weather v2.0.0 (github:acme/weather)")
    }

    @Test("list marks only the plugins that wait for a restart")
    func listLine() {
        let line = "github:acme/weather [declared=latest] [resolved=2.0.0]"
        #expect(PluginsListCommand.textLine(entry(restartRequired: true)) == "\(line) [restart required]")
        #expect(PluginsListCommand.textLine(entry(restartRequired: false)) == line)
        #expect(PluginsListCommand.textLine(entry(restartRequired: nil)) == line)
    }

    // MARK: - JSON

    @Test("--json carries the value, and leaves the key out when the app does not report it", arguments: [true, false, nil])
    func json(value: Bool?) throws {
        let install = try PluginsInstallCommand.parse(["acme/weather", "--json"])
            .jsonOutput(installed(restartRequired: value))
        let list = try PluginsListCommand.parse(["--json"]).jsonOutput([entry(restartRequired: value)])

        let installObject = try #require(object(install) as? [String: Any])
        let listObject = try #require((object(list) as? [[String: Any]])?.first)
        #expect(installObject["restartRequired"] as? Bool == value)
        #expect(listObject["restartRequired"] as? Bool == value)
    }
}
