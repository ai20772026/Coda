#if os(iOS)
import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI

private enum BilibiliSection: String, CaseIterable, Identifiable {
    case recommended = "推荐"
    case dynamic = "动态"
    case favorites = "收藏夹"
    case search = "搜索"

    var id: String { rawValue }
}

@MainActor
private final class BilibiliViewModel: ObservableObject {
    @Published var videos: [BilibiliVideo] = []
    @Published var folders: [BilibiliFavoriteFolder] = []
    @Published var errorMessage: String?
    @Published var isLoading = false
    @Published var section: BilibiliSection = .recommended
    @Published var folderID: Int64?
    private let api = BilibiliIOSAPI.shared
    private var requestID = UUID()

    func load(query: String = "") async {
        let request = UUID()
        requestID = request
        isLoading = true
        errorMessage = nil
        defer { if requestID == request { isLoading = false } }
        do {
            let nextVideos: [BilibiliVideo]
            switch section {
            case .recommended:
                nextVideos = try await api.recommendedVideos()
            case .dynamic:
                nextVideos = try await api.dynamicVideos()
            case .favorites:
                if let folderID {
                    nextVideos = try await api.favoriteVideos(folderID: folderID)
                } else {
                    let nextFolders = try await api.favoriteFolders()
                    guard requestID == request else { return }
                    folders = nextFolders
                    nextVideos = []
                }
            case .search:
                guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    videos = []
                    return
                }
                nextVideos = try await api.search(query)
            }
            guard requestID == request else { return }
            videos = nextVideos
        } catch {
            if requestID == request { errorMessage = error.localizedDescription }
        }
    }

    func select(_ section: BilibiliSection) {
        requestID = UUID()
        isLoading = false
        self.section = section
        folderID = nil
        videos = []
        folders = []
    }
}

@MainActor
final class BilibiliPlaybackController: ObservableObject {
    static let shared = BilibiliPlaybackController()

    @Published private(set) var player: AVPlayer?
    @Published private(set) var videoTitle = ""
    @Published private(set) var partTitle = ""
    @Published private(set) var isPlaying = false

    private init() {}

    func play(video: BilibiliVideo, part: BilibiliVideo.Part) async throws {
        let url = try await BilibiliIOSAPI.shared.audioURL(bvid: video.bvid, cid: part.cid)
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try AVAudioSession.sharedInstance().setActive(true)
        let headers = BilibiliIOSAPI.shared.playerHeaders()
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player?.pause()
        player = next
        videoTitle = video.title
        partTitle = part.title
        isPlaying = true
        next.play()
    }

    func toggle() {
        guard let player else { return }
        if isPlaying { player.pause() } else { player.play() }
        isPlaying.toggle()
    }
}

struct BilibiliView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = BilibiliViewModel()
    @ObservedObject private var playback = BilibiliPlaybackController.shared
    @ObservedObject private var syncService = SyncService.shared
    @State private var query = ""
    @State private var selectedVideo: BilibiliVideo?
    @State private var showLogin = false
    @State private var loggedIn = BilibiliIOSAPI.shared.isLoggedIn

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                if loggedIn {
                    HStack {
                        Label("已登录哔哩哔哩", systemImage: "person.crop.circle.badge.checkmark")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("退出") {
                            do {
                                try BilibiliIOSAPI.shared.logout()
                                loggedIn = false
                                model.select(.recommended)
                                Task { await model.load() }
                                Task {
                                    await SyncService.shared.synchronizeNow(publishing: [.bilibiliLogin])
                                }
                            } catch {
                                model.errorMessage = error.localizedDescription
                            }
                        }
                        .font(.caption)
                    }
                    .padding(.horizontal)
                } else {
                    HStack {
                        Button("扫码登录哔哩哔哩") { showLogin = true }
                            .buttonStyle(.bordered)
                        if syncService.enabled, syncService.connected, !syncService.bilibiliLogins.isEmpty {
                            Menu("恢复登录") {
                                ForEach(syncService.bilibiliLogins, id: \.revision) { record in
                                    if let login = record.payload {
                                        Button("\(login.nickname) · \(login.accountID)") {
                                            Task {
                                                do {
                                                    try await syncService.importBilibiliLogin(record)
                                                    loggedIn = true
                                                    model.select(.favorites)
                                                    await model.load()
                                                } catch {
                                                    model.errorMessage = error.localizedDescription
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }

                Picker("内容", selection: Binding(
                    get: { model.section },
                    set: { model.select($0); Task { await model.load(query: query) } }
                )) {
                    ForEach(BilibiliSection.allCases) { section in
                        Text(section.rawValue).tag(section)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                if model.section == .search {
                    HStack {
                        TextField("搜索视频、BV 号或粘贴链接", text: $query)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.search)
                            .onSubmit { Task { await model.load(query: query) } }
                        Button("搜索") { Task { await model.load(query: query) } }
                            .disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal)
                }

                if let folderID = model.folderID {
                    HStack {
                        Button("返回收藏夹") {
                            model.folderID = nil
                            Task { await model.load() }
                        }
                        Spacer()
                        Text(model.folders.first(where: { $0.id == folderID })?.title ?? "")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .padding(.horizontal)
                }

                if let error = model.errorMessage {
                    VStack(spacing: 10) {
                        Label("加载失败", systemImage: "wifi.exclamationmark")
                        Text(error).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        Button("重试") { Task { await model.load(query: query) } }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if model.isLoading && model.videos.isEmpty && model.folders.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        if model.section == .favorites && model.folderID == nil {
                            ForEach(model.folders) { folder in
                                Button {
                                    model.folderID = folder.id
                                    Task { await model.load() }
                                } label: {
                                    Label {
                                        HStack {
                                            Text(folder.title)
                                            Spacer()
                                            Text("\(folder.count)")
                                                .foregroundStyle(.secondary)
                                        }
                                    } icon: {
                                        Image(systemName: "folder")
                                    }
                                }
                            }
                        }
                        ForEach(model.videos) { video in
                            Button { selectedVideo = video } label: {
                                BilibiliVideoRow(video: video)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await model.load(query: query) }
                    .overlay {
                        if model.videos.isEmpty && (model.folders.isEmpty || model.folderID != nil)
                            && !model.isLoading && model.errorMessage == nil {
                            Label("暂无内容", systemImage: "play.rectangle")
                                .foregroundStyle(.secondary)
                        }
                    }
                    if playback.player != nil {
                        BilibiliMiniPlayer(playback: playback)
                            .padding(.horizontal)
                            .padding(.bottom, 8)
                    }
                }
            }
            .navigationTitle("哔哩哔哩")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .task { await model.load() }
            .sheet(isPresented: $showLogin) {
                BilibiliQRLoginView {
                    loggedIn = BilibiliIOSAPI.shared.isLoggedIn
                    model.select(.favorites)
                    Task { await model.load() }
                    Task { await SyncService.shared.synchronizeNow(publishing: [.bilibiliLogin]) }
                }
            }
            .sheet(item: $selectedVideo) { video in
                BilibiliVideoDetailView(video: video)
            }
        }
    }
}

struct BilibiliMiniPlayer: View {
    @ObservedObject var playback: BilibiliPlaybackController

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform")
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(playback.videoTitle).font(.caption.weight(.semibold)).lineLimit(1)
                Text(playback.partTitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button(action: playback.toggle) {
                Image(systemName: playback.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 40, height: 40)
            }
            .accessibilityLabel(playback.isPlaying ? "暂停" : "播放")
        }
        .padding(.horizontal, 12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct BilibiliVideoRow: View {
    let video: BilibiliVideo

    var body: some View {
        HStack(spacing: 12) {
            AsyncImage(url: video.coverURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            }
            .frame(width: 104, height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 5) {
                Text(video.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(video.uploader.isEmpty ? video.bvid : "\(video.uploader) · \(video.bvid)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 4)
    }
}

private struct BilibiliQRLoginView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var qr: BilibiliQR?
    @State private var refreshID = UUID()
    @State private var status = "正在获取二维码…"
    @State private var error: String?
    var onLogin: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let qr, let image = Self.qrImage(qr.url.absoluteString) {
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 216, height: 216)
                        .padding(14)
                        .background(.white, in: RoundedRectangle(cornerRadius: 16))
                } else {
                    ProgressView().frame(width: 244, height: 244)
                }
                Text(status).font(.callout).foregroundStyle(.secondary)
                if let error { Text(error).font(.caption).foregroundStyle(.red).multilineTextAlignment(.center) }
                Button("刷新二维码") { refreshID = UUID() }
                    .buttonStyle(.bordered)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("扫码登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .task(id: refreshID) { await startLogin() }
        }
    }

    private func startLogin() async {
        do {
            let code = try await BilibiliIOSAPI.shared.qrCode()
            qr = code
            error = nil
            status = "请使用哔哩哔哩 App 扫码并确认"
            while !Task.isCancelled {
                try await Task.sleep(for: .seconds(3))
                switch try await BilibiliIOSAPI.shared.pollQR(code.key) {
                case .waiting:
                    status = "等待扫码"
                case .scanned:
                    status = "已扫码，请在 App 中确认"
                case .expired:
                    status = "二维码已过期，请刷新"
                    return
                case .confirmed:
                    status = "登录成功"
                    onLogin()
                    dismiss()
                    return
                }
            }
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
            status = "登录失败"
        }
    }

    private static func qrImage(_ text: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        guard let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

private struct BilibiliVideoDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var video: BilibiliVideo
    @State private var selectedPart: BilibiliVideo.Part?
    @ObservedObject private var playback = BilibiliPlaybackController.shared
    @State private var comments: [BilibiliComment] = []
    @State private var chapters: [BilibiliChapter] = []
    @State private var subtitles: [(String, String)] = []
    @State private var subtitleLines: [BilibiliSubtitleLine] = []
    @State private var danmaku: [BilibiliDanmaku] = []
    @State private var error: String?
    @State private var isLoading = false
    @State private var folders: [BilibiliFavoriteFolder] = []
    @State private var commentsPage = 0
    @State private var hasMoreComments = false
    @State private var commentsLoaded = false
    @State private var likedCommentIDs: Set<Int64> = []
    @State private var commentDraft = ""
    @State private var replyTargetID: Int64?
    @State private var replyDraft = ""
    @State private var showingNewFolder = false
    @State private var newFolderTitle = ""
    @State private var loadedExtras = false
    @State private var extrasCID: Int64?

    init(video: BilibiliVideo) { _video = State(initialValue: video) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(video.title).font(.headline)
                        Text(video.uploader).font(.subheadline).foregroundStyle(.secondary)
                        if !video.description.isEmpty { Text(video.description).font(.caption) }
                        if playback.player != nil {
                            HStack {
                                Button {
                                    playback.toggle()
                                } label: {
                                    Label(playback.isPlaying ? "暂停" : "播放",
                                          systemImage: playback.isPlaying ? "pause.fill" : "play.fill")
                                }
                                .buttonStyle(.borderedProminent)
                                Text(selectedPart?.title ?? "")
                                    .font(.caption).lineLimit(1)
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }

                if !video.parts.isEmpty {
                    Section("分 P") {
                        ForEach(video.parts) { part in
                            Button {
                                selectedPart = part
                                Task { await play(part) }
                            } label: {
                                HStack {
                                    Text("\(part.page). \(part.title)")
                                    Spacer()
                                    if selectedPart?.id == part.id { Image(systemName: "waveform") }
                                }
                            }
                            .disabled(isLoading)
                        }
                    }
                }

                if !video.season.isEmpty {
                    Section("合集") {
                        ForEach(video.season) { part in
                            Button("\(part.page). \(part.title)") {
                                Task {
                                    do {
                                        let targetBVID = part.videoBVID ?? video.bvid
                                        let episode = try await BilibiliIOSAPI.shared.video(bvid: targetBVID)
                                        video = episode
                                        selectedPart = episode.parts.first(where: { $0.cid == part.cid })
                                        if let match = selectedPart { await play(match) }
                                    } catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                }

                Section {
                    HStack {
                        Button("评论") { Task { await loadComments() } }
                        Button("章节 / 字幕") { Task { await loadExtras() } }
                        Button("弹幕") { Task { await loadDanmaku() } }
                        if BilibiliIOSAPI.shared.isLoggedIn {
                            Menu("收藏") {
                                ForEach(folders) { folder in
                                    Menu(folder.title) {
                                        Button("添加到收藏夹") {
                                            Task {
                                                do { try await BilibiliIOSAPI.shared.setFavorite(folderID: folder.id, aid: video.aid, add: true) }
                                                catch { self.error = error.localizedDescription }
                                            }
                                        }
                                        Button("从收藏夹移除", role: .destructive) {
                                            Task {
                                                do { try await BilibiliIOSAPI.shared.setFavorite(folderID: folder.id, aid: video.aid, add: false) }
                                                catch { self.error = error.localizedDescription }
                                            }
                                        }
                                    }
                                }
                                Button("新建收藏夹…") {
                                    newFolderTitle = ""
                                    showingNewFolder = true
                                }
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    if let error { Text(error).font(.caption).foregroundStyle(.red) }
                }

                if commentsLoaded {
                    Section("评论") {
                        if BilibiliIOSAPI.shared.isLoggedIn {
                            HStack {
                                TextField("写评论…", text: $commentDraft, axis: .vertical)
                                    .lineLimit(1...4)
                                Button("发送") { Task { await sendComment() } }
                                    .disabled(commentDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            }
                        }
                        ForEach(comments) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.author).font(.caption.weight(.semibold))
                                Text(item.message).font(.subheadline)
                                let isLiked = likedCommentIDs.contains(item.id)
                                let likeDelta = (isLiked ? 1 : 0) - (item.isLiked ? 1 : 0)
                                if BilibiliIOSAPI.shared.isLoggedIn {
                                    Button {
                                        Task { await toggleCommentLike(item) }
                                    } label: {
                                        Label("赞 \(max(0, item.likes + likeDelta))",
                                              systemImage: isLiked ? "hand.thumbsup.fill" : "hand.thumbsup")
                                            .font(.caption2)
                                    }
                                    .buttonStyle(.borderless)
                                    Button("回复") {
                                        replyTargetID = replyTargetID == item.id ? nil : item.id
                                        replyDraft = ""
                                    }
                                    .font(.caption2)
                                    .buttonStyle(.borderless)
                                    if replyTargetID == item.id {
                                        HStack {
                                            TextField("回复 \(item.author)…", text: $replyDraft, axis: .vertical)
                                                .lineLimit(1...3)
                                            Button("发送") { Task { await sendComment(replyTo: item.id) } }
                                                .disabled(replyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                        }
                                    }
                                } else {
                                    Text("赞 \(item.likes)").font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if hasMoreComments {
                            Button("加载更多评论") { Task { await loadComments(append: true) } }
                        }
                    }
                }
                if !chapters.isEmpty {
                    Section("章节") {
                        ForEach(chapters) { chapter in
                            Text("\(Self.time(chapter.start)) · \(chapter.title)")
                        }
                    }
                }
                if !subtitles.isEmpty {
                    Section("字幕") {
                        ForEach(Array(subtitles.enumerated()), id: \.offset) { _, subtitle in
                            Button(subtitle.0) {
                                Task {
                                    do { subtitleLines = try await BilibiliIOSAPI.shared.subtitleLines(url: subtitle.1) }
                                    catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                }
                if !subtitleLines.isEmpty {
                    Section("字幕文本") {
                        ForEach(subtitleLines.prefix(80)) { line in
                            Text("\(Self.time(line.start))  \(line.text)")
                                .font(.caption)
                        }
                    }
                }
                if !danmaku.isEmpty {
                    Section("弹幕（\(danmaku.count) 条）") {
                        ForEach(danmaku.prefix(80)) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(Self.time(item.time))
                                    .foregroundStyle(.secondary)
                                Text(item.mode == 4 || item.mode == 5 ? "滚动" : "固定")
                                    .foregroundStyle(.secondary)
                                Text(item.text)
                                    .foregroundStyle(Self.danmakuColor(item.color))
                            }
                            .font(.caption)
                        }
                    }
                }
            }
            .overlay {
                if isLoading { ProgressView() }
            }
            .navigationTitle("视频")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .alert("新建收藏夹", isPresented: $showingNewFolder) {
                TextField("收藏夹名称", text: $newFolderTitle)
                Button("创建") { Task { await createFavoriteFolder() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将此视频加入新收藏夹")
            }
            .task {
                do {
                    let requestedPage = video.requestedPage
                    var refreshed = try await BilibiliIOSAPI.shared.video(bvid: video.bvid)
                    refreshed.requestedPage = requestedPage
                    video = refreshed
                    selectedPart = video.parts.first(where: { $0.page == requestedPage }) ?? video.parts.first
                    if BilibiliIOSAPI.shared.isLoggedIn { folders = try await BilibiliIOSAPI.shared.favoriteFolders() }
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private func play(_ part: BilibiliVideo.Part) async {
        isLoading = true
        defer { isLoading = false }
        do {
            try await playback.play(video: video, part: part)
            selectedPart = part
        } catch { self.error = error.localizedDescription }
    }

    private func loadComments(append: Bool = false) async {
        let nextPage = append ? commentsPage + 1 : 1
        do {
            let page = try await BilibiliIOSAPI.shared.comments(aid: video.aid, page: nextPage)
            let pageLikedIDs = Set(page.filter(\.isLiked).map(\.id))
            if append {
                comments.append(contentsOf: page)
                likedCommentIDs.formUnion(pageLikedIDs)
            } else {
                comments = page
                likedCommentIDs = pageLikedIDs
            }
            commentsPage = nextPage
            hasMoreComments = page.count >= 20
            commentsLoaded = true
        }
        catch { self.error = error.localizedDescription }
    }

    private func toggleCommentLike(_ comment: BilibiliComment) async {
        let shouldLike = !likedCommentIDs.contains(comment.id)
        do {
            try await BilibiliIOSAPI.shared.likeComment(aid: video.aid, replyID: comment.id, liked: shouldLike)
            if shouldLike { likedCommentIDs.insert(comment.id) } else { likedCommentIDs.remove(comment.id) }
        } catch { self.error = error.localizedDescription }
    }

    private func sendComment(replyTo: Int64? = nil) async {
        do {
            let message = replyTo == nil ? commentDraft : replyDraft
            try await BilibiliIOSAPI.shared.sendComment(aid: video.aid, message: message, replyTo: replyTo)
            if replyTo == nil {
                commentDraft = ""
            } else {
                replyDraft = ""
                replyTargetID = nil
            }
            await loadComments()
        } catch { self.error = error.localizedDescription }
    }

    private func createFavoriteFolder() async {
        do {
            let folder = try await BilibiliIOSAPI.shared.createFavoriteFolder(title: newFolderTitle)
            folders.append(folder)
            try await BilibiliIOSAPI.shared.setFavorite(folderID: folder.id, aid: video.aid, add: true)
        } catch { self.error = error.localizedDescription }
    }

    private func loadExtras() async {
        guard let part = selectedPart ?? video.parts.first,
              !loadedExtras || extrasCID != part.cid else { return }
        do {
            chapters = []
            subtitles = []
            subtitleLines = []
            let extra = try await BilibiliIOSAPI.shared.chaptersAndSubtitles(bvid: video.bvid, cid: part.cid)
            chapters = extra.chapters
            subtitles = extra.subtitles
            loadedExtras = true
            extrasCID = part.cid
        } catch { self.error = error.localizedDescription }
    }

    private func loadDanmaku() async {
        guard let part = selectedPart ?? video.parts.first else { return }
        do {
            danmaku = try await BilibiliIOSAPI.shared.danmaku(cid: part.cid)
        } catch { self.error = error.localizedDescription }
    }

    private static func time(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }

    private static func danmakuColor(_ value: UInt32) -> Color {
        Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}
#endif
