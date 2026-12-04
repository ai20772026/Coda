import SwiftUI
import UniformTypeIdentifiers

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

    private let kind: ExternalPluginKind

    init(kind: ExternalPluginKind) {
        self.kind = kind
        _store = StateObject(wrappedValue: ExternalPluginStore(kind: kind))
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
                Text("目前支持导入、管理和编辑插件设置；插件运行时尚未接入，搜索与播放不会调用这些插件。请只安装你信任的来源，并遵守插件及音乐服务的使用条款。")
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
                    Text(isWorking ? "安装中…" : "安装")
                }
            }
            .buttonStyle(.borderless)
            .disabled(isInstalled || isWorking)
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
        guard !isWorking else { return }
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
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

            if !plugin.settings.isEmpty {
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

        private let store: ExternalPluginStore

        init(plugin: ExternalPlugin, store: ExternalPluginStore) {
            _plugin = State(initialValue: plugin)
            self.store = store
        }

        var body: some View {
            NavigationStack {
                Form {
                    Section(plugin.name) {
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
