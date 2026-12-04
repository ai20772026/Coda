import Combine
import CoreFoundation
import Foundation
import Security

enum ExternalPluginKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case musicFree
    case myGo

    var id: String { rawValue }
    var title: String { self == .musicFree ? "MusicFree 插件" : "MyGo Music 插件" }
    var storageName: String { self == .musicFree ? "MusicFree" : "MyGoMusic" }
}

struct MyGoPluginManifest: Codable, Equatable {
    struct Permissions: Codable, Equatable {
        var network: [String]?
    }

    struct RequestHeaders: Codable, Equatable {
        var hosts: [String]
        var kinds: [String]?
        var headers: [String: String]
    }

    struct Setting: Codable, Equatable, Identifiable {
        struct Option: Codable, Equatable, Identifiable {
            var value: String
            var label: String

            var id: String { value }
        }

        var key: String
        var label: String
        var help: String?
        var link: String?
        var type: String?
        var options: [Option]?

        var id: String { key }
    }

    var id: String
    var name: String?
    var version: String?
    var main: String?
    var permissions: Permissions?
    var settings: [Setting]?
    var requestHeaders: [RequestHeaders]?
}

struct ExternalPluginSetting: Codable, Equatable, Identifiable {
    var key: String
    var label: String
    var help: String?
    var link: String? = nil
    var type: String? = nil
    var options: [MyGoPluginManifest.Setting.Option]? = nil

    var id: String { key }
}

struct ExternalPlugin: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var version: String?
    var author: String?
    var sourceURL: String?
    var script: String
    var manifest: MyGoPluginManifest?
    var settings: [ExternalPluginSetting]
    var settingValues: [String: String]
    var isEnabled: Bool
    var importedAt: Date

    private enum CodingKeys: String, CodingKey {
        case id, name, version, author, sourceURL, script, manifest, settings, settingValues, isEnabled, importedAt
    }

    init(id: String, name: String, version: String?, author: String?, sourceURL: String?,
         script: String, manifest: MyGoPluginManifest?, settings: [ExternalPluginSetting],
         settingValues: [String: String], isEnabled: Bool, importedAt: Date) {
        self.id = id
        self.name = name
        self.version = version
        self.author = author
        self.sourceURL = sourceURL
        self.script = script
        self.manifest = manifest
        self.settings = settings
        self.settingValues = settingValues
        self.isEnabled = isEnabled
        self.importedAt = importedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        version = try container.decodeIfPresent(String.self, forKey: .version)
        author = try container.decodeIfPresent(String.self, forKey: .author)
        sourceURL = try container.decodeIfPresent(String.self, forKey: .sourceURL)
        script = try container.decode(String.self, forKey: .script)
        manifest = try container.decodeIfPresent(MyGoPluginManifest.self, forKey: .manifest)
        settings = try container.decodeIfPresent([ExternalPluginSetting].self, forKey: .settings) ?? []
        settingValues = try container.decodeIfPresent([String: String].self, forKey: .settingValues) ?? [:]
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        importedAt = try container.decodeIfPresent(Date.self, forKey: .importedAt) ?? .distantPast
    }
}

struct MyGoCommunityListing: Decodable, Equatable, Identifiable {
    let repository: String
    let displayName: String
    let owner: String
    let avatarURL: URL?
    let description: String
    let webURL: URL
    let stars: Int

    var id: String { repository.lowercased() }

    private enum CodingKeys: String, CodingKey {
        case fullName = "full_name"
        case name
        case description
        case webURL = "html_url"
        case stars = "stargazers_count"
        case owner
    }

    private struct Owner: Decodable {
        let login: String
        let avatarURL: URL?

        private enum CodingKeys: String, CodingKey {
            case login
            case avatarURL = "avatar_url"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repository = try container.decode(String.self, forKey: .fullName)
        let name = try container.decode(String.self, forKey: .name)
        displayName = Self.shortName(name)
        let author = try container.decode(Owner.self, forKey: .owner)
        owner = author.login
        avatarURL = author.avatarURL
        description = try container.decodeIfPresent(String.self, forKey: .description) ?? ""
        webURL = try container.decode(URL.self, forKey: .webURL)
        stars = try container.decode(Int.self, forKey: .stars)
    }

    static func shortName(_ name: String) -> String {
        let prefix = "mygo-music-"
        guard name.lowercased().hasPrefix(prefix) else { return name }
        var short = String(name.dropFirst(prefix.count))
        if short.lowercased().hasPrefix("plugin-") {
            short = String(short.dropFirst("plugin-".count))
        }
        return short.isEmpty ? name : short
    }
}

struct MyGoCommunityPage: Equatable {
    let listings: [MyGoCommunityListing]
    let hasMore: Bool
}

struct ExternalPluginSearchPage {
    let pluginID: String
    let source: String
    let tracks: [Track]
    let hasMore: Bool
    let error: String?
}

@MainActor
enum ExternalPluginRegistry {
    static let musicFree = ExternalPluginStore(kind: .musicFree)
    static let myGo = ExternalPluginStore(kind: .myGo)

    static func store(for kind: ExternalPluginKind) -> ExternalPluginStore {
        kind == .musicFree ? musicFree : myGo
    }
}

@MainActor
final class ExternalPluginStore: ObservableObject {
    enum ImportError: LocalizedError {
        case empty
        case tooLarge
        case invalidScript
        case invalidURL
        case invalidRepository
        case invalidManifest
        case invalidEntryPoint
        case download(Int)
        case communityUnavailable
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .empty: return "文件为空"
            case .tooLarge: return "插件文件超过 5 MB"
            case .invalidScript: return "不是有效的 JavaScript 插件文件"
            case .invalidURL: return "请输入有效的 HTTPS 插件链接"
            case .invalidRepository: return "请输入 GitHub 仓库地址或 owner/repository"
            case .invalidManifest: return "仓库根目录没有有效的 plugin.json"
            case .invalidEntryPoint: return "plugin.json 中的 main 路径无效"
            case .download(let status): return "下载失败（HTTP \(status)）"
            case .communityUnavailable: return "GitHub 社区插件目录暂时不可用，请稍后重试"
            case .keychain(let status): return "插件密码保存失败（\(status)）"
            }
        }
    }

    static let maximumFileSize = 5 * 1024 * 1024
    private static let communityCacheLifetime: TimeInterval = 60 * 60
    private static var communityCache: [String: (fetchedAt: Date, page: MyGoCommunityPage)] = [:]

    @Published private(set) var plugins: [ExternalPlugin] = []
    @Published private(set) var loadError: String?
    @Published private(set) var accountLabels: [String: String] = [:]
    @Published private(set) var likedRemoteIDs: [String: Set<String>] = [:]
    @Published private(set) var likedTracks: [String: [Track]] = [:]
    @Published private(set) var likedMore: [String: Bool] = [:]
    @Published private(set) var favoriteErrors: [String: String] = [:]

    let kind: ExternalPluginKind
    private let fileURL: URL
    private let keychainService = CodaIdentity.keychainService("external-plugin-settings")
    private var runtimes: [String: ExternalPluginRuntime] = [:]

    init(kind: ExternalPluginKind, fileURL: URL? = nil) {
        self.kind = kind
        self.fileURL = fileURL ?? CodaDirectories.applicationSupport("Plugins")
            .appendingPathComponent(kind.storageName, isDirectory: true)
            .appendingPathComponent("plugins.json")
        do {
            let data = try Data(contentsOf: self.fileURL)
            var saved = try JSONDecoder().decode([ExternalPlugin].self, from: data)
            let original = saved
            var migratedLegacySecrets = false
            for index in saved.indices {
                for setting in saved[index].settings where storesSecret(setting) {
                    let account = Self.keychainAccount(pluginID: saved[index].id, key: setting.key)
                    if let legacyValue = saved[index].settingValues[setting.key], !legacyValue.isEmpty {
                        try Self.storeSecret(legacyValue, service: keychainService, account: account)
                        migratedLegacySecrets = true
                    }
                    if let secret = try Self.loadSecret(service: keychainService, account: account) {
                        saved[index].settingValues[setting.key] = secret
                    } else {
                        saved[index].settingValues.removeValue(forKey: setting.key)
                    }
                }
            }
            plugins = saved
            if migratedLegacySecrets || saved != original {
                try persist(saved)
                loadError = nil
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            plugins = []
        } catch {
            loadError = error.localizedDescription
        }
    }

    func importMusicFree(_ data: Data, fileName: String, sourceURL: String? = nil) throws {
        guard !data.isEmpty else { throw ImportError.empty }
        guard data.count <= Self.maximumFileSize else { throw ImportError.tooLarge }
        guard let script = String(data: data, encoding: .utf8), !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.invalidScript
        }
        let name = (fileName as NSString).deletingPathExtension
        guard !name.isEmpty else { throw ImportError.invalidScript }
        try upsert(.init(
            id: Self.stableID(for: sourceURL ?? name),
            name: String(name.prefix(48)),
            version: nil,
            author: nil,
            sourceURL: sourceURL,
            script: script,
            manifest: nil,
            settings: Self.musicFreeSettings(in: script),
            settingValues: [:],
            isEnabled: true,
            importedAt: Date()
        ))
    }

    func importMusicFree(from address: String) async throws {
        let url = try Self.httpsURL(address)
        let data = try await Self.download(url)
        try importMusicFree(data, fileName: url.lastPathComponent, sourceURL: url.absoluteString)
    }

    func importMyGo(repository address: String) async throws {
        let (owner, repository) = try Self.repository(from: address)
        guard let metadataURL = URL(string: "https://api.github.com/repos/\(owner)/\(repository)") else {
            throw ImportError.invalidRepository
        }
        let metadataData = try await Self.download(metadataURL)
        guard let metadata = try? JSONSerialization.jsonObject(with: metadataData) as? [String: Any],
              let branch = metadata["default_branch"] as? String,
              !branch.isEmpty else { throw ImportError.invalidRepository }

        let root = "https://raw.githubusercontent.com/\(owner)/\(repository)/\(branch)"
        guard let manifestURL = URL(string: "\(root)/plugin.json") else { throw ImportError.invalidRepository }
        let manifestData = try await Self.download(manifestURL)
        guard manifestData.count <= Self.maximumFileSize,
              let manifest = try? JSONDecoder().decode(MyGoPluginManifest.self, from: manifestData),
              !manifest.id.isEmpty else { throw ImportError.invalidManifest }

        let entry = manifest.main ?? "index.js"
        guard Self.isSafeRelativePath(entry), let scriptURL = URL(string: "\(root)/\(entry)") else {
            throw ImportError.invalidEntryPoint
        }
        let scriptData = try await Self.download(scriptURL)
        guard scriptData.count <= Self.maximumFileSize,
              let script = String(data: scriptData, encoding: .utf8),
              !script.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ImportError.invalidScript
        }
        let record = ExternalPlugin(
            id: "mygo-\(manifest.id)",
            name: manifest.name?.isEmpty == false ? manifest.name! : manifest.id,
            version: manifest.version,
            author: nil,
            sourceURL: "https://github.com/\(owner)/\(repository)",
            script: script,
            manifest: manifest,
            settings: (manifest.settings ?? []).map {
                ExternalPluginSetting(key: $0.key, label: $0.label, help: $0.help,
                                      link: $0.link, type: $0.type, options: $0.options)
            },
            settingValues: [:],
            isEnabled: true,
            importedAt: Date()
        )
        try upsert(record)
    }

    func fetchMyGoCommunity(query: String = "", page: Int = 1) async throws -> MyGoCommunityPage {
        guard kind == .myGo else { throw ImportError.communityUnavailable }
        let pageNumber = max(1, page)
        let cacheKey = "\(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):\(pageNumber)"
        if let cached = Self.communityCache[cacheKey],
           Date().timeIntervalSince(cached.fetchedAt) < Self.communityCacheLifetime {
            return cached.page
        }
        guard let url = Self.myGoCommunitySearchURL(query: query, page: page) else {
            throw ImportError.communityUnavailable
        }
        let data = try await Self.download(url)
        guard let response = try? JSONDecoder().decode(GitHubCommunityResponse.self, from: data) else {
            throw ImportError.communityUnavailable
        }
        let seen = pageNumber * 30
        let result = MyGoCommunityPage(
            listings: response.items,
            hasMore: response.items.count == 30 && seen < min(response.totalCount, 1000)
        )
        Self.communityCache[cacheKey] = (Date(), result)
        return result
    }

    func searchSongs(_ keyword: String, limit: Int, offset: Int) async -> [ExternalPluginSearchPage] {
        var pages: [ExternalPluginSearchPage] = []
        for plugin in plugins where plugin.isEnabled {
            do {
                let result: [String: Any]
                switch kind {
                case .myGo:
                    let raw = try await invoke(plugin, function: "search", arguments: [[
                        "query": keyword, "kind": "tracks", "offset": offset,
                    ]])
                    result = try Self.object(from: raw)
                    let tracks = result["tracks"] as? [[String: Any]] ?? []
                    pages.append(ExternalPluginSearchPage(
                        pluginID: plugin.id,
                        source: "\(kind == .myGo ? "MyGo" : "MusicFree") · \(plugin.name)",
                        tracks: tracks.compactMap { Self.track($0, plugin: plugin, kind: kind, durationInMilliseconds: true) },
                        hasMore: result["more"] as? Bool ?? false,
                        error: nil))
                case .musicFree:
                    let page = offset / max(limit, 1) + 1
                    let raw = try await invoke(plugin, function: "search",
                                               arguments: [keyword, page, "music"])
                    result = try Self.object(from: raw)
                    guard let tracks = result["data"] as? [[String: Any]] else {
                        throw ImportError.invalidScript
                    }
                    pages.append(ExternalPluginSearchPage(
                        pluginID: plugin.id,
                        source: "\(kind == .myGo ? "MyGo" : "MusicFree") · \(plugin.name)",
                        tracks: tracks.compactMap { Self.track($0, plugin: plugin, kind: kind, durationInMilliseconds: false) },
                        hasMore: result["isEnd"] as? Bool == false,
                        error: nil))
                }
            } catch {
                pages.append(ExternalPluginSearchPage(
                    pluginID: plugin.id,
                    source: "\(kind == .myGo ? "MyGo" : "MusicFree") · \(plugin.name)",
                    tracks: [], hasMore: false,
                    error: "\(plugin.name)：\(error.localizedDescription)"))
            }
        }
        return pages
    }

    func resolveStream(for track: Track, quality: String) async throws -> (
        url: URL, headers: [String: String], bitRate: Int?, type: String?
    ) {
        guard let reference = track.externalPlugin,
              reference.kind == kind,
              let plugin = plugins.first(where: { $0.id == reference.pluginID && $0.isEnabled }) else {
            throw ExternalPluginRuntime.RuntimeError.disabled
        }
        let response: [String: Any]
        switch kind {
        case .myGo:
            response = try Self.object(from: try await invoke(plugin, function: "stream", arguments: [[
                "id": reference.remoteID, "quality": quality,
            ]]))
        case .musicFree:
            let item: [String: Any] = [
                "id": reference.remoteID,
                "platform": plugin.name,
                "title": track.name,
                "artist": track.artistNames,
                "album": track.album.name,
                "artwork": track.album.picUrl ?? "",
                "duration": track.duration,
            ]
            var resolved: [String: Any]?
            for candidate in Self.musicFreeQualityOrder(quality) {
                let raw = try await invoke(plugin, function: "getMediaSource",
                                           arguments: [item, candidate])
                guard let data = raw.data(using: .utf8),
                      let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                      let result = value as? [String: Any],
                      let address = result["url"] as? String,
                      let url = URL(string: address),
                      ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else {
                    continue
                }
                resolved = result
                break
            }
            guard let resolved else {
                throw ExternalPluginRuntime.RuntimeError.failed("插件没有返回有效的播放地址")
            }
            response = resolved
        }
        guard let rawURL = response["url"] as? String,
              let url = URL(string: rawURL),
              ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else {
            throw ExternalPluginRuntime.RuntimeError.failed("插件没有返回有效的播放地址")
        }
        var headers = response["headers"] as? [String: String] ?? [:]
        if let userAgent = response["userAgent"] as? String, !userAgent.isEmpty {
            headers["User-Agent"] = userAgent
        }
        if kind == .myGo {
            headers.merge(Self.manifestHeaders(plugin: plugin, url: url, values: plugin.settingValues)) {
                _, pluginHeader in pluginHeader
            }
        }
        return (url, headers, response["bitRate"] as? Int, response["type"] as? String)
    }

    func accountLabel(for pluginID: String) -> String {
        accountLabels[pluginID] ?? "未登录"
    }

    func supportsSignIn(_ pluginID: String) -> Bool {
        supportsFunction("signIn", pluginID: pluginID)
    }

    func supportsSignOut(_ pluginID: String) -> Bool {
        supportsFunction("signOut", pluginID: pluginID)
    }

    private func supportsFunction(_ name: String, pluginID: String) -> Bool {
        guard kind == .myGo, let plugin = plugins.first(where: { $0.id == pluginID }) else { return false }
        let escapedName = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"\bexport\s+(?:async\s+)?function\s+"# + escapedName
            + #"\b|\bexport\s*\{[^}]*\b"# + escapedName + #"\b"#
        return plugin.script.range(of: pattern, options: .regularExpression) != nil
    }

    func refreshAccount(_ pluginID: String) async throws {
        guard kind == .myGo, let plugin = plugins.first(where: { $0.id == pluginID && $0.isEnabled }) else {
            throw ExternalPluginRuntime.RuntimeError.disabled
        }
        let raw = try await invoke(plugin, function: "account", arguments: [])
        guard let data = raw.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
            accountLabels[pluginID] = "未登录"
            return
        }
        let name = Self.string(value["name"]) ?? Self.string(value["id"])
        accountLabels[pluginID] = name ?? "未登录"
    }

    func signIn(_ pluginID: String) async throws {
        guard kind == .myGo, let plugin = plugins.first(where: { $0.id == pluginID && $0.isEnabled }) else {
            throw ExternalPluginRuntime.RuntimeError.disabled
        }
        _ = try await invoke(plugin, function: "signIn", arguments: [])
        try await refreshAccount(pluginID)
    }

    func signOut(_ pluginID: String) async throws {
        guard kind == .myGo, let plugin = plugins.first(where: { $0.id == pluginID && $0.isEnabled }) else {
            throw ExternalPluginRuntime.RuntimeError.disabled
        }
        _ = try await invoke(plugin, function: "signOut", arguments: [])
        accountLabels[pluginID] = "未登录"
        likedRemoteIDs[pluginID] = []
        likedTracks[pluginID] = []
        likedMore[pluginID] = false
    }

    func isLiked(_ track: Track) -> Bool {
        guard let reference = track.externalPlugin, reference.kind == kind else { return false }
        return likedRemoteIDs[reference.pluginID, default: []].contains(reference.remoteID)
    }

    func refreshFavoriteStatus(for tracks: [Track]) async {
        guard kind == .myGo else { return }
        let grouped = Dictionary(grouping: tracks.compactMap(\.externalPlugin), by: \.pluginID)
        for (pluginID, references) in grouped {
            guard let plugin = plugins.first(where: { $0.id == pluginID && $0.isEnabled }) else { continue }
            let ids = Array(Set(references.map(\.remoteID)))
            do {
                let raw = try await invoke(plugin, function: "isLiked", arguments: [["ids": ids]])
                let values = try Self.object(from: raw)
                var liked = likedRemoteIDs[pluginID, default: []]
                liked.subtract(ids)
                liked.formUnion(ids.filter { (values[$0] as? Bool) == true })
                likedRemoteIDs[pluginID] = liked
                favoriteErrors[pluginID] = nil
            } catch {
                favoriteErrors[pluginID] = error.localizedDescription
            }
        }
    }

    func toggleFavorite(_ track: Track) async throws {
        guard kind == .myGo, let reference = track.externalPlugin, reference.kind == kind,
              let plugin = plugins.first(where: { $0.id == reference.pluginID && $0.isEnabled }) else {
            throw ExternalPluginRuntime.RuntimeError.disabled
        }
        let on = !isLiked(track)
        _ = try await invoke(plugin, function: "like", arguments: [[
            "id": reference.remoteID, "on": on,
        ]])
        var ids = likedRemoteIDs[reference.pluginID, default: []]
        if on {
            ids.insert(reference.remoteID)
            likedTracks[reference.pluginID, default: []].removeAll { $0.externalPlugin?.remoteID == reference.remoteID }
            likedTracks[reference.pluginID, default: []].insert(track, at: 0)
        } else {
            ids.remove(reference.remoteID)
        }
        likedRemoteIDs[reference.pluginID] = ids
        if !on {
            likedTracks[reference.pluginID]?.removeAll { $0.externalPlugin?.remoteID == reference.remoteID }
        }
    }

    func refreshLikedTracks(_ pluginID: String, offset: Int = 0) async throws {
        guard kind == .myGo, let plugin = plugins.first(where: { $0.id == pluginID && $0.isEnabled }) else {
            throw ExternalPluginRuntime.RuntimeError.disabled
        }
        let raw = try await invoke(plugin, function: "liked", arguments: [["offset": max(0, offset)]])
        let result = try Self.object(from: raw)
        let values = result["tracks"] as? [[String: Any]] ?? []
        let tracks = values.compactMap {
            Self.track($0, plugin: plugin, kind: kind, durationInMilliseconds: true)
        }
        let trackIDs = Set(tracks.compactMap { $0.externalPlugin?.remoteID })
        let more = result["more"] as? Bool ?? false
        if offset == 0 {
            likedTracks[pluginID] = tracks
            if more {
                likedRemoteIDs[pluginID, default: []].formUnion(trackIDs)
            } else {
                likedRemoteIDs[pluginID] = trackIDs
            }
        } else {
            var existing = Set(likedTracks[pluginID, default: []].compactMap { $0.externalPlugin?.remoteID })
            likedTracks[pluginID, default: []].append(contentsOf: tracks.filter {
                guard let remoteID = $0.externalPlugin?.remoteID else { return false }
                return existing.insert(remoteID).inserted
            })
            likedRemoteIDs[pluginID, default: []].formUnion(trackIDs)
        }
        likedMore[pluginID] = more
    }

    static func myGoCommunitySearchURL(query: String, page: Int) -> URL? {
        var components = URLComponents(string: "https://api.github.com/search/repositories")
        let searchTerm = [query.trimmingCharacters(in: .whitespacesAndNewlines),
                          "topic:mygo-music-plugin", "archived:false"]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        components?.queryItems = [
            URLQueryItem(name: "q", value: searchTerm),
            URLQueryItem(name: "sort", value: "stars"),
            URLQueryItem(name: "per_page", value: "30"),
            URLQueryItem(name: "page", value: String(max(1, page))),
        ]
        return components?.url
    }

    func setEnabled(_ id: String, _ enabled: Bool) throws {
        var updated = plugins
        guard let index = updated.firstIndex(where: { $0.id == id }) else { return }
        updated[index].isEnabled = enabled
        try save(updated)
        if !enabled { closeRuntime(id) }
    }

    func setSetting(_ id: String, key: String, value: String) throws {
        var updated = plugins
        guard let index = updated.firstIndex(where: { $0.id == id }),
              let setting = updated[index].settings.first(where: { $0.key == key }) else { return }
        if storesSecret(setting) {
            try Self.storeSecret(value, service: keychainService,
                                 account: Self.keychainAccount(pluginID: id, key: key))
        }
        updated[index].settingValues[key] = value
        try save(updated)
        closeRuntime(id)
    }

    func remove(_ id: String) throws {
        let removed = plugins.first(where: { $0.id == id })
        let updated = plugins.filter { $0.id != id }
        try save(updated)
        closeRuntime(id)
        if let removed {
            for setting in removed.settings where storesSecret(setting) {
                try Self.deleteSecret(service: keychainService,
                                      account: Self.keychainAccount(pluginID: id, key: setting.key))
            }
            try ExternalPluginRuntime.removeStorage(pluginID: id)
        }
    }

    func update(_ plugin: ExternalPlugin) async throws {
        guard let address = plugin.sourceURL else { throw ImportError.invalidURL }
        switch kind {
        case .musicFree:
            try await importMusicFree(from: address)
        case .myGo:
            try await importMyGo(repository: address)
        }
    }

    private func upsert(_ plugin: ExternalPlugin) throws {
        var updatedPlugins = plugins
        if let index = updatedPlugins.firstIndex(where: { $0.id == plugin.id }) {
            var updated = plugin
            updated.isEnabled = updatedPlugins[index].isEnabled
            updated.settingValues = updatedPlugins[index].settingValues
            for setting in updatedPlugins[index].settings where storesSecret(setting) {
                guard let replacement = updated.settings.first(where: { $0.key == setting.key }),
                      storesSecret(replacement) else {
                    updated.settingValues.removeValue(forKey: setting.key)
                    try Self.deleteSecret(service: keychainService,
                                          account: Self.keychainAccount(pluginID: plugin.id, key: setting.key))
                    continue
                }
                updated.settingValues[setting.key] = try Self.loadSecret(
                    service: keychainService,
                    account: Self.keychainAccount(pluginID: plugin.id, key: setting.key)
                ) ?? updated.settingValues[setting.key] ?? ""
            }
            updatedPlugins[index] = updated
        } else {
            updatedPlugins.append(plugin)
        }
        try save(updatedPlugins)
        closeRuntime(plugin.id)
    }

    private func invoke(_ plugin: ExternalPlugin, function: String, arguments: [Any]) async throws -> String {
        let runtime: ExternalPluginRuntime
        if let existing = runtimes[plugin.id] {
            runtime = existing
        } else {
            runtime = try ExternalPluginRuntime(plugin: plugin)
            runtimes[plugin.id] = runtime
        }
        return try await runtime.invoke(function, arguments: arguments,
                                       timeout: function == "signIn" ? 300 : 30)
    }

    private func closeRuntime(_ id: String) {
        runtimes.removeValue(forKey: id)?.close()
    }

    private static func object(from json: String) throws -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let value = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? [String: Any] else {
            throw ImportError.invalidScript
        }
        return value
    }

    private static func track(_ value: [String: Any], plugin: ExternalPlugin,
                              kind: ExternalPluginKind, durationInMilliseconds: Bool) -> Track? {
        guard let remoteID = string(value["id"]), !remoteID.isEmpty,
              let name = string(value["name"] ?? value["title"]), !name.isEmpty else { return nil }
        let albumValue = value["album"] as? [String: Any] ?? [:]
        let albumName = string(albumValue["name"] ?? value["album"]) ?? ""
        let albumID = string(albumValue["id"] ?? value["albumId"]) ?? albumName
        let artists: [ArtistRef]
        if let sourceArtists = value["artists"] as? [[String: Any]] {
            artists = sourceArtists.compactMap { item in
                guard let name = string(item["name"]), !name.isEmpty else { return nil }
                return ArtistRef(id: stableIntID(pluginID: plugin.id, value: "artist:\(string(item["id"]) ?? name)"), name: name)
            }
        } else {
            let names = (value["artist"] as? [String] ?? value["artists"] as? [String])
                ?? string(value["artist"] ?? value["artists"])?
                    .components(separatedBy: CharacterSet(charactersIn: "/、,，&"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                ?? []
            artists = names.map {
                ArtistRef(id: stableIntID(pluginID: plugin.id, value: "artist:\($0)"), name: $0)
            }
        }
        let artwork = string(value["artwork"] ?? value["coverURL"] ?? value["coverUrl"]
                             ?? value["cover"]
                             ?? albumValue["imageUrl"] ?? albumValue["picUrl"])
        let cover = artwork.flatMap(URL.init(string:))
        let durationValue = value["duration"] as? Double
            ?? (value["duration"] as? Int).map(Double.init)
            ?? (value["durationMS"] as? Int).map(Double.init)
            ?? 0
        let durationMS = durationInMilliseconds || value["durationMS"] != nil
            ? Int(durationValue)
            : Int(durationValue * 1000)
        let shareURL = kind == .myGo ? string(value["url"]).flatMap(URL.init(string:)) : nil
        let reference = ExternalPluginTrackReference(
            pluginID: plugin.id, kind: kind, remoteID: remoteID,
            sourceName: string(value["platform"] ?? value["source"]) ?? plugin.name,
            shareURL: shareURL)
        let localID = ExternalPluginTrackReference.localTrackID(pluginID: plugin.id, remoteID: remoteID)
        return Track(
            id: localID,
            name: name,
            externalPlugin: reference,
            artists: artists,
            album: AlbumRef(id: stableIntID(pluginID: plugin.id, value: "album:\(albumID)"),
                            name: albumName, picUrl: artwork),
            durationMS: max(0, durationMS),
            alias: (value["alias"] as? [String]) ?? [])
    }

    private static func string(_ value: Any?) -> String? {
        guard let value, !(value is NSNull) else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.stringValue
        }
        return nil
    }

    private static func stableIntID(pluginID: String, value: String) -> Int {
        ExternalPluginTrackReference.localTrackID(pluginID: pluginID, remoteID: value)
    }

    private static func musicFreeQuality(_ quality: String) -> String {
        switch quality.lowercased() {
        case "low": return "low"
        case "standard": return "standard"
        case "higher", "high": return "high"
        default: return "super"
        }
    }

    private static func musicFreeQualityOrder(_ quality: String) -> [String] {
        let qualities = ["low", "standard", "high", "super"]
        guard let requested = qualities.firstIndex(of: musicFreeQuality(quality)) else {
            return ["super", "high", "standard", "low"]
        }
        return Array(qualities[...requested].reversed())
    }

    private static func manifestHeaders(plugin: ExternalPlugin, url: URL,
                                        values: [String: String]) -> [String: String] {
        guard let host = url.host?.lowercased(),
              let manifest = plugin.manifest,
              let permissions = manifest.permissions?.network else { return [:] }
        let rules = manifest.requestHeaders ?? []
        var result: [String: String] = [:]
        for rule in rules where (rule.kinds ?? ["audio", "image"]).contains(where: { $0.lowercased() == "audio" }) {
            let matchesHost = rule.hosts.contains { pattern in
                let pattern = pattern.lowercased()
                if pattern.hasPrefix("*.") { return host.hasSuffix(String(pattern.dropFirst())) }
                return pattern == host
            }
            guard matchesHost else { continue }
            for (name, rawValue) in rule.headers {
                let lowerName = name.lowercased()
                guard !["host", "content-length", "connection", "transfer-encoding"].contains(lowerName) else { continue }
                result[name] = resolveSettingPlaceholders(in: rawValue, values: values)
            }
        }
        let canReachHost = permissions.contains { rule in
            if rule == "*" { return true }
            if rule.hasPrefix("*.") { return host.hasSuffix(String(rule.dropFirst())) }
            return rule.caseInsensitiveCompare(host) == .orderedSame
        }
        return canReachHost ? result : [:]
    }

    private static func resolveSettingPlaceholders(in value: String, values: [String: String]) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"\{setting:([^{}]+)\}"#) else { return value }
        var result = value
        let ns = value as NSString
        for match in regex.matches(in: value, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let keyRange = Range(match.range(at: 1), in: value),
                  let range = Range(match.range, in: result) else { continue }
            result.replaceSubrange(range, with: values[String(value[keyRange])] ?? "")
        }
        return result
    }

    private func save(_ plugins: [ExternalPlugin]) throws {
        try persist(plugins)
        self.plugins = plugins
        loadError = nil
    }

    private func persist(_ plugins: [ExternalPlugin]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let persisted = plugins.map { plugin in
            var sanitized = plugin
            for setting in plugin.settings where storesSecret(setting) {
                sanitized.settingValues.removeValue(forKey: setting.key)
            }
            return sanitized
        }
        try encoder.encode(persisted).write(to: fileURL, options: .atomic)
    }

    private func storesSecret(_ setting: ExternalPluginSetting) -> Bool {
        kind == .musicFree || setting.type?.lowercased() == "password"
    }

    private static func keychainAccount(pluginID: String, key: String) -> String {
        "\(pluginID):\(key)"
    }

    private static func storeSecret(_ value: String, service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        let result: OSStatus
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = Data(value.utf8)
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            result = SecItemAdd(insert as CFDictionary, nil)
        } else {
            result = status
        }
        guard result == errSecSuccess else { throw ImportError.keychain(result) }
    }

    private static func loadSecret(service: String, account: String) throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            throw ImportError.keychain(status == errSecSuccess ? errSecDecode : status)
        }
        return value
    }

    private static func deleteSecret(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ImportError.keychain(status)
        }
    }

    private static func stableID(for value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func musicFreeSettings(in script: String) -> [ExternalPluginSetting] {
        guard let declaration = script.range(of: #"userVariables\s*:\s*\["#, options: .regularExpression),
              let end = script[declaration.upperBound...].firstIndex(of: "]") else { return [] }
        let body = script[declaration.upperBound..<end]
        let objectPattern = #"\{[^{}]*\}"#
        guard let objectRegex = try? NSRegularExpression(pattern: objectPattern) else { return [] }
        let nsBody = body as NSString
        return objectRegex.matches(in: String(body), range: NSRange(location: 0, length: nsBody.length))
            .compactMap { match in
                let object = nsBody.substring(with: match.range)
                guard let key = jsStringProperty("key", in: object), !key.isEmpty else { return nil }
                let label = jsStringProperty("name", in: object).flatMap { $0.isEmpty ? nil : $0 } ?? key
                return ExternalPluginSetting(
                    key: key,
                    label: String(label.prefix(80)),
                    help: jsStringProperty("hint", in: object).map { String($0.prefix(240)) }
                )
            }
    }

    private static func jsStringProperty(_ name: String, in object: String) -> String? {
        let escapedName = NSRegularExpression.escapedPattern(for: name)
        let pattern = #"(?:["']\#(escapedName)["']\s*:\s*(["'])(.*?)\1|\#(escapedName)\s*:\s*(["'])(.*?)\3)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: object, range: NSRange(object.startIndex..., in: object)) else { return nil }
        let capture = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : match.range(at: 4)
        guard let range = Range(capture, in: object) else { return nil }
        return String(object[range])
    }

    private static func httpsURL(_ address: String) throws -> URL {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https",
              url.host != nil else { throw ImportError.invalidURL }
        return url
    }

    private static func repository(from address: String) throws -> (String, String) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let components: [String]
        if let url = URL(string: trimmed), let host = url.host?.lowercased(), host == "github.com" {
            components = url.pathComponents.filter { $0 != "/" }
        } else {
            components = trimmed.split(separator: "/").map(String.init)
        }
        guard components.count >= 2 else { throw ImportError.invalidRepository }
        let owner = components[0]
        let repository = components[1].replacingOccurrences(of: ".git", with: "")
        let valid = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard owner.unicodeScalars.allSatisfy(valid.contains),
              repository.unicodeScalars.allSatisfy(valid.contains),
              !owner.isEmpty, !repository.isEmpty,
              owner != ".", owner != "..", repository != ".", repository != ".." else {
            throw ImportError.invalidRepository
        }
        return (owner, repository)
    }

    private static func isSafeRelativePath(_ value: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/")
        guard !value.isEmpty, !value.hasPrefix("/"),
              value.unicodeScalars.allSatisfy(allowed.contains) else { return false }
        return value.split(separator: "/").allSatisfy { $0 != "." && $0 != ".." }
    }

    private static func download(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Coda/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if url.host == "api.github.com", (http.statusCode == 403 || http.statusCode == 429) {
                throw ImportError.communityUnavailable
            }
            throw ImportError.download(http.statusCode)
        }
        return data
    }

    private struct GitHubCommunityResponse: Decodable {
        let totalCount: Int
        let items: [MyGoCommunityListing]

        private enum CodingKeys: String, CodingKey {
            case totalCount = "total_count"
            case items
        }
    }
}
