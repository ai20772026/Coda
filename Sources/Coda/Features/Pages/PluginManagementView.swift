import SwiftUI
import UniformTypeIdentifiers
import CoreImage.CIFilterBuiltins

private struct ExternalPluginSignInPrompt: Identifiable {
    let id = UUID()
    let qr: String?
    let text: String
}

private struct ExternalPluginSignInPromptSheet: View {
    let prompt: ExternalPluginSignInPrompt
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Theme.Spacing.section) {
            if let qr = prompt.qr, let image = Self.qrImage(qr) {
                LoginQRCodeFrame(image: image) { EmptyView() }
            }
            Text(prompt.text.isEmpty ? "请按提示完成插件登录" : prompt.text)
                .multilineTextAlignment(.center)
                .font(Theme.Typography.body)
            Button("关闭") { dismiss() }
                .buttonStyle(.bordered)
        }
        .padding(Theme.Spacing.section)
        .frame(minWidth: 280, minHeight: 260)
        .presentationDetents([.medium])
    }

    private static func qrImage(_ value: String) -> PlatformImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        guard let output = filter.outputImage?.transformed(by: .init(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: 200, height: 200))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }
}

struct PluginManagementView: View {
    @StateObject private var store: ExternalPluginStore
    @State private var address = ""
    @State private var showsInstallPrompt = false
    @State private var showsFileImporter = false
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var editingPlugin: ExternalPlugin?
    @State private var communityQuery = ""
    @State private var communityListings: [MyGoCommunityListing] = []
    @State private var communityPage = 0
    @State private var communityHasMore = false
    @State private var communityIsLoading = false
    @State private var communityError: String?
    @State private var installingRepositories: Set<String> = []

    private let kind: ExternalPluginKind

    init(kind: ExternalPluginKind) {
        self.kind = kind
        _store = StateObject(wrappedValue: ExternalPluginRegistry.store(for: kind))
    }

    var body: some View {
        Form {
            Section {
                if let loadError = store.loadError {
                    Label("插件列表读取失败：\(loadError)", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }

                ForEach(store.plugins) { plugin in
                    pluginRow(plugin)
                }
                .onDelete { offsets in
                    for index in offsets {
                        do {
                            try store.remove(store.plugins[index].id)
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                }

                if store.plugins.isEmpty {
                    VStack(spacing: Theme.Spacing.tight) {
                        Image(systemName: "puzzlepiece.extension")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("尚未安装插件")
                            .foregroundStyle(.secondary)
                        Text("通过文件或链接添加插件后，它会显示在这里。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, Theme.Spacing.section)
                }
            } header: {
                Text(kind.title)
            } footer: {
                Text("已启用的插件会参与歌曲搜索与播放。MyGo 支持独立登录、扫码提示和收藏；当前不支持内嵌网页登录、多文件 import 和 MusicFree 第三方 require。请只安装你信任的来源。")
            }

            if kind == .myGo {
                myGoCommunitySection
            }

            Section {
                if kind == .musicFree {
                    Button {
                        showsFileImporter = true
                    } label: {
                        Label("从文件导入 JavaScript", systemImage: "doc.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(isWorking)
                }

                Button {
                    address = ""
                    showsInstallPrompt = true
                } label: {
                    Label(kind == .musicFree ? "从链接安装" : "从 GitHub 仓库安装",
                          systemImage: "link.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .disabled(isWorking)

                if isWorking {
                    ProgressView("正在安装插件…")
                }
            } header: {
                Text("安装")
            }
        }
        .pageFormStyle()
        .fileImporter(isPresented: $showsFileImporter,
                      allowedContentTypes: [.javaScript, .plainText, .item],
                      allowsMultipleSelection: false,
                      onCompletion: importFile)
        .sheet(item: $editingPlugin) { plugin in
            PluginSettingsEditor(plugin: plugin, store: store)
        }
        .task {
            guard kind == .myGo, communityListings.isEmpty, !communityIsLoading else { return }
            await loadCommunity(reset: true)
        }
        .alert(kind == .musicFree ? "安装 MusicFree 插件" : "安装 MyGo Music 插件",
               isPresented: $showsInstallPrompt) {
            TextField(kind == .musicFree ? "https:// 插件脚本地址" : "owner/repository",
                      text: $address)
                #if os(iOS)
                .keyboardType(kind == .musicFree ? .URL : .default)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            Button("安装") { installFromAddress() }
            Button("取消", role: .cancel) {}
        } message: {
            Text(kind == .musicFree
                 ? "输入 MusicFree 插件 JavaScript 文件的 HTTPS 地址。"
                 : "输入 MyGo Music 插件的 GitHub 仓库地址，仓库根目录需包含 plugin.json。")
        }
        .alert("插件操作失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("好", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var myGoCommunitySection: some View {
        Section {
            HStack {
                TextField("搜索社区插件", text: $communityQuery)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .onSubmit { Task { await loadCommunity(reset: true) } }
                Button("搜索") {
                    Task { await loadCommunity(reset: true) }
                }
                .disabled(communityIsLoading)
            }

            if communityIsLoading && communityListings.isEmpty {
                HStack {
                    Spacer()
                    ProgressView("正在加载社区插件…")
                    Spacer()
                }
            }

            if let communityError {
                VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                    Label(communityError, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                    Button("重试") {
                        Task { await loadCommunity(reset: communityListings.isEmpty) }
                    }
                    .disabled(communityIsLoading)
                }
            }

            ForEach(communityListings) { listing in
                communityRow(listing)
            }

            if communityListings.isEmpty, !communityIsLoading, communityError == nil {
                Text(communityQuery.isEmpty ? "暂时没有社区插件" : "没有找到匹配的插件")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            if communityHasMore {
                Button {
                    Task { await loadCommunity(reset: false) }
                } label: {
                    HStack {
                        Spacer()
                        if communityIsLoading {
                            ProgressView()
                        } else {
                            Text("加载更多")
                        }
                        Spacer()
                    }
                }
                .disabled(communityIsLoading)
            }
        } header: {
            Text("社区插件商店")
        } footer: {
            Text("插件目录来自 GitHub 上标记了 mygo-music-plugin 主题的公开仓库。安装前请检查仓库内容并确认信任其作者。")
        }
    }

    private func communityRow(_ listing: MyGoCommunityListing) -> some View {
        let isInstalling = installingRepositories.contains(listing.id)
        let isInstalled = store.plugins.contains { plugin in
            guard let sourceURL = plugin.sourceURL,
                  let url = URL(string: sourceURL) else { return false }
            let repo = url.pathComponents.filter { $0 != "/" }.prefix(2).joined(separator: "/")
            return repo.caseInsensitiveCompare(listing.repository) == .orderedSame
        }

        return HStack(alignment: .top, spacing: Theme.Spacing.control) {
            AsyncImage(url: listing.avatarURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Image(systemName: "person.crop.circle")
                    .resizable()
                    .foregroundStyle(.tertiary)
            }
            .frame(width: 36, height: 36)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text(listing.displayName)
                    .font(.headline)
                Text(listing.repository)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                if !listing.description.isEmpty {
                    Text(listing.description)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
                HStack(spacing: Theme.Spacing.tight) {
                    Label("\(listing.stars)", systemImage: "star")
                    Text("·")
                    Text(listing.owner)
                }
                .font(Theme.Typography.caption)
                .foregroundStyle(.tertiary)
                Link("查看仓库", destination: listing.webURL)
                    .font(Theme.Typography.caption)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                installCommunityPlugin(listing)
            } label: {
                if isInstalled {
                    Label("已安装", systemImage: "checkmark")
                } else {
                    Text(isInstalling ? "安装中…" : "安装")
                }
            }
            .buttonStyle(.borderless)
            .disabled(isInstalled || isInstalling)
        }
        .padding(.vertical, Theme.Spacing.tight)
    }

    private func loadCommunity(reset: Bool) async {
        guard kind == .myGo, !communityIsLoading else { return }
        if reset {
            communityListings = []
            communityPage = 0
            communityHasMore = false
        }
        communityIsLoading = true
        communityError = nil
        defer { communityIsLoading = false }
        do {
            let nextPage = reset ? 1 : communityPage + 1
            let result = try await store.fetchMyGoCommunity(query: communityQuery, page: nextPage)
            if reset {
                communityListings = result.listings
            } else {
                let existing = Set(communityListings.map(\.id))
                communityListings.append(contentsOf: result.listings.filter { !existing.contains($0.id) })
            }
            communityPage = nextPage
            communityHasMore = result.hasMore
        } catch {
            communityError = error.localizedDescription
        }
    }

    private func installCommunityPlugin(_ listing: MyGoCommunityListing) {
        guard !installingRepositories.contains(listing.id) else { return }
        installingRepositories.insert(listing.id)
        Task { @MainActor in
            defer { installingRepositories.remove(listing.id) }
            do {
                try await store.importMyGo(repository: listing.repository)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func pluginRow(_ plugin: ExternalPlugin) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Toggle(isOn: Binding(
                get: { plugin.isEnabled },
                set: { enabled in
                    do {
                        try store.setEnabled(plugin.id, enabled)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(plugin.name)
                    let details = [plugin.version, plugin.author].compactMap { $0 }.filter { !$0.isEmpty }
                    if !details.isEmpty {
                        Text(details.joined(separator: " · "))
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let sourceURL = plugin.sourceURL {
                        Text(sourceURL)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }

            if !plugin.settings.isEmpty || kind == .myGo {
                Button {
                    editingPlugin = plugin
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("设置 \(plugin.name)")
            }

            if plugin.sourceURL != nil {
                Button {
                    update(plugin)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(isWorking)
                .accessibilityLabel("更新 \(plugin.name)")
            }

            Button(role: .destructive) {
                do {
                    try store.remove(plugin.id)
                } catch {
                    errorMessage = error.localizedDescription
                }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("删除 \(plugin.name)")
        }
    }

    private struct PluginSettingsEditor: View {
        @Environment(\.dismiss) private var dismiss
        @State private var plugin: ExternalPlugin
        @State private var accountLabel = "正在读取…"
        @State private var isSigningIn = false
        @State private var isLoadingLiked = false
        @State private var mediaURL = ""
        @State private var isImportingMedia = false
        @State private var signInPrompt: ExternalPluginSignInPrompt?
        @State private var accountError: String?

        @ObservedObject private var store: ExternalPluginStore

        init(plugin: ExternalPlugin, store: ExternalPluginStore) {
            _plugin = State(initialValue: plugin)
            _store = ObservedObject(wrappedValue: store)
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section(plugin.name) {
                        NavigationLink(destination: ExternalPluginBrowseView(reference: .init(
                            pluginID: plugin.id, pluginKind: store.kind,
                            page: "__home__", title: plugin.name, payload: nil
                        ))) {
                            Label("浏览音源内容", systemImage: "square.grid.2x2")
                        }
                        .disabled(!plugin.isEnabled)
                        ForEach(plugin.settings) { setting in
                            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                                settingInput(for: setting)
                                if let help = setting.help, !help.isEmpty {
                                    Text(help)
                                        .font(Theme.Typography.caption)
                                        .foregroundStyle(.secondary)
                                }
                                if let link = setting.link,
                                   let url = URL(string: link),
                                   ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                                    Link("获取设置值", destination: url)
                                        .font(Theme.Typography.caption)
                                }
                            }
                        }
                    }

                    if store.kind == .musicFree {
                        Section("导入单曲或歌单") {
                            TextField("粘贴歌曲或歌单链接", text: $mediaURL)
                                #if os(iOS)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                            Button("识别并播放单曲") {
                                Task { await importMusicFreeMedia(isPlaylist: false) }
                            }
                            .disabled(isImportingMedia || !plugin.isEnabled
                                      || mediaURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("识别并播放歌单") {
                                Task { await importMusicFreeMedia(isPlaylist: true) }
                            }
                            .disabled(isImportingMedia || !plugin.isEnabled
                                      || mediaURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if isImportingMedia { ProgressView() }
                            if let accountError {
                                Text(accountError)
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.red)
                            }
                        }
                    }

                    if plugin.manifest != nil {
                        Section("MyGo 账户") {
                            NavigationLink(destination: ExternalPluginLibraryView(pluginID: plugin.id, store: store)) {
                                Label("打开 MyGo 资料库", systemImage: "books.vertical")
                            }
                            LabeledContent("当前账户", value: accountLabel)
                            if let error = accountError {
                                Text(error)
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.red)
                            }
                            if accountLabel == "未登录", store.supportsSignIn(plugin.id) {
                                Button("登录插件账户") {
                                    Task { await updateAccount() }
                                }
                                .disabled(isSigningIn || !plugin.isEnabled)
                            } else if accountLabel != "未登录",
                                      accountLabel != "正在读取…",
                                      store.supportsSignOut(plugin.id) {
                                Button("退出插件账户") {
                                    Task { await updateAccount() }
                                }
                                .disabled(isSigningIn || !plugin.isEnabled)
                            }
                            if let error = store.favoriteErrors[plugin.id] {
                                Text("收藏状态读取失败：\(error)")
                                    .font(Theme.Typography.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button("刷新我的收藏") {
                                Task { await loadLikedTracks(reset: true) }
                            }
                            .disabled(isLoadingLiked || !plugin.isEnabled)
                            ForEach(store.likedTracks[plugin.id] ?? []) { track in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(track.name).lineLimit(1)
                                        Text(track.artistNames)
                                            .font(Theme.Typography.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button {
                                        PlayerService.shared.play(tracks: [track], source: .none)
                                    } label: {
                                        Image(systemName: "play.fill")
                                    }
                                    .buttonStyle(.borderless)
                                    Button {
                                        Task { await AccountStore.shared.toggleLike(track) }
                                    } label: {
                                        Image(systemName: "heart.fill")
                                            .foregroundStyle(.pink)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            if store.likedMore[plugin.id] == true {
                                Button("加载更多收藏") {
                                    Task { await loadLikedTracks(reset: false) }
                                }
                                .disabled(isLoadingLiked || !plugin.isEnabled)
                            }
                            if isLoadingLiked {
                                ProgressView()
                            }
                        }
                    }
                }
                .navigationTitle("插件设置")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("完成") { dismiss() }
                    }
                }
            }
            .frame(minWidth: 320, minHeight: 240)
            .task {
                guard plugin.manifest != nil else { return }
                do {
                    try await store.refreshAccount(plugin.id)
                    accountLabel = store.accountLabel(for: plugin.id)
                } catch {
                    accountLabel = "未登录"
                    accountError = error.localizedDescription
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .externalPluginSignInPrompt)) { notification in
                guard notification.userInfo?["pluginID"] as? String == plugin.id,
                      let raw = notification.userInfo?["prompt"] as? String,
                      let data = raw.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
                signInPrompt = ExternalPluginSignInPrompt(
                    qr: value["qr"] as? String,
                    text: value["text"] as? String ?? "")
            }
            .sheet(item: $signInPrompt) { prompt in
                ExternalPluginSignInPromptSheet(prompt: prompt)
            }
        }

        private func updateAccount() async {
            guard !isSigningIn else { return }
            isSigningIn = true
            accountError = nil
            defer {
                isSigningIn = false
                signInPrompt = nil
            }
            do {
                if accountLabel == "未登录" {
                    try await store.signIn(plugin.id)
                } else {
                    try await store.signOut(plugin.id)
                }
                accountLabel = store.accountLabel(for: plugin.id)
            } catch {
                accountError = error.localizedDescription
            }
        }

        private func importMusicFreeMedia(isPlaylist: Bool) async {
            guard !isImportingMedia else { return }
            isImportingMedia = true
            accountError = nil
            defer { isImportingMedia = false }
            do {
                let tracks: [Track]
                if isPlaylist {
                    tracks = try await store.importMusicFreeSheet(pluginID: plugin.id, address: mediaURL)
                } else {
                    tracks = [try await store.importMusicFreeItem(pluginID: plugin.id, address: mediaURL)]
                }
                PlayerService.shared.play(tracks: tracks, source: .none)
            } catch {
                accountError = error.localizedDescription
            }
        }

        private func loadLikedTracks(reset: Bool) async {
            guard !isLoadingLiked else { return }
            isLoadingLiked = true
            accountError = nil
            defer { isLoadingLiked = false }
            let offset = reset ? 0 : store.likedTracks[plugin.id]?.count ?? 0
            do {
                try await store.refreshLikedTracks(plugin.id, offset: offset)
            } catch {
                accountError = error.localizedDescription
            }
        }

        private func value(for setting: ExternalPluginSetting) -> Binding<String> {
            Binding(
                get: { plugin.settingValues[setting.key] ?? "" },
                set: { newValue in
                    update(setting, value: newValue)
                }
            )
        }

        @ViewBuilder
        private func settingInput(for setting: ExternalPluginSetting) -> some View {
            switch setting.type?.lowercased() {
            case "boolean":
                Toggle(setting.label, isOn: Binding(
                    get: { plugin.settingValues[setting.key] == "true" },
                    set: { update(setting, value: $0 ? "true" : "false") }
                ))
            case "select":
                if let options = setting.options, !options.isEmpty {
                    Picker(setting.label, selection: value(for: setting)) {
                        ForEach(options) { option in
                            Text(option.label).tag(option.value)
                        }
                    }
                } else {
                    TextField(setting.label, text: value(for: setting))
                }
            case "password":
                SecureField(setting.label, text: value(for: setting))
            default:
                TextField(setting.label, text: value(for: setting))
            }
        }

        private func update(_ setting: ExternalPluginSetting, value: String) {
            do {
                try store.setSetting(plugin.id, key: setting.key, value: value)
                plugin.settingValues[setting.key] = value
                Task {
                    do {
                        try await store.notifySettingChange(plugin.id, key: setting.key, value: value)
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func importFile(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else {
                errorMessage = "未选择文件"
                return
            }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                try store.importMusicFree(data, fileName: url.lastPathComponent)
            } catch {
                errorMessage = error.localizedDescription
            }
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func installFromAddress() {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                switch kind {
                case .musicFree:
                    try await store.importMusicFree(from: value)
                case .myGo:
                    try await store.importMyGo(repository: value)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func update(_ plugin: ExternalPlugin) {
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                try await store.update(plugin)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
