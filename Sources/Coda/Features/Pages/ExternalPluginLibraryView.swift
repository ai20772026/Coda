import SwiftUI

struct ExternalPluginLibraryView: View {
    let pluginID: String
    @ObservedObject var store: ExternalPluginStore

    @State private var recent: [Track] = []
    @State private var playlists: [ExternalPluginCatalogItem] = []
    @State private var albums: [ExternalPluginCatalogItem] = []
    @State private var shows: [ExternalPluginCatalogItem] = []
    @State private var stations: [ExternalPluginCatalogItem] = []
    @State private var errors: [String: String] = [:]
    @State private var newPlaylistName = ""
    @State private var renameTarget: ExternalPluginCatalogItem?
    @State private var renameValue = ""
    @State private var isLoading = false
    @State private var isCreatingPlaylist = false

    private var plugin: ExternalPlugin? { store.plugins.first(where: { $0.id == pluginID }) }

    var body: some View {
        List {
            Section("音源") {
                NavigationLink(destination: ExternalPluginBrowseView(reference: .init(
                    pluginID: pluginID, pluginKind: .myGo, page: "__home__",
                    title: plugin?.name ?? "MyGo", payload: nil
                ))) {
                    Label("音源主页", systemImage: "square.grid.2x2")
                }
                Button {
                    Task { await reload() }
                } label: {
                    Label(isLoading ? "正在刷新…" : "刷新资料库", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading || plugin?.isEnabled != true)
            }

            if !recent.isEmpty || errors["recent"] != nil {
                Section("最近播放") {
                    if let error = errors["recent"] { Text(error).foregroundStyle(.secondary) }
                    ForEach(recent) { track in
                        trackRow(track)
                    }
                }
            }

            Section {
                HStack {
                    TextField("新建歌单名称", text: $newPlaylistName)
                    Button("创建") { Task { await createPlaylist() } }
                        .disabled(isCreatingPlaylist || newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let error = errors["playlists"] { Text(error).foregroundStyle(.secondary) }
                ForEach(playlists) { playlist in
                    NavigationLink(destination: ExternalPluginMediaDetailView(reference: playlist.reference)) {
                        HStack(spacing: Theme.Spacing.control) {
                            CachedAsyncImage(url: playlist.reference.imageURL?.resizedImageURL(128))
                                .frame(width: 48, height: 48)
                                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small))
                            VStack(alignment: .leading) {
                                Text(playlist.reference.title)
                                Text(playlist.reference.subtitle)
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                    }
                    .contextMenu {
                        if playlist.reference.isMine && !playlist.reference.isFixed {
                            Button("重命名") {
                                renameTarget = playlist
                                renameValue = playlist.reference.title
                            }
                            Button("删除歌单", role: .destructive) {
                                Task { await deletePlaylist(playlist) }
                            }
                        }
                    }
                }
            } header: {
                Text("我的歌单")
            }

            if !albums.isEmpty || errors["albums"] != nil {
                Section("已收藏专辑") {
                    if let error = errors["albums"] { Text(error).foregroundStyle(.secondary) }
                    ForEach(albums) { album in
                        NavigationLink(destination: ExternalPluginMediaDetailView(reference: album.reference)) {
                            Label(album.reference.title, systemImage: "square.stack")
                        }
                    }
                    if albumsHasMore {
                        Button("加载更多专辑") { Task { await loadMoreAlbums() } }
                    }
                }
            }

            if !shows.isEmpty || errors["shows"] != nil {
                Section("节目") {
                    if let error = errors["shows"] { Text(error).foregroundStyle(.secondary) }
                    ForEach(shows) { show in
                        NavigationLink(destination: ExternalPluginMediaDetailView(reference: show.reference)) {
                            Label(show.reference.title, systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                }
            }

            if !stations.isEmpty || errors["stations"] != nil {
                Section("电台") {
                    if let error = errors["stations"] { Text(error).foregroundStyle(.secondary) }
                    ForEach(stations) { station in
                        NavigationLink(destination: ExternalPluginMediaDetailView(reference: station.reference)) {
                            Label(station.reference.title, systemImage: "radio")
                        }
                    }
                }
            }

            Section("我的收藏") {
                Button("刷新我的收藏") {
                    Task {
                        do { try await store.refreshLikedTracks(pluginID) }
                        catch { errors["liked"] = error.localizedDescription }
                    }
                }
                if !store.likedTracks[pluginID, default: []].isEmpty {
                    ForEach(store.likedTracks[pluginID, default: []]) { track in
                        trackRow(track)
                    }
                    if store.likedMore[pluginID] == true {
                        Button("加载更多收藏") {
                            Task {
                                do {
                                    try await store.refreshLikedTracks(pluginID,
                                        offset: store.likedTracks[pluginID]?.count ?? 0)
                                } catch { errors["liked"] = error.localizedDescription }
                            }
                        }
                    }
                    if let error = errors["liked"] { Text(error).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle(plugin?.name ?? "MyGo 音源")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { await reload() }
        .alert("重命名歌单", isPresented: Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )) {
            TextField("歌单名称", text: $renameValue)
            Button("保存") { Task { await renamePlaylist() } }
            Button("取消", role: .cancel) { renameTarget = nil }
        }
    }

    @State private var albumsHasMore = false

    private func trackRow(_ track: Track) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                Text(track.name).lineLimit(1)
                Text(track.artistNames).font(Theme.Typography.caption)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                PlayerService.shared.play(tracks: [track], source: .none)
            } label: {
                Image(systemName: "play.fill")
            }
            .buttonStyle(.borderless)
        }
    }

    private func reload() async {
        guard !isLoading else { return }
        isLoading = true
        errors = [:]
        defer { isLoading = false }
        async let recentResult = capture { try await store.recentTracks(pluginID: pluginID) }
        async let playlistResult = capture { try await store.myGoPlaylists(pluginID: pluginID) }
        async let albumResult = capture { try await store.myGoSavedAlbums(pluginID: pluginID) }
        async let showResult = capture { try await store.myGoShows(pluginID: pluginID) }
        async let stationResult = capture { try await store.myGoStations(pluginID: pluginID) }
        switch await recentResult {
        case .success(let value): recent = value
        case .failure(let error): errors["recent"] = error.localizedDescription
        }
        switch await playlistResult {
        case .success(let value): playlists = value
        case .failure(let error): errors["playlists"] = error.localizedDescription
        }
        switch await albumResult {
        case .success(let value): albums = value.items; albumsHasMore = value.hasMore
        case .failure(let error): errors["albums"] = error.localizedDescription
        }
        switch await showResult {
        case .success(let value): shows = value
        case .failure(let error): errors["shows"] = error.localizedDescription
        }
        switch await stationResult {
        case .success(let value): stations = value
        case .failure(let error): errors["stations"] = error.localizedDescription
        }
    }

    private func capture<Value>(_ operation: () async throws -> Value) async -> Result<Value, Error> {
        do { return .success(try await operation()) }
        catch { return .failure(error) }
    }

    private func loadMoreAlbums() async {
        do {
            let result = try await store.myGoSavedAlbums(pluginID: pluginID, offset: albums.count)
            var known = Set(albums.map(\.id))
            albums.append(contentsOf: result.items.filter { known.insert($0.id).inserted })
            albumsHasMore = result.hasMore
        } catch { errors["albums"] = error.localizedDescription }
    }

    private func createPlaylist() async {
        guard !isCreatingPlaylist else { return }
        isCreatingPlaylist = true
        defer { isCreatingPlaylist = false }
        do {
            _ = try await store.createMyGoPlaylist(
                pluginID: pluginID, name: newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines))
            newPlaylistName = ""
            playlists = try await store.myGoPlaylists(pluginID: pluginID)
        } catch { errors["playlists"] = error.localizedDescription }
    }

    private func renamePlaylist() async {
        guard let target = renameTarget else { return }
        do {
            try await store.renameMyGoPlaylist(
                pluginID: pluginID, playlistID: target.reference.remoteID,
                name: renameValue.trimmingCharacters(in: .whitespacesAndNewlines))
            playlists = try await store.myGoPlaylists(pluginID: pluginID)
            renameTarget = nil
        } catch { errors["playlists"] = error.localizedDescription }
    }

    private func deletePlaylist(_ playlist: ExternalPluginCatalogItem) async {
        do {
            try await store.deleteMyGoPlaylist(pluginID: pluginID, playlistID: playlist.reference.remoteID)
            playlists.removeAll { $0.id == playlist.id }
        } catch { errors["playlists"] = error.localizedDescription }
    }
}
