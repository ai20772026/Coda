import Foundation
import Testing
@testable import CodaCore

@Suite("External plugin store tests")
struct ExternalPluginStoreTests {
    @Test @MainActor func readsMusicFreeUserVariables() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        module.exports = {
          userVariables: [
            { key: 'token', name: 'API Token', hint: 'Paste your token' },
            { key: "region" },
            { "key": "token.+?", "name": 'Token regex characters' }
          ]
        }
        """

        try store.importMusicFree(Data(script.utf8), fileName: "source-\(UUID().uuidString).js")

        #expect(store.plugins.count == 1)
        #expect(store.plugins[0].settings == [
            ExternalPluginSetting(key: "token", label: "API Token", help: "Paste your token"),
            ExternalPluginSetting(key: "region", label: "region", help: nil),
            ExternalPluginSetting(key: "token.+?", label: "Token regex characters", help: nil),
        ])
        try store.setSetting(store.plugins[0].id, key: "token", value: "musicfree-secret")
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("musicfree-secret"))
        try store.remove(store.plugins[0].id)
    }

    @Test @MainActor func persistsSettingsAndRetainsThemOnUpdate() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let manifest = """
        {"id":"demo","name":"Demo","main":"index.js","settings":[{"key":"token","label":"API Token","help":"Paste token","type":"password"}]}
        """
        let plugin = ExternalPlugin(
            id: "mygo-demo", name: "Demo", version: nil, author: nil, sourceURL: nil,
            script: "module.exports = {}",
            manifest: try JSONDecoder().decode(MyGoPluginManifest.self, from: Data(manifest.utf8)),
            settings: [ExternalPluginSetting(key: "token", label: "API Token", help: "Paste token", type: "password")],
            settingValues: [:], isEnabled: true, importedAt: Date()
        )
        try JSONEncoder().encode([plugin]).write(to: file)

        let store = ExternalPluginStore(kind: .myGo, fileURL: file)
        try store.setSetting(plugin.id, key: "token", value: "secret-value")
        try store.setEnabled(plugin.id, false)
        let persisted = try String(contentsOf: file, encoding: .utf8)
        #expect(!persisted.contains("secret-value"))

        let restored = ExternalPluginStore(kind: .myGo, fileURL: file)
        #expect(restored.plugins.first?.settingValues["token"] == "secret-value")
        #expect(restored.plugins.first?.isEnabled == false)
        try restored.remove(plugin.id)
    }

    @Test func decodesMyGoSettingControls() throws {
        let manifest = """
        {
          "id": "demo",
          "settings": [
            {"key":"token","label":"Token","type":"password","link":"https://example.com"},
            {"key":"region","label":"Region","type":"select","options":[
              {"value":"us","label":"United States"},
              {"value":"eu","label":"Europe"}
            ]},
            {"key":"enabled","label":"Enabled","type":"boolean"}
          ]
        }
        """

        let decoded = try JSONDecoder().decode(MyGoPluginManifest.self, from: Data(manifest.utf8))

        #expect(decoded.settings?[0].type == "password")
        #expect(decoded.settings?[0].link == "https://example.com")
        #expect(decoded.settings?[1].options == [
            .init(value: "us", label: "United States"),
            .init(value: "eu", label: "Europe"),
        ])
        #expect(decoded.settings?[2].type == "boolean")
    }

    @Test func decodesMyGoCommunityListings() throws {
        let response = """
        {
          "total_count": 1,
          "items": [{
            "full_name": "artist/mygo-music-plugin-radio",
            "name": "mygo-music-plugin-radio",
            "description": null,
            "html_url": "https://github.com/artist/mygo-music-plugin-radio",
            "stargazers_count": 12,
            "owner": {
              "login": "artist",
              "avatar_url": "https://avatars.githubusercontent.com/u/1"
            }
          }]
        }
        """
        let decoded = try JSONDecoder().decode(
            CommunityResponseFixture.self,
            from: Data(response.utf8)
        )

        #expect(decoded.items.count == 1)
        #expect(decoded.items[0].repository == "artist/mygo-music-plugin-radio")
        #expect(decoded.items[0].displayName == "radio")
        #expect(decoded.items[0].owner == "artist")
        #expect(decoded.items[0].stars == 12)
        #expect(decoded.items[0].description.isEmpty)
        #expect(MyGoCommunityListing.shortName("mygo-music-youtube-music") == "youtube-music")
        #expect(MyGoCommunityListing.shortName("MyGo-Music-Plugin-radio") == "radio")
    }

    @Test func buildsMyGoCommunitySearchURLWithTopicAndPage() throws {
        let url = try #require(
            ExternalPluginStore.myGoCommunitySearchURL(query: "  radio  ", page: 2)
        )
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).compactMap { item in
                item.value.map { (item.name, $0) }
            }
        )

        #expect(query["q"] == "radio topic:mygo-music-plugin archived:false")
        #expect(query["sort"] == "stars")
        #expect(query["per_page"] == "30")
        #expect(query["page"] == "2")
    }

    @Test @MainActor func reportsUnreadablePluginStore() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        try Data("not json".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }

        let store = ExternalPluginStore(kind: .myGo, fileURL: file)

        #expect(store.loadError != nil)
    }

    @Test @MainActor func migratesLegacyPasswordSettingsOutOfPluginFile() throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let manifest = """
        {"id":"legacy","settings":[{"key":"token","label":"Token","type":"password"}]}
        """
        let plugin = ExternalPlugin(
            id: "mygo-legacy-\(UUID().uuidString)", name: "Legacy", version: nil,
            author: nil, sourceURL: nil, script: "export function search() { return {}; }",
            manifest: try JSONDecoder().decode(MyGoPluginManifest.self, from: Data(manifest.utf8)),
            settings: [ExternalPluginSetting(key: "token", label: "Token", type: "password")],
            settingValues: ["token": "legacy-secret"], isEnabled: true, importedAt: Date()
        )
        try JSONEncoder().encode([plugin]).write(to: file)

        let migrated = ExternalPluginStore(kind: .myGo, fileURL: file)
        #expect(migrated.plugins.first?.settingValues["token"] == "legacy-secret")
        #expect(!(try String(contentsOf: file, encoding: .utf8)).contains("legacy-secret"))
        try migrated.remove(plugin.id)
    }

    private struct CommunityResponseFixture: Decodable {
        let items: [MyGoCommunityListing]
    }
}
