import Foundation
import Testing
@testable import CodaCore

@Suite("Local favorites")
@MainActor
struct LocalFavoritesStoreTests {
    private func track(id: Int, source: ProviderSongSource) -> Track {
        let song = ProviderSong(id: id, name: "song", artists: "artist", album: "album",
                                coverURL: nil, duration: 60, source: source)
        return Track(id: id, song: song,
                     artists: [ArtistRef(id: 1, name: "artist")],
                     album: AlbumRef(id: 1, name: "album", picUrl: nil))
    }

    @Test func persistsTracksWithCollidingProviderIDsSeparately() throws {
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-local-favorites-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storageURL) }

        let qqTrack = track(id: 7, source: .qq)
        let kugouTrack = track(id: 7, source: .kugou)
        let store = LocalFavoritesStore(storageURL: storageURL)
        try store.add(qqTrack)
        try store.add(kugouTrack)

        #expect(store.tracks.count == 2)
        #expect(store.contains(qqTrack))
        #expect(store.contains(kugouTrack))

        let restored = LocalFavoritesStore(storageURL: storageURL)
        #expect(restored.tracks.count == 2)
        try restored.toggle(qqTrack)
        #expect(!restored.contains(qqTrack))
        #expect(restored.contains(kugouTrack))
    }

    @Test func reloadCanRecoverFromInvalidStoredData() throws {
        let storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-local-favorites-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storageURL) }
        try Data("invalid".utf8).write(to: storageURL)
        let store = LocalFavoritesStore(storageURL: storageURL)
        #expect(store.loadError != nil)

        try JSONEncoder().encode([track(id: 1, source: .qq)]).write(to: storageURL)
        store.reload()

        #expect(store.loadError == nil)
        #expect(store.tracks.count == 1)
    }
}
