import Combine
import Foundation
import Security

enum ExternalPluginKind: String, CaseIterable, Codable, Identifiable {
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

    let kind: ExternalPluginKind
    private let fileURL: URL
    private let keychainService = CodaIdentity.keychainService("external-plugin-settings")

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
    }

    func remove(_ id: String) throws {
        let removed = plugins.first(where: { $0.id == id })
        let updated = plugins.filter { $0.id != id }
        try save(updated)
        if let removed {
            for setting in removed.settings where storesSecret(setting) {
                try Self.deleteSecret(service: keychainService,
                                      account: Self.keychainAccount(pluginID: id, key: setting.key))
            }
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
        let pattern = #"(?:["']"# + escapedName + #)["']\s*:\s*(["'])(.*?)\1|"# + escapedName + #"\s*:\s*(["'])(.*?)\3"#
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
