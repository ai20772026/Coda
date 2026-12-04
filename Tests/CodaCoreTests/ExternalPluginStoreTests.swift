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

    @Test @MainActor func searchesPlaysAndUsesMyGoPluginAccountAndFavorites() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let pluginID = "mygo-\(UUID().uuidString)"
        let manifestJSON = """
        {
          "id": "demo",
          "permissions": { "network": ["cdn.example.com"] },
          "requestHeaders": [{
            "hosts": ["cdn.example.com"],
            "kinds": ["audio"],
            "headers": { "Referer": "https://example.com/" }
          }]
        }
        """
        let script = """
        let accountValue = null;
        const likedIDs = new Set();
        const track = { id: "remote-1", name: "Song", artists: [{ id: "artist-1", name: "Artist" }],
          album: { id: "album-1", name: "Album" }, duration: 180000 };
        export function search({ query }) { return { tracks: [track], more: false }; }
        export function stream({ id, quality }) {
          return { url: "https://cdn.example.com/audio", type: "mp3", quality, bitRate: 320000,
            headers: { "X-Remote-ID": id } };
        }
        export function signIn() { accountValue = { id: "listener", name: "Listener" }; return accountValue; }
        export function signOut() { accountValue = null; likedIDs.clear(); }
        export function account() { return accountValue; }
        export function isLiked({ ids }) {
          return Object.fromEntries(ids.map((id) => [id, likedIDs.has(id) || id === "remote-2"]));
        }
        export function like({ id, on }) { if (on) likedIDs.add(id); else likedIDs.delete(id); }
        export function liked({ offset }) {
          const all = Array.from(likedIDs).map((id) => ({ ...track, id }));
          return offset === 0
            ? { tracks: all, more: true }
            : { tracks: [{ ...track, id: "remote-2" }], more: false };
        }
        """
        let plugin = ExternalPlugin(
            id: pluginID, name: "Demo", version: nil, author: nil, sourceURL: nil,
            script: script,
            manifest: try JSONDecoder().decode(MyGoPluginManifest.self, from: Data(manifestJSON.utf8)),
            settings: [], settingValues: [:], isEnabled: true, importedAt: Date()
        )
        try JSONEncoder().encode([plugin]).write(to: file)
        let store = ExternalPluginStore(kind: .myGo, fileURL: file)
        defer { try? store.remove(pluginID) }

        let pages = await store.searchSongs("Song", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        #expect(track.name == "Song")
        #expect(track.externalPlugin?.pluginID == pluginID)
        #expect(track.id == ExternalPluginTrackReference.localTrackID(pluginID: pluginID, remoteID: "remote-1"))
        let otherReference = ExternalPluginTrackReference(
            pluginID: pluginID, kind: .myGo, remoteID: "remote-2", sourceName: "Demo", shareURL: nil)
        let otherTrack = Track(
            id: ExternalPluginTrackReference.localTrackID(pluginID: pluginID, remoteID: "remote-2"),
            name: "Other", externalPlugin: otherReference, artists: [],
            album: AlbumRef(id: 0, name: "", picUrl: nil), durationMS: 180_000)

        let stream = try await store.resolveStream(for: track, quality: "high")
        #expect(stream.url.absoluteString == "https://cdn.example.com/audio")
        #expect(stream.1["X-Remote-ID"] == "remote-1")
        #expect(stream.1["Referer"] == "https://example.com/")
        #expect(stream.bitRate == 320000)
        #expect(stream.type == "mp3")

        try await store.signIn(pluginID)
        #expect(store.accountLabel(for: pluginID) == "Listener")
        try await store.toggleFavorite(track)
        #expect(store.isLiked(track))
        await store.refreshFavoriteStatus(for: [track])
        await store.refreshFavoriteStatus(for: [otherTrack])
        #expect(store.isLiked(track))
        #expect(store.isLiked(otherTrack))
        try await store.refreshLikedTracks(pluginID)
        #expect(store.likedTracks[pluginID]?.first?.externalPlugin?.remoteID == "remote-1")
        #expect(store.likedMore[pluginID] == true)
        try await store.refreshLikedTracks(pluginID, offset: store.likedTracks[pluginID]?.count ?? 0)
        #expect(store.likedTracks[pluginID]?.count == 2)
        #expect(store.likedMore[pluginID] == false)
        try await store.signOut(pluginID)
        #expect(store.accountLabel(for: pluginID) == "未登录")
        #expect(!store.isLiked(track))
    }

    @Test @MainActor func searchesAndResolvesMusicFreePluginAudio() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        module.exports = {
          platform: "MusicFree Demo",
          async search(query, page, type) {
            return { data: [{ id: "mf-1", name: query, artist: "Artist", album: "Album",
              artwork: "https://img.example.com/cover.jpg", duration: 180 }], isEnd: true };
          },
          async getMediaSource(item, quality) {
            if (quality !== "standard") return null;
            return { url: "https://cdn.example.com/music", headers: { "X-Music-ID": item.id },
              userAgent: "MusicFree Test UA", quality };
          }
        };
        """
        try store.importMusicFree(Data(script.utf8), fileName: "demo.js")

        let pages = await store.searchSongs("Song", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        #expect(track.name == "Song")
        #expect(track.duration == 180)
        #expect(pages.first?.hasMore == false)

        let stream = try await store.resolveStream(for: track, quality: "hires")
        #expect(stream.url.absoluteString == "https://cdn.example.com/music")
        #expect(stream.headers["X-Music-ID"] == "mf-1")
        #expect(stream.headers["User-Agent"] == "MusicFree Test UA")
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
