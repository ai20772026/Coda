import SwiftUI

@MainActor
final class SearchViewModel: ObservableObject {
    enum Tab: String, CaseIterable, Identifiable {
        case all = "综合"
        case songs = "单曲"
        case artists = "歌手"
        case albums = "专辑"
        case playlists = "歌单"

        var id: String { rawValue }
    }

    static func supports(_ tab: Tab, provider: MusicProvider) -> Bool {
        switch tab {
        case .all: return true
        case .songs: return provider.supports(.searchSongs)
        case .artists: return provider.supports(.searchArtists)
        case .albums: return provider.supports(.searchAlbums)
        case .playlists: return provider.supports(.searchPlaylists)
        }
    }

    private func searchSupported(_ keyword: String, _ type: NeteaseAPI.SearchType, _ limit: Int, _ offset: Int) async throws -> NeteaseAPI.SearchResult {
        let feature: MusicServiceFeature
        switch type { case .songs: feature = .searchSongs; case .artists: feature = .searchArtists; case .albums: feature = .searchAlbums; case .playlists: feature = .searchPlaylists }
        guard MusicProviderContext.shared.current.supports(feature) else {
            return .init(songs: nil, albums: nil, artists: nil, playlists: nil, songCount: nil, albumCount: nil, artistCount: nil, playlistCount: nil)
        }
        return try await search(keyword, type, limit, offset)
    }

    private struct CardPage {
        var offset: Int
        var hasMore: Bool
    }

    private struct Snapshot {
        let songs: [Track]
        let songGroups: [SearchSongGroup]
        let artists: [ArtistSummary]
        let albums: [AlbumSummary]
        let playlists: [PlaylistSummary]
        let songOffset: Int
        let hasMoreSongs: Bool
        let cardPages: [Tab: CardPage]
        let aggregateErrors: [String]
    }
    private var snapshots: [Tab: Snapshot] = [:]
    private var generation = UUID()
    @Published var errorMessage: String?
    var query: String
    @Published var tab: Tab = .all
    @Published var songs: [Track] = []
    @Published private(set) var songGroups: [SearchSongGroup] = []
    @Published var artists: [ArtistSummary] = []
    @Published var albums: [AlbumSummary] = []
    @Published var playlists: [PlaylistSummary] = []
    @Published var isLoading = false
    @Published var loadedTabs: Set<Tab> = []

    typealias Loader = (String, NeteaseAPI.SearchType, Int, Int) async throws -> NeteaseAPI.SearchResult
    struct SearchSongGroup: Identifiable {
        let source: String
        let tracks: [Track]
        var id: String { source }
    }
    struct AggregateSongsPage {
        let groups: [SearchSongGroup]
        let nextOffset: Int
        let hasMore: Bool
        let errors: [String]

        var tracks: [Track] { groups.flatMap(\.tracks) }
    }
    struct PlaylistSearchPage {
        let playlists: [PlaylistSummary]
        let total: Int?
    }
    typealias AggregateLoader = @MainActor (String, Int, Int) async -> AggregateSongsPage
    typealias PlaylistLoader = @MainActor (MusicProvider, String, Int, Int) async throws -> PlaylistSearchPage
    @Published private(set) var isLoadingMoreSongs = false
    @Published private(set) var hasMoreSongs = false
    @Published private(set) var songPageError: String?
    @Published private(set) var aggregateErrors: [String] = []
    @Published private(set) var selectedPlaylistProvider = MusicProviderContext.shared.current
    @Published private(set) var hasMorePlaylists = false
    @Published private(set) var isLoadingMorePlaylists = false
    @Published private(set) var playlistPageError: String?
    private var songOffset = 0
    private var cardPages: [Tab: CardPage] = [:]
    private struct PlaylistCache {
        var playlists: [PlaylistSummary]
        var offset: Int
        var hasMore: Bool
    }
    private var playlistCaches: [MusicProvider: PlaylistCache] = [:]
    @Published private var loadingCards: Set<Tab> = []
    @Published private var cardErrors: [Tab: String] = [:]
    private let search: Loader
    private let aggregateSearch: AggregateLoader?
    private let playlistSearch: PlaylistLoader

    init(query: String,
         search: @escaping Loader = { try await NeteaseAPI.search($0, type: $1, limit: $2, offset: $3) },
         aggregateSearch: AggregateLoader? = nil,
         playlistSearch: PlaylistLoader? = nil) {
        self.query = query
        self.search = search
        self.aggregateSearch = aggregateSearch
        self.playlistSearch = playlistSearch ?? { provider, keyword, limit, offset in
            try await Self.searchPlaylists(on: provider, keyword: keyword, limit: limit, offset: offset)
        }
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        generation = UUID()
        isLoading = false
        errorMessage = nil
        query = newQuery
        isLoadingMoreSongs = false
        hasMoreSongs = false
        songPageError = nil
        aggregateErrors = []
        songOffset = 0
        cardPages = [:]
        playlistCaches = [:]
        isLoadingMorePlaylists = false
        hasMorePlaylists = false
        playlistPageError = nil
        loadingCards = []
        cardErrors = [:]
        loadedTabs.removeAll()
        snapshots = [:]
        songs = []
        songGroups = []
        artists = []
        albums = []
        playlists = []
    }

    func load(tab: Tab) async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isLoadingMoreSongs = false
        songPageError = nil
        isLoadingMorePlaylists = false
        hasMorePlaylists = false
        playlistPageError = nil
        loadingCards = []
        cardErrors = [:]
        if tab == .playlists {
            await loadPlaylists(for: selectedPlaylistProvider, keyword: trimmed)
            return
        }
        if let saved = snapshots[tab] {
            generation = UUID(); isLoading = false; errorMessage = nil
            songs = saved.songs; artists = saved.artists
            songGroups = saved.songGroups
            albums = saved.albums; playlists = saved.playlists
            songOffset = saved.songOffset; hasMoreSongs = saved.hasMoreSongs
            cardPages = saved.cardPages
            aggregateErrors = saved.aggregateErrors
            return
        }
        let request = UUID()
        generation = request
        isLoading = true
        errorMessage = nil
        defer { if generation == request { isLoading = false } }
        do {
            switch tab {
            case .all:
                if let aggregateSearch {
                    async let songsTask = aggregateSearch(trimmed, 6, 0)
                    async let artistsTask = searchSupported(trimmed, .artists, 10, 0)
                    async let albumsTask = searchSupported(trimmed, .albums, 10, 0)
                    async let playlistsTask = searchSupported(trimmed, .playlists, 10, 0)
                    let result = try await (songsTask, artistsTask, albumsTask, playlistsTask)
                    guard !Task.isCancelled, generation == request,
                          query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                    songOffset = result.0.nextOffset
                    hasMoreSongs = result.0.hasMore
                    aggregateErrors = result.0.errors
                    songGroups = result.0.groups
                    updateCardPage(.artists, count: result.1.artists?.count ?? 0, total: result.1.artistCount, limit: 10)
                    updateCardPage(.albums, count: result.2.albums?.count ?? 0, total: result.2.albumCount, limit: 10)
                    updateCardPage(.playlists, count: result.3.playlists?.count ?? 0, total: result.3.playlistCount, limit: 10)
                    songs = result.0.tracks
                    artists = result.1.artists ?? []
                    albums = result.2.albums ?? []
                    playlists = result.3.playlists ?? []
                } else {
                    async let songsTask = searchSupported(trimmed, .songs, 28, 0)
                    async let artistsTask = searchSupported(trimmed, .artists, 10, 0)
                    async let albumsTask = searchSupported(trimmed, .albums, 10, 0)
                    async let playlistsTask = searchSupported(trimmed, .playlists, 10, 0)
                    let result = try await (songsTask, artistsTask, albumsTask, playlistsTask)
                    guard !Task.isCancelled, generation == request,
                          query.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed else { return }
                    updateSongPage(result.0, limit: 28)
                    updateCardPage(.artists, count: result.1.artists?.count ?? 0, total: result.1.artistCount, limit: 10)
                    updateCardPage(.albums, count: result.2.albums?.count ?? 0, total: result.2.albumCount, limit: 10)
                    updateCardPage(.playlists, count: result.3.playlists?.count ?? 0, total: result.3.playlistCount, limit: 10)
                    songs = result.0.songs ?? []; artists = result.1.artists ?? []
                    songGroups = []
                    albums = result.2.albums ?? []; playlists = result.3.playlists ?? []
                }
            default:
                let type: NeteaseAPI.SearchType
                switch tab {
                case .songs: type = .songs
                case .artists: type = .artists
                case .albums: type = .albums
                default: type = .playlists
                }
                if tab == .songs, let aggregateSearch {
                    let page = await aggregateSearch(trimmed, 20, 0)
                    guard !Task.isCancelled, generation == request else { return }
                    songs = page.tracks
                    songGroups = page.groups
                    songOffset = page.nextOffset
                    hasMoreSongs = page.hasMore
                    aggregateErrors = page.errors
                } else {
                    let limit = tab == .songs ? 100
                        : (tab == .playlists && MusicProviderContext.shared.current == .kugou ? 30 : 50)
                    let result = try await search(trimmed, type, limit, 0)
                    guard !Task.isCancelled, generation == request else { return }
                    switch tab {
                    case .songs:
                        songs = result.songs ?? []
                        songGroups = []
                        updateSongPage(result, limit: 100)
                    case .artists:
                        artists = result.artists ?? []
                        updateCardPage(tab, count: artists.count, total: result.artistCount, limit: 50)
                    case .albums:
                        albums = result.albums ?? []
                        updateCardPage(tab, count: albums.count, total: result.albumCount, limit: 50)
                    default:
                        playlists = result.playlists ?? []
                        updateCardPage(tab, count: playlists.count, total: result.playlistCount, limit: limit)
                    }
                }
            }
            snapshots[tab] = Snapshot(songs: songs, songGroups: songGroups,
                                      artists: artists, albums: albums, playlists: playlists,
                                      songOffset: songOffset, hasMoreSongs: hasMoreSongs, cardPages: cardPages,
                                      aggregateErrors: aggregateErrors)
            loadedTabs.insert(tab)
        } catch {
            guard !Task.isCancelled, generation == request else { return }
            errorMessage = error.localizedDescription
        }
    }

    func selectPlaylistProvider(_ provider: MusicProvider) {
        guard provider.supports(.searchPlaylists), provider != selectedPlaylistProvider else { return }
        selectedPlaylistProvider = provider
        generation = UUID()
        isLoading = false
        isLoadingMorePlaylists = false
        hasMorePlaylists = false
        playlistPageError = nil
        errorMessage = nil
        playlists = []
    }

    private func loadPlaylists(for provider: MusicProvider, keyword: String) async {
        if let cached = playlistCaches[provider] {
            generation = UUID()
            isLoading = false
            errorMessage = nil
            playlists = cached.playlists
            hasMorePlaylists = cached.hasMore
            playlistPageError = nil
            loadedTabs.insert(.playlists)
            return
        }

        let request = UUID()
        generation = request
        isLoading = true
        errorMessage = nil
        playlists = []
        hasMorePlaylists = false
        playlistPageError = nil
        defer { if generation == request { isLoading = false } }
        do {
            let pageSize = 30
            let page = try await playlistSearch(provider, keyword, pageSize, 0)
            guard !Task.isCancelled, generation == request, selectedPlaylistProvider == provider,
                  query.trimmingCharacters(in: .whitespacesAndNewlines) == keyword else { return }
            let hasMore = page.playlists.count == pageSize
                && (page.total.map { page.playlists.count < $0 } ?? true)
            playlistCaches[provider] = PlaylistCache(
                playlists: page.playlists, offset: page.playlists.count, hasMore: hasMore
            )
            playlists = page.playlists
            hasMorePlaylists = hasMore
            loadedTabs.insert(.playlists)
        } catch {
            guard !Task.isCancelled, generation == request, selectedPlaylistProvider == provider else { return }
            errorMessage = error.localizedDescription
        }
    }

    func loadMorePlaylists() async {
        let provider = selectedPlaylistProvider
        guard tab == .playlists, loadedTabs.contains(.playlists), hasMorePlaylists,
              !isLoading, !isLoadingMorePlaylists,
              let cached = playlistCaches[provider] else { return }
        let request = generation
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageSize = 30
        isLoadingMorePlaylists = true
        playlistPageError = nil
        defer { if generation == request { isLoadingMorePlaylists = false } }
        do {
            let page = try await playlistSearch(provider, keyword, pageSize, cached.offset)
            guard !Task.isCancelled, generation == request, tab == .playlists,
                  selectedPlaylistProvider == provider else { return }
            let added = Self.appendUnique(page.playlists, to: &playlists)
            let offset = cached.offset + page.playlists.count
            let hasMore = added > 0 && page.playlists.count == pageSize
                && (page.total.map { offset < $0 } ?? true)
            playlistCaches[provider] = PlaylistCache(playlists: playlists, offset: offset, hasMore: hasMore)
            hasMorePlaylists = hasMore
        } catch {
            guard !Task.isCancelled, generation == request, tab == .playlists,
                  selectedPlaylistProvider == provider else { return }
            playlistPageError = error.localizedDescription
        }
    }

    private static func searchPlaylists(on provider: MusicProvider, keyword: String,
                                        limit: Int, offset: Int) async throws -> PlaylistSearchPage {
        if provider == .netease {
            let result = try await NeteaseAPI.searchNetease(keyword, type: .playlists, limit: limit, offset: offset)
            return PlaylistSearchPage(playlists: result.playlists ?? [], total: result.playlistCount)
        }

        let items: [ProviderPlaylist]
        let total: Int?
        switch provider {
        case .qq:
            let result = try await QQMusicAPI.shared.catalogSearch(
                keyword: keyword, type: .playlists, limit: limit, offset: offset
            )
            items = result.playlists
            total = result.total
        case .kugou:
            let pageSize = 30
            items = try await KugouMusicAPI.shared.searchPlaylists(
                keyword: keyword, page: offset / pageSize + 1, limit: pageSize
            )
            total = nil
        case .qishui:
            let result = try await QishuiMusicAPI.shared.search(
                keyword: keyword, type: .playlists, limit: limit, offset: offset
            )
            items = result.playlists
            total = result.total
        case .bodian:
            let result = try await BodianMusicAPI.shared.searchPlaylists(
                keyword: keyword, limit: limit, offset: offset
            )
            items = result.playlists
            total = result.total
        case .netease:
            items = []
            total = nil
        }
        return PlaylistSearchPage(
            playlists: try items.map { try PlatformMusicAPI.shared.playlist($0) },
            total: total
        )
    }

    private func updateSongPage(_ result: NeteaseAPI.SearchResult, limit: Int) {
        let count = result.songs?.count ?? 0
        songOffset = count
        hasMoreSongs = count == limit && (result.songCount.map { count < $0 } ?? true)
    }

    func loadMoreSongs() async {
        let activeTab = tab
        guard activeTab == .all || activeTab == .songs,
              loadedTabs.contains(activeTab), hasMoreSongs, !isLoading, !isLoadingMoreSongs else { return }
        let request = generation
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let offset = songOffset
        let limit = aggregateSearch == nil ? (activeTab == .all ? 28 : 100) : (activeTab == .all ? 6 : 20)
        isLoadingMoreSongs = true
        songPageError = nil
        defer { if generation == request { isLoadingMoreSongs = false } }
        do {
            if let aggregateSearch {
                let page = await aggregateSearch(keyword, limit, offset)
                guard !Task.isCancelled, generation == request, tab == activeTab else { return }
                var seen = Set(songs.map(\.id))
                let additions = page.tracks.filter { seen.insert($0.id).inserted }
                songs.append(contentsOf: additions)
                songGroups = Self.merging(page.groups, into: songGroups)
                songOffset = page.nextOffset
                hasMoreSongs = page.hasMore && !additions.isEmpty
                aggregateErrors = page.errors
                if songs.isEmpty, !aggregateErrors.isEmpty {
                    songPageError = aggregateErrors.joined(separator: "\n")
                }
            } else {
                let result = try await search(keyword, .songs, limit, offset)
                guard !Task.isCancelled, generation == request, tab == activeTab else { return }
                let page = result.songs ?? []
                var seen = Set(songs.map(\.id))
                let additions = page.filter { seen.insert($0.id).inserted }
                songs.append(contentsOf: additions)
                songOffset += page.count
                hasMoreSongs = !additions.isEmpty && page.count == limit
                    && (result.songCount.map { songOffset < $0 } ?? true)
            }
            snapshots[activeTab] = Snapshot(songs: songs, songGroups: songGroups, artists: artists,
                albums: albums, playlists: playlists, songOffset: songOffset,
                hasMoreSongs: hasMoreSongs, cardPages: cardPages,
                aggregateErrors: aggregateErrors)
        } catch {
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            songPageError = error.localizedDescription
        }
    }

    private func updateCardPage(_ kind: Tab, count: Int, total: Int?, limit: Int) {
        cardPages[kind] = CardPage(offset: count,
            hasMore: count == limit && (total.map { count < $0 } ?? true))
    }

    func horizontalLoading(for kind: Tab) -> HorizontalPageLoading {
        .init(hasMore: cardPages[kind]?.hasMore ?? false,
              isLoading: loadingCards.contains(kind), error: cardErrors[kind],
              loadMore: { [weak self] in await self?.loadMoreCards(kind) }, revision: cardPages[kind]?.offset ?? 0)
    }

    func loadMoreCards(_ kind: Tab) async {
        let activeTab = tab
        guard [.artists, .albums, .playlists].contains(kind),
              activeTab == .all || activeTab == kind,
              loadedTabs.contains(activeTab), !isLoading, !loadingCards.contains(kind),
              let page = cardPages[kind], page.hasMore else { return }
        let request = generation
        let limit = activeTab == .all ? 10
            : (kind == .playlists && MusicProviderContext.shared.current == .kugou ? 30 : 50)
        let type: NeteaseAPI.SearchType = kind == .artists ? .artists : kind == .albums ? .albums : .playlists
        loadingCards.insert(kind)
        cardErrors[kind] = nil
        defer { if generation == request { loadingCards.remove(kind) } }
        do {
            let result = try await search(query.trimmingCharacters(in: .whitespacesAndNewlines), type, limit, page.offset)
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            let count: Int
            let total: Int?
            let added: Int
            switch kind {
            case .artists:
                count = result.artists?.count ?? 0; total = result.artistCount
                added = Self.appendUnique(result.artists ?? [], to: &artists)
            case .albums:
                count = result.albums?.count ?? 0; total = result.albumCount
                added = Self.appendUnique(result.albums ?? [], to: &albums)
            default:
                count = result.playlists?.count ?? 0; total = result.playlistCount
                added = Self.appendUnique(result.playlists ?? [], to: &playlists)
            }
            let offset = page.offset + count
            cardPages[kind] = CardPage(offset: offset,
                hasMore: added > 0 && count == limit && (total.map { offset < $0 } ?? true))
            snapshots[activeTab] = Snapshot(songs: songs, songGroups: songGroups, artists: artists,
                albums: albums, playlists: playlists, songOffset: songOffset,
                hasMoreSongs: hasMoreSongs, cardPages: cardPages, aggregateErrors: aggregateErrors)
        } catch {
            guard !Task.isCancelled, generation == request, tab == activeTab else { return }
            cardErrors[kind] = error.localizedDescription
        }
    }

    private static func appendUnique<Item: Identifiable>(_ page: [Item], to items: inout [Item]) -> Int {
        var seen = Set(items.map(\.id))
        let additions = page.filter { seen.insert($0.id).inserted }
        items += additions
        return additions.count
    }

    private struct ProviderSongSearchPage {
        let source: String
        let tracks: [Track]
        let hasMore: Bool
        let error: String?
    }

    static func aggregateSongs(_ keyword: String, limit: Int, offset: Int) async -> AggregateSongsPage {
        async let netease = searchSongs(on: .netease, keyword: keyword, limit: limit, offset: offset)
        async let qq = searchSongs(on: .qq, keyword: keyword, limit: limit, offset: offset)
        async let kugou = searchSongs(on: .kugou, keyword: keyword, limit: limit, offset: offset)
        async let qishui = searchSongs(on: .qishui, keyword: keyword, limit: limit, offset: offset)
        async let bodian = searchSongs(on: .bodian, keyword: keyword, limit: limit, offset: offset)
        async let musicFree = ExternalPluginRegistry.musicFree.searchSongs(keyword, limit: limit, offset: offset)
        async let myGo = ExternalPluginRegistry.myGo.searchSongs(keyword, limit: limit, offset: offset)
        #if os(iOS)
        async let bilibili = searchBilibili(keyword: keyword, limit: limit, offset: offset)
        var pages = await [netease, qq, kugou, qishui, bodian, bilibili]
        #else
        var pages = await [netease, qq, kugou, qishui, bodian]
        #endif
        let externalPages = await musicFree + myGo
        let externalTracks = externalPages.flatMap(\.tracks)
        Task { @MainActor in
            await AccountStore.shared.refreshExternalFavoriteStatus(for: externalTracks)
        }
        pages.append(contentsOf: externalPages.map {
            ProviderSongSearchPage(source: $0.source, tracks: $0.tracks,
                                  hasMore: $0.hasMore, error: $0.error)
        })
        let currentProvider = MusicProviderContext.shared.current
        let ordered = pages.sorted {
            if $0.source == currentProvider.name { return true }
            if $1.source == currentProvider.name { return false }
            return $0.source < $1.source
        }
        let groups = ordered.compactMap { page in
            page.tracks.isEmpty ? nil : SearchSongGroup(source: page.source, tracks: page.tracks)
        }
        return AggregateSongsPage(groups: groups, nextOffset: offset + limit,
                                  hasMore: pages.contains(where: \.hasMore),
                                  errors: pages.compactMap(\.error))
    }

    private static func searchSongs(on provider: MusicProvider, keyword: String,
                                    limit: Int, offset: Int) async -> ProviderSongSearchPage {
        do {
            if provider == .netease {
                let result = try await NeteaseAPI.searchNetease(keyword, type: .songs, limit: limit, offset: offset)
                let tracks = result.songs ?? []
                let hasMore: Bool
                if let total = result.songCount {
                    hasMore = offset + tracks.count < total
                } else {
                    hasMore = tracks.count == limit
                }
                return .init(source: provider.name, tracks: tracks, hasMore: hasMore, error: nil)
            }

            let songs: [ProviderSong]
            let hasMore: Bool
            switch provider {
            case .qq:
                songs = try await QQMusicAPI.shared.searchSongs(keyword: keyword, limit: limit, offset: offset)
                hasMore = songs.count == limit
            case .kugou:
                let results = try await KugouMusicAPI.shared.searchSongs(
                    keyword: keyword, limit: min(offset + limit, 100)
                )
                songs = Array(results.dropFirst(offset).prefix(limit))
                hasMore = results.count >= offset + limit && songs.count == limit
            case .qishui:
                let result = try await QishuiMusicAPI.shared.search(
                    keyword: keyword, type: .songs, limit: limit, offset: offset
                )
                songs = result.songs
                if let total = result.total {
                    hasMore = offset + songs.count < total
                } else {
                    hasMore = songs.count == limit
                }
            case .bodian:
                let result = try await BodianMusicAPI.shared.searchSongs(
                    keyword: keyword, limit: limit, offset: offset
                )
                songs = result.songs
                if let total = result.total {
                    hasMore = offset + songs.count < total
                } else {
                    hasMore = songs.count == limit
                }
            case .netease:
                return .init(source: provider.name, tracks: [], hasMore: false, error: nil)
            }
            let tracks = try songs.map { try PlatformMusicAPI.shared.register($0) }
            return .init(source: provider.name, tracks: tracks, hasMore: hasMore, error: nil)
        } catch {
            return .init(source: provider.name, tracks: [], hasMore: false,
                          error: "\(provider.name)：\(error.localizedDescription)")
        }
    }

    #if os(iOS)
    private static func searchBilibili(keyword: String, limit: Int, offset: Int) async -> ProviderSongSearchPage {
        do {
            let videos = try await BilibiliIOSAPI.shared.search(
                keyword, page: max(1, offset / max(limit, 1) + 1), pageSize: limit
            )
            var tracks: [Track] = []
            var detailErrors: [String] = []
            for video in videos {
                do {
                    let detailed = video.parts.isEmpty
                        ? try await BilibiliIOSAPI.shared.video(bvid: video.bvid)
                        : video
                    tracks.append(try BilibiliPlaybackController.previewTrack(detailed))
                } catch {
                    detailErrors.append(error.localizedDescription)
                }
            }
            let error = detailErrors.isEmpty ? nil : "哔哩哔哩：\(detailErrors.joined(separator: "；"))"
            return .init(source: "哔哩哔哩", tracks: tracks, hasMore: videos.count == limit, error: error)
        } catch {
            return .init(source: "哔哩哔哩", tracks: [], hasMore: false,
                          error: "哔哩哔哩：\(error.localizedDescription)")
        }
    }
    #endif

    private static func merging(_ additions: [SearchSongGroup],
                                into existing: [SearchSongGroup]) -> [SearchSongGroup] {
        var merged = existing
        for addition in additions {
            guard let index = merged.firstIndex(where: { $0.id == addition.id }) else {
                merged.append(addition)
                continue
            }
            let knownIDs = Set(merged[index].tracks.map(\.id))
            merged[index] = SearchSongGroup(source: addition.source,
                tracks: merged[index].tracks + addition.tracks.filter { !knownIDs.contains($0.id) })
        }
        return merged
    }
}

struct SearchView: View {
    private var phoneLayout = PhonePageLayout()
    @StateObject private var model: SearchViewModel
    @State private var searchText: String = ""
    @State private var searchKeywords: [String] = []
    @FocusState private var searchFocused: Bool
    @Binding private var focusRequested: Bool
    #if os(iOS)
    @Environment(\.iPadChrome) private var iPadChrome
    #endif

    init(query: String, focusRequested: Binding<Bool> = .constant(false)) {
        _focusRequested = focusRequested
        _model = StateObject(wrappedValue: SearchViewModel(
            query: query,
            aggregateSearch: { keyword, limit, offset in
                await SearchViewModel.aggregateSongs(keyword, limit: limit, offset: offset)
            }
        ))
        _searchText = State(initialValue: query)
    }

    var body: some View {
        searchPage
        .onSubmit(of: .search) {
            model.setQuery(searchText)
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .pad, iPadChrome == .legacy {
                searchFocused = false
            }
            #endif
        }
        .onChange(of: searchText) { newValue in
            model.setQuery(newValue)
        }
        .appRootNavigationTitle(searchText.isEmpty
                                ? String(localized: "探索")
                                : String(localized: "搜索：\(searchText)"))
        .task(id: "\(model.tab.rawValue):\(searchText)") {
            do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            await model.load(tab: model.tab)
        }
        .task(id: "\(MusicProviderContext.shared.current.rawValue):keywords:\(searchText)") {
            searchKeywords = []
            let provider = MusicProviderContext.shared.current
            let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard provider.supports(.searchSuggestions) else { return }
            do {
                try await Task.sleep(for: .milliseconds(250))
                let items = try await SearchKeywords.load(provider: provider, keyword: keyword)
                guard !Task.isCancelled, keyword == searchText.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
                searchKeywords = Array(items.filter { $0 != keyword }.prefix(8))
            } catch { }
        }
        .overlay(alignment: .top) {
            if let error = model.errorMessage {
                ErrorStateView(message: error) { Task { await model.load(tab: model.tab) } }
            }
        }
    }

    @ViewBuilder
    private var searchPage: some View {
        if phoneLayout.isEnabled {
            // The field scrolls with the page instead of living in the tab bar.
            searchContent
        } else {
            #if os(iOS)
            searchContent
            #else
            VStack(spacing: 0) {
                inlineSearchField
                    .padding(.horizontal, Theme.Layout.contentInset)
                    .pageHeaderTopPadding(8)
                    .padding(.bottom, Theme.Spacing.component)
                searchContent
            }
            #endif
        }
    }

    private var inlineSearchField: some View {
        HStack(spacing: Theme.Spacing.small) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("搜索歌曲、歌手、专辑、歌单", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                #if os(iOS)
                .submitLabel(.search)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
                .onSubmit { searchFocused = false }
                .accessibilityLabel("搜索歌曲、歌手、专辑、歌单")
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除搜索")
            }
        }
        .padding(.leading, Theme.Spacing.component)
        .padding(.trailing, searchText.isEmpty ? 16 : 4)
        .frame(minHeight: 48)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("iPadSearchBar")
        .task(id: focusRequested) {
            guard focusRequested else { return }
            // Only a sidebar click requests focus. Consume it once the field is
            // visible so returning from a pushed destination cannot replay it.
            await Task.yield()
            guard !Task.isCancelled, focusRequested else { return }
            focusRequested = false
            #if os(macOS)
            // On iPad, opening Explore must not raise the keyboard; the field
            // focuses only when tapped.
            searchFocused = true
            #endif
        }
        .onDisappear { searchFocused = false }
    }

    @ViewBuilder
    private var searchContent: some View {
        mixedResults
    }

    private var mixedResults: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                #if os(iOS)
                if UIDevice.current.userInterfaceIdiom == .pad || phoneLayout.isEnabled {
                    inlineSearchField
                        .padding(.horizontal, phoneLayout.contentInset)
                        .pageHeaderTopPadding(8)
                }
                #else
                if phoneLayout.isEnabled {
                    inlineSearchField
                        .padding(.horizontal, phoneLayout.contentInset)
                        .pageHeaderTopPadding(8)
                }
                #endif
                if !searchKeywords.isEmpty {
                    keywordChips
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("searchKeywordChips")
                        .accessibilityLabel(searchText.isEmpty ? "热搜" : "搜索建议")
                }
                if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                    tabPicker

                    Group {
                        if model.isLoading && currentEmpty {
                            if model.tab == .all || model.tab == .songs {
                                MusicLibraryLoadingView(rowsPerColumn: 7, scrollsHorizontally: model.tab == .all,
                                                        showsHorizontalPanel: searchSongsShowPanel)
                            } else {
                                ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                            }
                        } else {
                            tabContent
                        }
                    }
                    .contentCrossfade(on: model.tab)
                    .loadingCrossfade(model.isLoading && currentEmpty)
                } else {
                    // 探索 has no separate 精选 page in any layout: browse here.
                    ExploreShelves()
                }
                PlayerClearanceSpacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Shared scrolling gives the row room for a finger's contact radius on
    /// iPadOS 16; the minimum width and spacing keep one finger contact from
    /// also covering the neighbouring chip, which iOS 16 resolves as no tap.
    private var keywordChips: some View {
        ScenePreservingScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(searchKeywords, id: \.self) { keyword in
                    Button { applyKeyword(keyword) } label: {
                        Text(keyword).frame(minWidth: 52)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    /// End text input before replacing the query: an active iPad input
    /// session can otherwise keep its own text and swallow the chip tap.
    private func applyKeyword(_ keyword: String) {
        searchFocused = false
        searchText = keyword
        model.setQuery(keyword)
    }

    private var tabPicker: some View {
        Picker("", selection: $model.tab) {
            ForEach(SearchViewModel.Tab.allCases.filter { SearchViewModel.supports($0, provider: MusicProviderContext.shared.current) }) { tab in
                Text(LocalizedStringKey(tab.rawValue)).tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.control)
    }

    private var currentEmpty: Bool {
        switch model.tab {
        case .all:
            return model.songs.isEmpty && model.artists.isEmpty
                && model.albums.isEmpty && model.playlists.isEmpty
        case .songs: return model.songs.isEmpty
        case .artists: return model.artists.isEmpty
        case .albums: return model.albums.isEmpty
        case .playlists: return model.playlists.isEmpty
        }
    }

    @ViewBuilder
    private func songResults(_ tracks: [Track]) -> some View {
        MusicTrackPanel(tracks: tracks, onLastTrackAppear: requestMoreSongs, showsLikeButton: true)
    }

    @ViewBuilder
    private func aggregateSongGroups(horizontal: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            ForEach(model.songGroups) { group in
                VStack(alignment: .leading, spacing: Theme.Spacing.control) {
                    SectionHeader(title: LocalizedStringKey(group.source))
                        .padding(.horizontal, Theme.Layout.contentInset)
                    MusicTrackPanel(
                        tracks: group.tracks,
                        scrollsHorizontally: horizontal,
                        showsHorizontalPanel: searchSongsShowPanel,
                        onLastTrackAppear: !horizontal && group.id == model.songGroups.last?.id
                            ? requestMoreSongs : nil,
                        horizontalLoading: horizontal && group.id == model.songGroups.last?.id
                            ? .init(hasMore: model.hasMoreSongs, isLoading: model.isLoadingMoreSongs,
                                    error: model.songPageError, loadMore: { await model.loadMoreSongs() })
                            : HorizontalPageLoading(),
                        showsLikeButton: true
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var aggregateErrorNotice: some View {
        if !model.aggregateErrors.isEmpty {
            Text("部分平台搜索失败：\(model.aggregateErrors.joined(separator: "；"))")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func requestMoreSongs() {
        guard model.songPageError == nil else { return }
        Task { await model.loadMoreSongs() }
    }

    @ViewBuilder
    private var songPageFooter: some View {
        if model.isLoadingMoreSongs, model.tab == .songs {
            MusicLibraryLoadingView(rowsPerColumn: 2)
        } else if model.songPageError != nil {
            Button("加载更多失败，点击重试") {
                Task { await model.loadMoreSongs() }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var searchSongsShowPanel: Bool { !phoneLayout.isEnabled }

    @ViewBuilder
    private var tabContent: some View {
        switch model.tab {
        case .all:
            aggregateErrorNotice
            if !model.songs.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    SectionHeader(title: "单曲") {
                        model.tab = .songs
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    if model.songGroups.isEmpty {
                        MusicTrackPanel(tracks: model.songs, scrollsHorizontally: true,
                                        showsHorizontalPanel: searchSongsShowPanel,
                                        horizontalLoading: .init(hasMore: model.hasMoreSongs,
                                            isLoading: model.isLoadingMoreSongs, error: model.songPageError,
                                            loadMore: { await model.loadMoreSongs() }),
                                        showsLikeButton: true)
                    } else {
                        aggregateSongGroups(horizontal: true)
                    }
                }
            }
            if !model.artists.isEmpty {
                Shelf(title: "歌手", seeAll: { model.tab = .artists },
                      itemCount: model.artists.count, resetKey: model.artists.first?.id,
                      loading: model.horizontalLoading(for: .artists), circularCover: true, cardWidth: 140) { visibleCount in
                    artistCards(model.artists.prefix(visibleCount))
                }
            }
            if !model.albums.isEmpty {
                Shelf(title: "专辑", seeAll: { model.tab = .albums },
                      itemCount: model.albums.count, resetKey: model.albums.first?.id,
                      loading: model.horizontalLoading(for: .albums)) { visibleCount in
                    albumCards(model.albums.prefix(visibleCount))
                }
            }
            if !model.playlists.isEmpty {
                Shelf(title: "歌单", seeAll: { model.tab = .playlists },
                      itemCount: model.playlists.count, resetKey: model.playlists.first?.id,
                      loading: model.horizontalLoading(for: .playlists)) { visibleCount in
                    playlistCards(model.playlists.prefix(visibleCount))
                }
            }
            ExternalPluginCatalogSearchView(query: model.query, mediaKind: .artist, compact: true)
            ExternalPluginCatalogSearchView(query: model.query, mediaKind: .album, compact: true)
            ExternalPluginCatalogSearchView(query: model.query, mediaKind: .playlist, compact: true)
            ExternalPluginCatalogSearchView(query: model.query, mediaKind: .show, compact: true)
            if currentEmpty, !model.isLoading,
               !ExternalPluginRegistry.musicFree.plugins.contains(where: \.isEnabled),
               !ExternalPluginRegistry.myGo.plugins.contains(where: \.isEnabled) {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关结果")
                    .frame(minHeight: 300)
            }
        case .songs:
            aggregateErrorNotice
            if model.songs.isEmpty && !model.isLoading {
                EmptyStateView(icon: "magnifyingglass", title: "没有找到相关歌曲")
                    .frame(minHeight: 300)
            } else if model.songGroups.isEmpty {
                songResults(model.songs)
            } else {
                aggregateSongGroups(horizontal: false)
            }
            songPageFooter
        case .artists:
            CardGrid(minWidth: 140, fixedColumnWidth: false) {
                artistCards(model.artists)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            ExternalPluginCatalogSearchView(query: model.query, mediaKind: .artist)
        case .albums:
            CardGrid {
                albumCards(model.albums)
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            ExternalPluginCatalogSearchView(query: model.query, mediaKind: .album)
        case .playlists:
            VStack(spacing: Theme.Spacing.section) {
                playlistPlatformPicker
                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity).padding()
                } else if !model.playlists.isEmpty {
                    CardGrid {
                        playlistCards(model.playlists) {
                            Task { await model.loadMorePlaylists() }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                    playlistPageFooter
                } else if !ExternalPluginRegistry.musicFree.plugins.contains(where: \.isEnabled),
                          !ExternalPluginRegistry.myGo.plugins.contains(where: \.isEnabled) {
                    EmptyStateView(icon: "music.note.list", title: "没有找到相关歌单")
                        .frame(minHeight: 300)
                }
                ExternalPluginCatalogSearchView(query: model.query, mediaKind: .playlist)
            }
        }
    }

    private func artistCards(_ items: some Collection<ArtistSummary>) -> some View {
        ForEach(Array(items)) { artist in
            // Use the shared route so pushed pages receive iPad clearance,
            // the back row, and navigation-path lifecycle handling.
            NavigationLink(value: Destination.artist(artist.id)) {
                VStack(spacing: Theme.Spacing.small) {
                    CachedAsyncImage(url: artist.picUrl?.resizedImageURL(256))
                        .frame(width: 128, height: 128)
                        .clipShape(Circle())
                    Text(artist.name)
                        .font(Theme.Typography.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                .frame(width: 140)
            }
            .buttonStyle(.plain)
        }
    }

    private func albumCards(_ items: some Collection<AlbumSummary>) -> some View {
        ForEach(Array(items)) { album in
            NavigationLink(value: Destination.album(album.id)) {
                CoverCardBody(
                    coverURL: album.picUrl?.resizedImageURL(384),
                    title: album.name,
                    subtitle: album.artistName
                )
            }
            .buttonStyle(.plain)
        }
    }

    private var playlistPlatformPicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: Theme.Spacing.small) {
                ForEach(MusicProvider.allCases.filter { $0.supports(.searchPlaylists) }) { provider in
                    Button {
                        model.selectPlaylistProvider(provider)
                        Task { await model.load(tab: .playlists) }
                    } label: {
                        Text(provider.name)
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(model.selectedPlaylistProvider == provider ? .white : .primary)
                            .padding(.horizontal, Theme.Spacing.control)
                            .padding(.vertical, Theme.Spacing.tight)
                            .background(
                                model.selectedPlaylistProvider == provider
                                    ? Color.accentColor
                                    : Color.secondary.opacity(0.12),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.selectedPlaylistProvider == provider ? .isSelected : [])
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .scrollIndicators(.hidden)
        .accessibilityLabel("搜索歌单平台")
    }

    private func playlistCards(
        _ items: some Collection<PlaylistSummary>,
        onLastPlaylistAppear: (() -> Void)? = nil
    ) -> some View {
        let playlists = Array(items)
        return ForEach(playlists) { playlist in
            NavigationLink(value: Destination.playlist(playlist.id)) {
                PlaylistCoverCard(playlist: playlist)
            }
            .buttonStyle(.plain)
            .simultaneousGesture(TapGesture().onEnded {
                guard let provider = PlatformMusicAPI.shared.playlistProvider(for: playlist.id),
                      provider != MusicProviderContext.shared.current else { return }
                MusicProviderContext.shared.activate(provider)
            })
            .onAppear {
                guard playlist.id == playlists.last?.id else { return }
                onLastPlaylistAppear?()
            }
        }
    }

    private var playlistPageFooter: some View {
        return Group {
            if model.isLoadingMorePlaylists {
                ProgressView().frame(maxWidth: .infinity).padding()
            } else if model.playlistPageError != nil {
                Button("加载更多失败，点击重试") {
                    Task { await model.loadMorePlaylists() }
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
