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
        export async function signIn() {
          accountValue = { id: "listener", name: "Listener" };
          return accountValue;
        }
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
            pluginID: pluginID, kind: .myGo, remoteID: "remote-2", sourceName: "Demo",
            shareURL: nil, payload: nil)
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

    @Test @MainActor func myGoPluginCanUseTextEncoderAndEncodeInto() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let pluginID = "mygo-\(UUID().uuidString)"
        let manifestJSON = #"{"id":"encoder-test","permissions":{"network":[]}}"#
        let script = """
        export function search({ query }) {
          const bytes = new TextEncoder().encode(query);
          const name = new TextDecoder().decode(bytes);
          const target = new Uint8Array(4);
          const partial = new TextEncoder().encodeInto("🎵你", target);
          if (name !== query || partial.read !== 2 || partial.written !== 4) {
            throw new Error("TextEncoder UTF-8 encoding failed");
          }
          return {
            tracks: [{
              id: "encoded-song",
              name,
              artists: [{ name: "Artist" }],
              album: { name: "Album" },
              duration: 180000
            }],
            more: false
          };
        }
        """
        let plugin = ExternalPlugin(
            id: pluginID, name: "Encoder test", version: nil, author: nil, sourceURL: nil,
            script: script,
            manifest: try JSONDecoder().decode(MyGoPluginManifest.self, from: Data(manifestJSON.utf8)),
            settings: [], settingValues: [:], isEnabled: true, importedAt: Date()
        )
        try JSONEncoder().encode([plugin]).write(to: file)
        let store = ExternalPluginStore(kind: .myGo, fileURL: file)
        defer { try? store.remove(pluginID) }

        let pages = await store.searchSongs("你好🎼", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        #expect(track.name == "你好🎼")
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

    @Test @MainActor func loadsMusicFreePluginsUsingAxiosRequire() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        const axios = require("axios");
        module.exports = {
          async search(query, page) {
            const originalFetch = globalThis.fetch;
            globalThis.fetch = async function(url, options) {
              if (url !== "https://api.example.test/search?q=" + query + "&page=" + page) {
                throw new Error("unexpected URL: " + url);
              }
              if (options.method !== "GET") throw new Error("unexpected method");
              return {
                status: 200,
                statusText: "OK",
                headers: { values: { "content-type": "application/json" } },
                text: async function() {
                  return JSON.stringify({ data: { id: "axios-song", name: query,
                    artist: "Artist", album: "Album", duration: 180 } });
                }
              };
            };
            try {
              const client = axios.create({ baseURL: "https://api.example.test" });
              const response = await client.get("/search", { params: { q: query, page: page } });
              return { data: [response.data.data], isEnd: true };
            } finally {
              globalThis.fetch = originalFetch;
            }
          }
        };
        """
        try store.importMusicFree(Data(script.utf8), fileName: "axios-plugin.js")

        let pages = await store.searchSongs("Song", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        #expect(track.name == "Song")
        #expect(track.externalPlugin?.remoteID == "axios-song")
    }

    @Test @MainActor func loadsMusicFreePluginsUsingCheerioAndHeRequires() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        const cheerio = require("cheerio");
        const he = require("he");
        module.exports = {
          async search(query) {
            const html = '<ul class="songs"><li class="song"><a href="/music/1">One &amp; Two</a></li></ul>';
            const $ = cheerio.load(html);
            const tracks = [];
            $(".song").each(function(index, element) {
              const row = $(element);
              tracks.push({
                id: row.find("a").attr("href"),
                name: row.find("a").text(),
                artist: he.decode("Tom &amp; Jerry"),
                album: "Album",
                duration: 180
              });
            });
            return { data: tracks, isEnd: true };
          }
        };
        """
        try store.importMusicFree(Data(script.utf8), fileName: "html-plugin.js")

        let pages = await store.searchSongs("One", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        #expect(track.name == "One & Two")
        #expect(track.artistNames == "Tom & Jerry")
        #expect(track.externalPlugin?.remoteID == "/music/1")
    }

    @Test @MainActor func loadsMusicFreeLyricsUsingTextDecoderWithoutMusicInfo() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        module.exports = {
          async search(query) {
            return { data: [
              { id: "decoder-song", name: query, artist: "Artist",
                album: "Album", duration: 180, platform: "Decoder" },
              { id: "embedded-song", name: "Embedded", artist: "Artist",
                album: "Album", duration: 180, platform: "Decoder",
                rawLrc: "[00:00.00]Embedded lyric" },
              { id: "plain-song", name: "Plain", artist: "Artist",
                album: "Album", duration: 180, platform: "Decoder" }
            ], isEnd: true };
          },
          async getMusicInfo() { throw new Error("metadata endpoint unavailable"); },
          async getLyric(item) {
            if (item.id === "embedded-song") return null;
            if (item.id === "plain-song") return { rawLrc: "First plain line\nSecond plain line" };
            const decoder = new TextDecoder("utf-8");
            const bytes = new Uint8Array([91, 48, 48, 58, 48, 48, 46, 48, 48, 93, 228, 189, 160]);
            const streamDecoder = new TextDecoder();
            const first = streamDecoder.decode(new Uint8Array([228, 189]), { stream: true });
            const last = streamDecoder.decode(new Uint8Array([160]));
            if (first + last !== "你") throw new Error("streaming UTF-8 decode failed");
            return { rawLrc: decoder.decode(bytes) };
          }
        };
        """
        try store.importMusicFree(Data(script.utf8), fileName: "decoder-plugin.js")

        let pages = await store.searchSongs("Decoder lyric", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        let response = try #require(try await store.lyrics(for: track))
        #expect(response.lrc?.lyric == "[00:00.00]你")
        #expect(LyricsParser.parse(response, track: track).lines.map(\.text) == ["你"])
        let embeddedTrack = try #require(pages.first?.tracks.first {
            $0.externalPlugin?.remoteID == "embedded-song"
        })
        let embedded = try #require(try await store.lyrics(for: embeddedTrack))
        #expect(embedded.lrc?.lyric == "[00:00.00]Embedded lyric")
        let plainTrack = try #require(pages.first?.tracks.first {
            $0.externalPlugin?.remoteID == "plain-song"
        })
        let plain = try #require(try await store.lyrics(for: plainTrack))
        #expect(LyricsParser.parse(plain, track: plainTrack).lines.map(\.text)
            == ["First plain line", "Second plain line"])
    }

    @Test @MainActor func loadsMusicFreePluginsUsingAtobCompatibility() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        module.exports = {
          async search(query) {
            const binary = atob("5L2g");
            const bytes = new Uint8Array([
              binary.charCodeAt(0), binary.charCodeAt(1), binary.charCodeAt(2)
            ]);
            const title = new TextDecoder().decode(bytes);
            if (atob(" SGVsbG8=\\n") !== "Hello") throw new Error("base64 whitespace/padding failed");
            return { data: [{ id: "atob-song", name: title, artist: query,
              album: "Album", duration: 180 }], isEnd: true };
          }
        };
        """
        try store.importMusicFree(Data(script.utf8), fileName: "base64-plugin.js")

        let pages = await store.searchSongs("Artist", limit: 20, offset: 0)
        let track = try #require(pages.first?.tracks.first)
        #expect(track.name == "你")
        #expect(track.externalPlugin?.remoteID == "atob-song")
    }

    @Test @MainActor func searchesAndLoadsPluginCatalogDetailsAndLyrics() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let pluginID = "mygo-\(UUID().uuidString)"
        let manifest = """
        {"id":"catalog-demo","permissions":{"network":["cdn.example.com"]}}
        """
        let script = """
        const savedAlbums = new Set();
        const song = { id: "song-1", name: "Catalog Song", artists: [{ id: "artist-1", name: "Artist" }],
          album: { id: "album-1", name: "Album" }, duration: 180000 };
        export function search({ kind }) {
          if (kind === "albums") return { albums: [{ id: "album-1", name: "Album",
            imageUrl: "https://cdn.example.com/cover.jpg", artists: [{ name: "Artist" }] }], more: false };
          return {};
        }
        export function album({ id }) {
          return { album: { id, name: "Album", saved: savedAlbums.has(id),
            artists: [{ name: "Artist" }] }, tracks: [song] };
        }
        export function saveAlbum({ id, on }) {
          if (on) savedAlbums.add(id); else savedAlbums.delete(id);
        }
        export function lyrics() {
          return { lines: [{ start: 0, end: 1000, text: "Hello world",
            words: [{ start: 0, end: 450, text: "Hello " }, { start: 450, end: 1000, text: "world" }] }],
            translation: "[00:00.00]你好" };
        }
        export function comments() {
          return { comments: [{ id: "comment-1", author: "Listener", text: "Nice", time: 1000,
            likes: 2, liked: false }], total: 1, more: false };
        }
        export function likeComment() {}
        export function postComment() {}
        """
        let plugin = ExternalPlugin(
            id: pluginID, name: "Catalog", version: nil, author: nil, sourceURL: nil,
            script: script,
            manifest: try JSONDecoder().decode(MyGoPluginManifest.self, from: Data(manifest.utf8)),
            settings: [], settingValues: [:], isEnabled: true, importedAt: Date()
        )
        try JSONEncoder().encode([plugin]).write(to: file)
        let store = ExternalPluginStore(kind: .myGo, fileURL: file)
        defer { try? store.remove(pluginID) }

        let results = await store.searchMedia("Album", kind: .album, limit: 12, offset: 0)
        let reference = try #require(results.first?.items.first?.reference)
        #expect(reference.remoteID == "album-1")
        let detail = try await store.loadMedia(reference)
        #expect(detail.title == "Album")
        #expect(detail.relationshipEnabled == false)
        #expect(detail.tracks.map(\.name) == ["Catalog Song"])
        try await store.setRelationship(for: reference, enabled: true)
        #expect(try await store.loadMedia(reference).relationshipEnabled == true)
        let lyrics = try #require(try await store.lyrics(for: detail.tracks[0]))
        let parsed = LyricsParser.parse(lyrics, track: detail.tracks[0])
        #expect(parsed.lines.map(\.text) == ["Hello world"])
        #expect(parsed.lines.first?.translation == "你好")
        #expect(parsed.lines.first?.words?.count == 2)
        let comments = try await store.comments(for: detail.tracks[0], offset: 0)
        let comment = try #require(comments.comments.first)
        #expect(comment.externalID == "comment-1")
        #expect(comment.user.nickname == "Listener")
        try await store.toggleCommentLike(track: detail.tracks[0], comment: comment)
        try await store.postComment(track: detail.tracks[0], text: "Thanks")
    }

    @Test @MainActor func loadsMusicFreeAlbumAndLyricFunctions() async throws {
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-plugins-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = ExternalPluginStore(kind: .musicFree, fileURL: file)
        let script = """
        module.exports = {
          async search(query, page, type) {
            return { data: type === "album" ? [{ id: "album-1", title: "Album", artist: "Artist",
              artwork: "https://img.example.com/cover.jpg", platform: "Demo" }] : [], isEnd: true };
          },
          async getAlbumInfo(item, page) {
            return { albumItem: item, musicList: [{ id: "song-1", name: "Song", artist: "Artist",
              album: "Album", duration: 180, platform: "Demo" }], isEnd: true };
          },
          async importMusicItem(url) {
            return { id: "imported-song", name: "Imported", artist: "Artist",
              album: "Album", duration: 180, platform: "Demo", url };
          },
          async importMusicSheet() {
            return [{ id: "sheet-song", name: "Sheet Song", artist: "Artist",
              album: "Album", duration: 180, platform: "Demo" }];
          },
          async getMusicInfo(item) { return { artwork: "https://img.example.com/detail.jpg" }; },
          async getLyric(item) { return { rawLrc: "[00:00.00]Hello", translation: "[00:00.00]你好" }; },
          async getMusicComments(item, page) {
            return { data: [{ id: "mf-comment", author: "Listener", text: "Good", time: 1000 }],
              total: 1, isEnd: true };
          }
        };
        """
        try store.importMusicFree(Data(script.utf8), fileName: "catalog.js")

        let results = await store.searchMedia("Album", kind: .album, limit: 12, offset: 0)
        let reference = try #require(results.first?.items.first?.reference)
        let detail = try await store.loadMedia(reference)
        let track = try #require(detail.tracks.first)
        let lyrics = try #require(try await store.lyrics(for: track))
        #expect(detail.title == "Album")
        #expect(track.name == "Song")
        #expect(LyricsParser.parse(lyrics, track: track).lines.map(\.text) == ["Hello"])
        #expect(try await store.importMusicFreeItem(pluginID: store.plugins[0].id,
            address: "https://music.example.com/song/1").name == "Imported")
        #expect(try await store.importMusicFreeSheet(pluginID: store.plugins[0].id,
            address: "https://music.example.com/playlist/1").map(\.name) == ["Sheet Song"])
        #expect(try await store.comments(for: track, offset: 0).comments.first?.externalID == "mf-comment")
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
