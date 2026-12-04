import SwiftUI

struct ExternalPluginMediaDetailView: View {
    let reference: ExternalPluginMediaReference

    @Environment(\.dismiss) private var dismiss
    @State private var detail: ExternalPluginMediaPage?
    @State private var tracks: [Track] = []
    @State private var nextOffset = 0
    @State private var hasMore = false
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?
    @State private var playlistName = ""
    @State private var playlistActionError: String?
    @State private var confirmsDeletePlaylist = false
    @State private var relationshipEnabled = false
    @State private var isUpdatingRelationship = false

    private let player = PlayerService.shared

    private var canEditPlaylist: Bool {
        reference.pluginKind == .myGo && reference.mediaKind == .playlist
            && reference.isMine && !reference.isFixed
    }

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if let detail {
                    header(detail)
                    if hasRelationshipAction {
                        relationshipButton
                    }
                    if canEditPlaylist {
                        playlistControls
                    }
                    if !detail.related.isEmpty {
                        relatedAlbums(detail.related)
                    }
                    if !tracks.isEmpty {
                        if canEditPlaylist {
                            editablePlaylistTracks
                        } else {
                            MusicTrackPanel(tracks: tracks, onLastTrackAppear: requestMore)
                        }
                    } else if !isLoading {
                        EmptyStateView(icon: "music.note", title: "此页面暂无歌曲")
                            .frame(minHeight: 180)
                    }
                    if isLoadingMore {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                    } else if hasMore {
                        Button("加载更多") { Task { await loadMore() } }
                            .frame(maxWidth: .infinity)
                    }
                } else if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 320)
                } else if let errorMessage {
                    ErrorStateView(message: errorMessage) {
                        Task { await load(reset: true) }
                    }
                    .frame(minHeight: 320)
                }
                PlayerClearanceSpacer()
            }
        }
        .musicLibraryArtworkBackground(detail?.imageURL)
        .musicLibraryNavigationTitle(detail?.title ?? reference.title, enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task(id: reference) { await load(reset: true) }
        .alert("删除歌单？", isPresented: $confirmsDeletePlaylist) {
            Button("删除", role: .destructive) { Task { await deletePlaylist() } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作无法撤销。")
        }
    }

    private func header(_ detail: ExternalPluginMediaPage) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            HStack(alignment: .top, spacing: Theme.Spacing.section) {
                CachedAsyncImage(url: detail.imageURL?.resizedImageURL(512))
                    .frame(width: 148, height: 148)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Text(detail.title)
                        .font(.title2.weight(.bold))
                        .lineLimit(3)
                    if !detail.subtitle.isEmpty {
                        Text(detail.subtitle)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text(reference.sourceName)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let description = detail.description, !description.isEmpty {
                Text(description)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(5)
            }
            HStack(spacing: Theme.Spacing.control) {
                Button {
                    guard !tracks.isEmpty else { return }
                    player.play(tracks: tracks, source: .none)
                } label: {
                    Label("播放全部", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(tracks.isEmpty)
                Text("\(tracks.count) 首歌曲")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
        .padding(.top, Theme.Spacing.section)
    }

    private var playlistControls: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            HStack {
                TextField("歌单名称", text: $playlistName)
                    .textFieldStyle(.roundedBorder)
                Button("保存") { Task { await renamePlaylist() } }
                    .disabled(playlistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let current = player.currentTrack,
               current.externalPlugin?.kind == .myGo,
               current.externalPlugin?.pluginID == reference.pluginID {
                Button("添加正在播放的歌曲") { Task { await addCurrentTrack(current) } }
                    .buttonStyle(.bordered)
            }
            Button("删除歌单", role: .destructive) { confirmsDeletePlaylist = true }
            if let playlistActionError {
                Text(playlistActionError)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, Theme.Layout.contentInset)
    }

    private var editablePlaylistTracks: some View {
        VStack(spacing: 0) {
            ForEach(Array(tracks.enumerated()), id: \.element.identityKey) { index, track in
                HStack(spacing: Theme.Spacing.small) {
                    Button {
                        player.play(tracks: tracks, source: .none, startAt: track)
                    } label: {
                        VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
                            Text(track.name).foregroundStyle(.primary).lineLimit(1)
                            Text(track.artistNames).font(Theme.Typography.caption)
                                .foregroundStyle(.secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    Button {
                        Task { await moveTrack(from: index, to: index - 1) }
                    } label: {
                        Image(systemName: "arrow.up")
                    }
                    .disabled(index == 0)
                    .buttonStyle(.borderless)
                    Button {
                        Task { await moveTrack(from: index, to: index + 1) }
                    } label: {
                        Image(systemName: "arrow.down")
                    }
                    .disabled(index == tracks.count - 1)
                    .buttonStyle(.borderless)
                    Button(role: .destructive) {
                        Task { await removeTrack(track) }
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, Theme.Spacing.small)
                .onAppear {
                    if index == tracks.count - 1 { requestMore() }
                }
            }
        }
    }

    private func relatedAlbums(_ albums: [ExternalPluginCatalogItem]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            SectionHeader(title: "专辑")
                .padding(.horizontal, Theme.Layout.contentInset)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.control) {
                    ForEach(albums) { album in
                        NavigationLink(destination: ExternalPluginMediaDetailView(reference: album.reference)) {
                            CoverCardBody(coverURL: album.reference.imageURL?.resizedImageURL(384),
                                          title: album.reference.title,
                                          subtitle: album.reference.subtitle)
                        }
                        .buttonStyle(.interactiveCard)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
    }

    private func requestMore() {
        guard hasMore, !isLoadingMore else { return }
        Task { await loadMore() }
    }

    private func loadMore() async {
        await load(reset: false)
    }

    private func load(reset: Bool) async {
        guard !isLoading, !isLoadingMore else { return }
        if reset {
            detail = nil
            tracks = []
            nextOffset = 0
            hasMore = false
            errorMessage = nil
            isLoading = true
        } else {
            guard hasMore else { return }
            isLoadingMore = true
        }
        defer {
            isLoading = false
            isLoadingMore = false
        }
        do {
            let result = try await ExternalPluginRegistry.store(for: reference.pluginKind)
                .loadMedia(reference, offset: nextOffset)
            if reset {
                tracks = result.tracks
                detail = result
                playlistName = result.title
                relationshipEnabled = result.relationshipEnabled ?? reference.relationshipEnabled
            } else {
                var existing = Set(tracks.map(\.identityKey))
                let newTracks = result.tracks.filter { existing.insert($0.identityKey).inserted }
                tracks.append(contentsOf: newTracks)
                detail = result
                if reference.mediaKind == .station && newTracks.isEmpty {
                    hasMore = false
                    nextOffset += result.tracks.count
                    return
                }
            }
            nextOffset += result.tracks.count
            hasMore = result.hasMore
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func renamePlaylist() async {
        do {
            try await ExternalPluginRegistry.myGo.renameMyGoPlaylist(
                pluginID: reference.pluginID, playlistID: reference.remoteID,
                name: playlistName.trimmingCharacters(in: .whitespacesAndNewlines))
            await load(reset: true)
        } catch { playlistActionError = error.localizedDescription }
    }

    private func deletePlaylist() async {
        do {
            try await ExternalPluginRegistry.myGo.deleteMyGoPlaylist(
                pluginID: reference.pluginID, playlistID: reference.remoteID)
            dismiss()
        } catch { playlistActionError = error.localizedDescription }
    }

    private func addCurrentTrack(_ track: Track) async {
        guard let remoteID = track.externalPlugin?.remoteID else { return }
        do {
            try await ExternalPluginRegistry.myGo.addToMyGoPlaylist(
                pluginID: reference.pluginID, playlistID: reference.remoteID, trackIDs: [remoteID])
            await load(reset: true)
        } catch { playlistActionError = error.localizedDescription }
    }

    private func removeTrack(_ track: Track) async {
        guard let remoteID = track.externalPlugin?.remoteID else { return }
        do {
            try await ExternalPluginRegistry.myGo.removeFromMyGoPlaylist(
                pluginID: reference.pluginID, playlistID: reference.remoteID, trackIDs: [remoteID])
            await load(reset: true)
        } catch { playlistActionError = error.localizedDescription }
    }

    private func moveTrack(from: Int, to: Int) async {
        guard tracks.indices.contains(from), tracks.indices.contains(to) else { return }
        do {
            try await ExternalPluginRegistry.myGo.moveMyGoPlaylistTrack(
                pluginID: reference.pluginID, playlistID: reference.remoteID, from: from, to: to)
            await load(reset: true)
        } catch { playlistActionError = error.localizedDescription }
    }

    private var hasRelationshipAction: Bool {
        reference.pluginKind == .myGo && (
            reference.mediaKind == .album
                || reference.mediaKind == .artist
                || reference.mediaKind == .show
                || (reference.mediaKind == .playlist && !reference.isMine && !reference.isFixed)
        )
    }

    private var relationshipTitle: String {
        switch reference.mediaKind {
        case .album: relationshipEnabled ? "取消收藏专辑" : "收藏专辑"
        case .artist: relationshipEnabled ? "取消关注歌手" : "关注歌手"
        case .playlist: relationshipEnabled ? "取消收藏歌单" : "收藏歌单"
        case .show: relationshipEnabled ? "取消订阅节目" : "订阅节目"
        case .station, .topList, .recommendation: ""
        }
    }

    private var relationshipButton: some View {
        Button {
            Task {
                isUpdatingRelationship = true
                defer { isUpdatingRelationship = false }
                do {
                    try await ExternalPluginRegistry.myGo.setRelationship(
                        for: reference, enabled: !relationshipEnabled)
                    relationshipEnabled.toggle()
                } catch {
                    playlistActionError = error.localizedDescription
                }
            }
        } label: {
            if isUpdatingRelationship { ProgressView() }
            else { Label(relationshipTitle, systemImage: relationshipEnabled ? "checkmark" : "plus") }
        }
        .buttonStyle(.bordered)
        .disabled(isUpdatingRelationship)
        .padding(.horizontal, Theme.Layout.contentInset)
    }
}
