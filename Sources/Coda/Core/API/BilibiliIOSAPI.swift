#if os(iOS)
import AVFoundation
import CryptoKit
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

struct BilibiliQR: Equatable {
    let key: String
    let url: URL
}

enum BilibiliQRStatus: Equatable {
    case waiting, scanned, expired, confirmed
}

struct BilibiliVideo: Identifiable, Hashable {
    let bvid: String
    let aid: Int64
    var title: String
    var description: String
    var uploader: String
    var uploaderID: Int64
    var coverURL: URL?
    var duration: TimeInterval
    var playCount: Int64
    var parts: [Part] = []
    var season: [Part] = []
    var requestedPage = 1

    var id: String { bvid }

    struct Part: Identifiable, Hashable {
        let cid: Int64
        let page: Int
        let title: String
        let duration: TimeInterval
        var videoBVID: String? = nil
        var id: Int64 { cid }
    }
}

struct BilibiliFavoriteFolder: Identifiable, Hashable {
    let id: Int64
    let title: String
    let count: Int
}

struct BilibiliSubscribedSeason: Identifiable, Hashable {
    let id: Int64
    let uploaderID: Int64
    let title: String
    let uploader: String
    let coverURL: URL?
    let count: Int
}

struct BilibiliComment: Identifiable, Hashable {
    let id: Int64
    let rootID: Int64
    let parentID: Int64
    let author: String
    let message: String
    let likes: Int
    let isLiked: Bool
    let replyCount: Int
    var replies: [BilibiliComment] = []
}

struct BilibiliCommentPage {
    let items: [BilibiliComment]
    let nextPage: Int
    let isEnd: Bool
    let total: Int64
}

struct BilibiliDanmaku: Identifiable, Hashable {
    let id: Int
    let time: TimeInterval
    let mode: Int
    let color: UInt32
    let text: String
}

struct BilibiliSubtitleLine: Identifiable, Hashable {
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    var id: String { "\(start)-\(end)" }
}

struct BilibiliChapter: Identifiable, Hashable {
    let start: TimeInterval
    let title: String
    var id: String { "\(start)-\(title)" }
}

enum BilibiliAPIError: LocalizedError {
    case invalidResponse, invalidLoginResponse(Int), api(Int, String), invalidVideo, notLoggedIn, noAudio, previewOnly

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "哔哩哔哩返回了无法识别的数据"
        case .invalidLoginResponse(let status):
            return "哔哩哔哩登录接口返回了非预期响应（HTTP \(status)）；请刷新二维码后重试"
        case .api(let code, let message): return "哔哩哔哩请求失败（\(code)）：\(message)"
        case .invalidVideo: return "请提供有效的哔哩哔哩 BV 号或视频链接"
        case .notLoggedIn: return "请先登录哔哩哔哩账号"
        case .noAudio: return "此视频没有可播放的音频流"
        case .previewOnly: return "此视频仅提供试看，无法完整播放"
        }
    }
}

@MainActor
final class BilibiliIOSAPI {
    static let shared = BilibiliIOSAPI()

    private static let apiOrigin = "https://api.bilibili.com"
    private static let passportOrigin = "https://passport.bilibili.com"
    private static let credentialKey = "bilibili.ios.session.v1"
    private static let pendingQRKey = "bilibili.ios.qr.pending.v1"
    private let session: URLSession
    private(set) var cookie: String
    private var pendingQR: BilibiliQR?
    private var verifiedLoginCache: (cookie: String, accountID: Int64, nickname: String, verifiedAt: Date)?
    private var passportCookie = ""
    private var searchVisitorCookie = ""
    private var searchSessionCreatedAt: Date?
    private var wbiSaltCache: (salt: String, fetchedAt: Date)?

    private init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 20
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
        let credentials = ProviderCredentialDefaults.shared
        cookie = (credentials.dictionary(forKey: Self.credentialKey) as? [String: String])?["cookie"] ?? ""
        if let saved = credentials.dictionary(forKey: Self.pendingQRKey) as? [String: String],
           let key = saved["key"], !key.isEmpty,
           let text = saved["url"], let url = URL(string: text),
           url.scheme?.lowercased() == "https",
           ["account.bilibili.com", "passport.bilibili.com"].contains(url.host?.lowercased() ?? ""),
           url.user == nil, url.password == nil, url.port == nil {
            pendingQR = BilibiliQR(key: key, url: url)
        }
    }

    var isLoggedIn: Bool { !cookie.isEmpty }

    func verifiedLogin() async throws -> (accountID: Int64, nickname: String, cookie: String)? {
        guard !cookie.isEmpty else { return nil }
        if let cached = verifiedLoginCache, cached.cookie == cookie,
           Date().timeIntervalSince(cached.verifiedAt) < 600 {
            return (cached.accountID, cached.nickname, cookie)
        }
        let profile = try await request("/x/web-interface/nav")
        guard let data = profile["data"] as? [String: Any],
              data["isLogin"] as? Bool == true,
              let accountID = Self.int64(data["mid"]), accountID > 0 else {
            throw BilibiliAPIError.notLoggedIn
        }
        let nickname = Self.string(data["uname"])
        verifiedLoginCache = (cookie, accountID, nickname, Date())
        return (accountID, nickname, cookie)
    }

    func importLogin(cookie importedCookie: String, expectedAccountID: Int64) async throws {
        guard expectedAccountID > 0, !importedCookie.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BilibiliAPIError.invalidResponse
        }
        let previousCookie = cookie
        cookie = importedCookie
        do {
            let profile = try await request("/x/web-interface/nav")
            guard let data = profile["data"] as? [String: Any],
                  data["isLogin"] as? Bool == true,
                  Self.int64(data["mid"]) == expectedAccountID,
                  let nickname = data["uname"] as? String else {
                throw BilibiliAPIError.notLoggedIn
            }
            try clearPendingQR()
            guard ProviderCredentialDefaults.shared.set(["cookie": importedCookie], forKey: Self.credentialKey) else {
                throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
            }
            verifiedLoginCache = (importedCookie, expectedAccountID, nickname, Date())
            wbiSaltCache = nil
        } catch {
            cookie = previousCookie
            throw error
        }
    }

    func qrCode(forceRefresh: Bool = false) async throws -> BilibiliQR {
        if !forceRefresh, let pendingQR { return pendingQR }
        passportCookie = ""
        let result = try await passportRequest("/x/passport-login/web/qrcode/generate")
        guard let data = result["data"] as? [String: Any],
              let text = data["url"] as? String, let url = URL(string: text),
              url.scheme?.lowercased() == "https",
              ["account.bilibili.com", "passport.bilibili.com"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil,
              let key = data["qrcode_key"] as? String, !key.isEmpty else {
            throw BilibiliAPIError.invalidLoginResponse(200)
        }
        let newQR = BilibiliQR(key: key, url: url)
        guard ProviderCredentialDefaults.shared.set(
            ["key": newQR.key, "url": newQR.url.absoluteString], forKey: Self.pendingQRKey
        ) else {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        pendingQR = newQR
        return newQR
    }

    func pollQR(_ key: String) async throws -> BilibiliQRStatus {
        let result = try await passportRequest("/x/passport-login/web/qrcode/poll",
                                               query: [("qrcode_key", key)], allowQRStatus: true)
        let payload = result["data"] as? [String: Any]
        guard let code = Self.int64(payload?["code"]) ?? Self.int64(result["code"]) else {
            throw BilibiliAPIError.invalidLoginResponse(200)
        }
        switch code {
        case 0:
            let headers = (result["_set_cookie"] as? [String]) ?? []
            let received = headers.compactMap { $0.split(separator: ";", maxSplits: 1).first.map(String.init) }
            guard !received.isEmpty else { throw BilibiliAPIError.invalidLoginResponse(200) }
            let value = received.joined(separator: "; ")
            let previousCookie = cookie
            cookie = value
            do {
                let profile = try await request("/x/web-interface/nav")
                guard let data = profile["data"] as? [String: Any],
                      data["isLogin"] as? Bool == true,
                      let accountID = Self.int64(data["mid"]), accountID > 0,
                      let nickname = data["uname"] as? String else {
                    throw BilibiliAPIError.notLoggedIn
                }
                try clearPendingQR()
                guard ProviderCredentialDefaults.shared.set(["cookie": value], forKey: Self.credentialKey) else {
                    throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
                }
                verifiedLoginCache = (value, accountID, nickname, Date())
                wbiSaltCache = nil
            } catch {
                cookie = previousCookie
                throw error
            }
            return .confirmed
        case 86090: return .scanned
        case 86101: return .waiting
        case 86038: return .expired
        default:
            throw BilibiliAPIError.api(
                Int(code), payload?["message"] as? String ?? result["message"] as? String ?? "二维码登录失败"
            )
        }
    }

    func logout() throws {
        try clearPendingQR()
        ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
        if let error = ProviderCredentialDefaults.shared.lastError {
            throw MusicProviderError.storage(error)
        }
        cookie = ""
        verifiedLoginCache = nil
        wbiSaltCache = nil
    }

    private func clearPendingQR() throws {
        ProviderCredentialDefaults.shared.removeObject(forKey: Self.pendingQRKey)
        if let error = ProviderCredentialDefaults.shared.lastError {
            throw MusicProviderError.storage(error)
        }
        pendingQR = nil
    }

    func search(_ text: String, page: Int = 1, pageSize: Int = 20) async throws -> [BilibiliVideo] {
        if let parsed = try await resolveVideoReference(in: text) {
            var video = try await video(bvid: parsed.bvid)
            video.requestedPage = parsed.page
            return [video]
        }
        let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return [] }
        try await ensureSearchSession()
        let result = try await request("/x/web-interface/search/type", query: [
            ("search_type", "video"), ("keyword", keyword), ("page", "\(max(1, page))"),
            ("pagesize", "\(min(50, max(1, pageSize)))"),
        ], referer: "https://search.bilibili.com/")
        guard let data = result["data"] as? [String: Any],
              let items = data["result"] as? [[String: Any]] else { throw BilibiliAPIError.invalidResponse }
        return items.compactMap(Self.videoFromSearch)
    }

    func searchSuggestions(_ keyword: String) async throws -> [String] {
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, keyword.count <= 100,
              Self.videoReference(in: keyword) == nil else { return [] }
        guard var components = URLComponents(string: "https://s.search.bilibili.com/main/suggest") else {
            throw BilibiliAPIError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "term", value: keyword),
            URLQueryItem(name: "main_ver", value: "v1"),
            URLQueryItem(name: "func", value: "suggest"),
            URLQueryItem(name: "suggest_type", value: "accurate"),
            URLQueryItem(name: "sub_type", value: "tag"),
            URLQueryItem(name: "tag_num", value: "8"),
            URLQueryItem(name: "highlight", value: ""),
        ]
        guard let url = components.url else { throw BilibiliAPIError.invalidResponse }
        let result = try await request(url: url, referer: "https://search.bilibili.com/")
        guard let tags = (result["result"] as? [String: Any])?["tag"] as? [[String: Any]] else {
            return []
        }
        var seen = Set<String>()
        return tags.compactMap { tag in
            let value = Self.string(tag["value"] ?? tag["term"])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.count <= 100, seen.insert(value).inserted else { return nil }
            return value
        }.prefix(8).map { $0 }
    }

    func video(bvid: String) async throws -> BilibiliVideo {
        guard Self.validBVID(bvid) else { throw BilibiliAPIError.invalidVideo }
        let result = try await request("/x/web-interface/view", query: [("bvid", bvid)])
        guard let data = result["data"] as? [String: Any],
              let id = data["bvid"] as? String, let aid = Self.int64(data["aid"]),
              let owner = data["owner"] as? [String: Any],
              let pages = data["pages"] as? [[String: Any]] else { throw BilibiliAPIError.invalidResponse }
        let sections = (data["ugc_season"] as? [String: Any])?["sections"] as? [[String: Any]] ?? []
        let episodes = sections.flatMap { $0["episodes"] as? [[String: Any]] ?? [] }
        let season = episodes.compactMap(Self.partFromEpisode)
        return BilibiliVideo(
            bvid: id,
            aid: aid,
            title: Self.string(data["title"]),
            description: Self.string(data["desc"]),
            uploader: Self.string(owner["name"]),
            uploaderID: Self.int64(owner["mid"]) ?? 0,
            coverURL: Self.webURL(data["pic"]),
            duration: TimeInterval(Self.int64(data["duration"]) ?? 0),
            playCount: Self.int64((data["stat"] as? [String: Any])?["view"]) ?? 0,
            parts: pages.compactMap(Self.partFromPage),
            season: season
        )
    }

    func recommendedVideos(page: Int = 1) async throws -> [BilibiliVideo] {
        if isLoggedIn {
            try await ensureSearchSession()
            let salt = try await wbiSalt(requireLogin: true)
            let values = [
                "version": "1", "feed_version": "V8", "homepage_ver": "1", "ps": "20",
                "fresh_idx": "\(max(1, page))", "brush": "\(max(1, page))", "fresh_type": "4",
            ]
            let query = Self.signedQuery(values, salt: salt)
            guard let url = URL(string: "\(Self.apiOrigin)/x/web-interface/wbi/index/top/feed/rcmd?\(query)") else {
                throw BilibiliAPIError.invalidResponse
            }
            let result = try await request(url: url)
            guard let items = (result["data"] as? [String: Any])?["item"] as? [[String: Any]] else {
                throw BilibiliAPIError.invalidResponse
            }
            var seen = Set<String>()
            return items.compactMap { item in
                guard item["goto"] as? String == "av", item["is_ad"] as? Bool != true,
                      let video = Self.videoFromSearch(item), seen.insert(video.bvid).inserted else { return nil }
                return video
            }
        }
        guard page <= 1 else { return [] }
        let result = try await request("/x/web-interface/index/top/rcmd", query: [("ps", "20")])
        guard let items = (result["data"] as? [String: Any])?["item"] as? [[String: Any]] else {
            throw BilibiliAPIError.invalidResponse
        }
        return items.compactMap(Self.videoFromSearch)
    }

    func dynamicVideos(offset: String? = nil) async throws -> (videos: [BilibiliVideo], nextOffset: String?, hasMore: Bool) {
        try await ensureSearchSession()
        var query = [("type", "all")]
        if let offset, !offset.isEmpty { query.append(("offset", offset)) }
        let result = try await request("/x/polymer/web-dynamic/v1/feed/all", query: query)
        guard let data = result["data"] as? [String: Any],
              let items = data["items"] as? [[String: Any]],
              let rawHasMore = Self.int64(data["has_more"]) else {
            throw BilibiliAPIError.invalidResponse
        }
        let hasMore = rawHasMore != 0
        let nextOffset: String?
        if let value = data["offset"] as? String {
            nextOffset = value
        } else if let value = data["offset"] as? NSNumber {
            nextOffset = value.stringValue
        } else {
            nextOffset = nil
        }
        guard !hasMore || !(nextOffset?.isEmpty ?? true) else {
            throw BilibiliAPIError.invalidResponse
        }
        let videos = items.compactMap { item -> BilibiliVideo? in
            guard let modules = item["modules"] as? [String: Any],
                  let dynamic = modules["module_dynamic"] as? [String: Any],
                  let archive = (dynamic["major"] as? [String: Any])?["archive"] as? [String: Any] else { return nil }
            return Self.videoFromDynamic(archive, author: modules["module_author"] as? [String: Any])
        }
        return (videos, hasMore ? nextOffset : nil, hasMore)
    }

    func favoriteFolders() async throws -> [BilibiliFavoriteFolder] {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        guard let profile = try await verifiedLogin() else {
            throw BilibiliAPIError.invalidResponse
        }
        let result = try await request("/x/v3/fav/folder/created/list-all",
                                       query: [("up_mid", "\(profile.accountID)")])
        guard let data = result["data"] as? [String: Any] else {
            throw BilibiliAPIError.invalidResponse
        }
        let folders: [[String: Any]]
        if let list = data["list"] as? [[String: Any]] {
            folders = list
        } else if data["list"] == nil || data["list"] is NSNull {
            folders = []
        } else {
            throw BilibiliAPIError.invalidResponse
        }
        return folders.compactMap { folder in
            guard let id = Self.int64(folder["id"]) else { return nil }
            return BilibiliFavoriteFolder(id: id, title: Self.string(folder["title"]),
                                          count: Int(Self.int64(folder["media_count"]) ?? 0))
        }
    }

    func subscribedSeasons(page: Int = 1) async throws -> (seasons: [BilibiliSubscribedSeason], hasMore: Bool) {
        guard let profile = try await verifiedLogin() else { throw BilibiliAPIError.notLoggedIn }
        let result = try await request("/x/v3/fav/folder/collected/list", query: [
            ("up_mid", "\(profile.accountID)"), ("pn", "\(max(1, page))"),
            ("ps", "20"), ("platform", "web"),
        ])
        guard let data = result["data"] as? [String: Any],
              let rawHasMore = Self.int64(data["has_more"]) else {
            throw BilibiliAPIError.invalidResponse
        }
        let hasMore = rawHasMore != 0
        let rows = data["list"] as? [[String: Any]] ?? []
        let seasons = rows.compactMap { row -> BilibiliSubscribedSeason? in
            guard Self.int64(row["type"]) == 21,
                  let id = Self.int64(row["id"]), id > 0 else { return nil }
            let upper = row["upper"] as? [String: Any]
            guard let uploaderID = Self.int64(upper?["mid"] ?? row["mid"]), uploaderID > 0 else {
                return nil
            }
            return BilibiliSubscribedSeason(
                id: id,
                uploaderID: uploaderID,
                title: Self.string(row["title"]),
                uploader: Self.string(upper?["name"]),
                coverURL: Self.webURL(row["cover"]),
                count: Int(Self.int64(row["media_count"]) ?? 0)
            )
        }
        return (seasons, hasMore)
    }

    func seasonVideos(uploaderID: Int64, seasonID: Int64, page: Int = 1) async throws -> (videos: [BilibiliVideo], hasMore: Bool) {
        let pageNumber = max(1, page)
        let pageSize = 20
        let result = try await request("/x/polymer/web-space/seasons_archives_list", query: [
            ("mid", "\(uploaderID)"), ("season_id", "\(seasonID)"),
            ("page_num", "\(pageNumber)"), ("page_size", "\(pageSize)"),
            ("sort_reverse", "false"),
        ])
        guard let data = result["data"] as? [String: Any],
              let archives = data["archives"] as? [[String: Any]],
              let total = Self.int64((data["page"] as? [String: Any])?["total"]) else {
            throw BilibiliAPIError.invalidResponse
        }
        let videos = archives.compactMap { archive -> BilibiliVideo? in
            var item = archive
            item["pic"] = archive["cover"] ?? archive["pic"]
            item["description"] = archive["description"] ?? archive["desc"]
            item["author"] = archive["author"] ?? archive["name"]
            return Self.videoFromSearch(item)
        }
        return (videos, Int64(pageNumber) * Int64(pageSize) < total)
    }

    func defaultFavoriteFolder() async throws -> BilibiliFavoriteFolder {
        let folders = try await favoriteFolders()
        guard let first = folders.first else {
            throw BilibiliAPIError.api(-1, "账号尚无可用收藏夹，请先创建收藏夹")
        }
        let accountID = try await verifiedLogin()?.accountID
        if let accountID, let defaultFolder = folders.first(where: { $0.id == accountID }) {
            return defaultFolder
        }
        return first
    }

    func createFavoriteFolder(title: String) async throws -> BilibiliFavoriteFolder {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 20 else {
            throw BilibiliAPIError.api(-1, "收藏夹名称须为 1 到 20 个字符")
        }
        let result = try await postForm("/x/v3/fav/folder/add", fields: [
            ("title", trimmed), ("intro", ""), ("privacy", "1"),
            ("cover", ""), ("csrf", try csrfToken()),
        ])
        guard let data = result["data"] as? [String: Any],
              let id = Self.int64(data["id"]), id > 0 else {
            throw BilibiliAPIError.invalidResponse
        }
        return BilibiliFavoriteFolder(id: id, title: trimmed, count: 0)
    }

    func favoriteVideos(folderID: Int64, page: Int = 1) async throws -> (videos: [BilibiliVideo], hasMore: Bool) {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        let result = try await request("/x/v3/fav/resource/list", query: [
            ("media_id", "\(folderID)"), ("pn", "\(max(1, page))"), ("ps", "20"),
            ("order", "mtime"), ("type", "0"),
        ])
        guard let data = result["data"] as? [String: Any],
              data["medias"] != nil,
              let rawHasMore = Self.int64(data["has_more"]) else {
            throw BilibiliAPIError.invalidResponse
        }
        let hasMore = rawHasMore != 0
        let medias = data["medias"] as? [[String: Any]] ?? []
        let videos = medias.compactMap { media -> BilibiliVideo? in
            guard let bvid = media["bvid"] as? String, Self.validBVID(bvid),
                  let aid = Self.int64(media["id"]) else { return nil }
            let duration = TimeInterval(Self.int64(media["duration"]) ?? 0)
            let cid = Self.int64(media["cid"]).flatMap { $0 > 0 ? $0 : nil }
            let parts = cid.map { [BilibiliVideo.Part(cid: $0, page: 1, title: "", duration: duration)] } ?? []
            return BilibiliVideo(bvid: bvid, aid: aid, title: Self.string(media["title"]),
                                 description: Self.string(media["intro"]),
                                 uploader: Self.string((media["upper"] as? [String: Any])?["name"]),
                                 uploaderID: Self.int64((media["upper"] as? [String: Any])?["mid"]) ?? 0,
                                 coverURL: Self.webURL(media["cover"]), duration: duration,
                                 playCount: Self.int64(media["play"]) ?? 0, parts: parts)
        }
        return (videos, hasMore)
    }

    func isFavorited(aid: Int64, folderID: Int64) async throws -> Bool {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        let result = try await request("/x/v3/fav/resource/has", query: [
            ("rid", "\(aid)"), ("type", "2"),
        ])
        guard let data = result["data"] else { throw BilibiliAPIError.invalidResponse }
        return try Self.favoriteState(from: data, folderID: folderID)
    }

    func setFavorite(folderID: Int64, aid: Int64, add: Bool) async throws {
        let csrf = try csrfToken()
        _ = try await postForm("/x/v3/fav/resource/deal", fields: [
            ("rid", "\(aid)"), ("type", "2"),
            (add ? "add_media_ids" : "del_media_ids", "\(folderID)"),
            ("csrf", csrf),
        ])
    }

    func audioURL(bvid: String, cid: Int64, duration: TimeInterval) async throws -> URL {
        let result = try await request("/x/player/playurl", query: [
            ("bvid", bvid), ("cid", "\(cid)"), ("qn", "80"), ("fnver", "0"),
            ("fnval", "1040"), ("fourk", "0"),
        ])
        guard let data = result["data"] as? [String: Any] else { throw BilibiliAPIError.invalidResponse }
        if Self.int64(data["is_preview"]) == 1 { throw BilibiliAPIError.previewOnly }

        let dash = data["dash"] as? [String: Any]
        var audio = dash?["audio"] as? [[String: Any]] ?? []
        if let flacAudio = (dash?["flac"] as? [String: Any])?["audio"] as? [String: Any] {
            audio.append(flacAudio)
        }
        let compatibleAudio = audio
            .filter { Self.string($0["codecs"]).lowercased().hasPrefix("mp4a") }
            .sorted(by: {
                (Self.int64($0["bandwidth"]) ?? 0) > (Self.int64($1["bandwidth"]) ?? 0)
            })
        for item in compatibleAudio {
            let backups = (item["backupUrl"] as? [String] ?? []) + (item["backup_url"] as? [String] ?? [])
            let urls = [(item["baseUrl"] as? String), (item["base_url"] as? String)]
                .compactMap { $0 } + backups
            for text in urls {
                guard let stream = URL(string: text), stream.scheme?.lowercased() == "https",
                      stream.user == nil, stream.password == nil else { continue }
                return stream
            }
        }

        let segments = data["durl"] as? [[String: Any]] ?? []
        if segments.count == 1, let segment = segments.first,
           let length = Self.int64(segment["length"]),
           let totalLength = Self.int64(data["timelength"]),
           let expectedLength = Int64(exactly: (duration * 1000).rounded()),
           length > 0, totalLength > 0, expectedLength > 0 {
            if length < totalLength || (length < expectedLength && expectedLength - length > 999) {
                throw BilibiliAPIError.previewOnly
            }
            if ["mp4", "hdmp4"].contains(data["format"] as? String ?? ""),
               (Self.int64(segment["order"]) ?? 1) == 1,
               (Self.int64(segment["size"]) ?? 0) > 0,
               (length >= expectedLength ? length - expectedLength : expectedLength - length) < 1000,
               let text = segment["url"] as? String, let stream = URL(string: text),
               stream.scheme?.lowercased() == "https" {
                return stream
            }
        }
        throw BilibiliAPIError.noAudio
    }

    func comments(aid: Int64, page: Int = 1) async throws -> BilibiliCommentPage {
        let requestedPage = max(1, page)
        let result = try await request("/x/v2/reply", query: [
            ("type", "1"), ("oid", "\(aid)"), ("pn", "\(requestedPage)"), ("sort", "2"),
        ])
        guard let data = result["data"] as? [String: Any] else {
            throw BilibiliAPIError.invalidResponse
        }
        var candidates = requestedPage == 1 ? (data["top_replies"] as? [[String: Any]] ?? []) : []
        if requestedPage == 1, let upperTop = (data["upper"] as? [String: Any])?["top"] as? [String: Any] {
            candidates.append(upperTop)
        }
        candidates.append(contentsOf: data["replies"] as? [[String: Any]] ?? [])
        var seen = Set<Int64>()
        let items = candidates.compactMap(Self.commentFromReply).filter { seen.insert($0.id).inserted }
        let pageInfo = data["page"] as? [String: Any] ?? [:]
        let pageNumber = max(Int(Self.int64(pageInfo["num"]) ?? Int64(requestedPage)), requestedPage)
        let pageSize = max(Self.int64(pageInfo["size"]) ?? 20, 20)
        let count = Self.int64(pageInfo["count"]) ?? 0
        let total = max(count, Self.int64(pageInfo["acount"]) ?? 0)
        return BilibiliCommentPage(
            items: items,
            nextPage: pageNumber + 1,
            isEnd: Int64(pageNumber) * pageSize >= count,
            total: total
        )
    }

    func commentReplies(aid: Int64, rootID: Int64, page: Int = 1) async throws -> BilibiliCommentPage {
        let requestedPage = max(1, page)
        let result = try await request("/x/v2/reply/reply", query: [
            ("type", "1"), ("oid", "\(aid)"), ("root", "\(rootID)"),
            ("pn", "\(requestedPage)"), ("ps", "20"),
        ])
        guard let data = result["data"] as? [String: Any] else {
            throw BilibiliAPIError.invalidResponse
        }
        let items = (data["replies"] as? [[String: Any]] ?? []).compactMap(Self.commentFromReply)
        let pageInfo = data["page"] as? [String: Any] ?? [:]
        let pageNumber = max(Int(Self.int64(pageInfo["num"]) ?? Int64(requestedPage)), requestedPage)
        let pageSize = Self.int64(pageInfo["size"]) ?? 20
        let total = Self.int64(pageInfo["count"]) ?? 0
        let isEnd = pageSize > 0 && (total > 0 || items.isEmpty)
            ? Int64(pageNumber) * pageSize >= total
            : items.count < 20
        return BilibiliCommentPage(items: items, nextPage: pageNumber + 1, isEnd: isEnd, total: total)
    }

    func likeComment(aid: Int64, replyID: Int64, liked: Bool) async throws {
        let csrf = try csrfToken()
        _ = try await postForm("/x/v2/reply/action", fields: [
            ("type", "1"), ("oid", "\(aid)"), ("rpid", "\(replyID)"),
            ("action", liked ? "1" : "0"), ("csrf", csrf),
        ])
    }

    func sendComment(aid: Int64, message: String, root: Int64? = nil, parent: Int64? = nil) async throws {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1000 else {
            throw BilibiliAPIError.api(-1, "评论须为 1 到 1000 个字符")
        }
        let csrf = try csrfToken()
        var fields: [(String, String)] = [
            ("type", "1"), ("oid", "\(aid)"), ("message", trimmed),
            ("plat", "1"), ("csrf", csrf),
        ]
        if let root { fields.append(("root", "\(root)")) }
        if let parent { fields.append(("parent", "\(parent)")) }
        _ = try await postForm("/x/v2/reply/add", fields: fields)
    }

    func chaptersAndSubtitles(bvid: String, cid: Int64) async throws -> (chapters: [BilibiliChapter], subtitles: [(String, String)]) {
        try await ensureSearchSession()
        let salt = try await wbiSalt(requireLogin: false)
        let query = Self.signedQuery(["bvid": bvid, "cid": "\(cid)"], salt: salt)
        guard let url = URL(string: "\(Self.apiOrigin)/x/player/wbi/v2?\(query)") else {
            throw BilibiliAPIError.invalidResponse
        }
        let result = try await request(url: url)
        guard let data = result["data"] as? [String: Any] else { throw BilibiliAPIError.invalidResponse }
        let chapterRows = (data["view_points"] as? [[String: Any]])
            ?? (data["chapter"] as? [[String: Any]] ?? [])
        let chapters = chapterRows.compactMap { item -> BilibiliChapter? in
            let rawStart = item["from"] ?? item["start_time"]
            guard let rawStart, let time = Double(String(describing: rawStart)) else { return nil }
            let title = Self.string(item["content"] ?? item["title"])
            guard !title.isEmpty else { return nil }
            return BilibiliChapter(start: time, title: title)
        }
        let subtitles = ((data["subtitle"] as? [String: Any])?["subtitles"] as? [[String: Any]] ?? []).compactMap { item -> (String, String)? in
            guard let language = item["lan_doc"] as? String,
                  let text = (item["subtitle_url"] as? String) ?? (item["subtitleUrl"] as? String),
                  !text.isEmpty else { return nil }
            return (language, text.hasPrefix("//") ? "https:" + text : text)
        }
        return (chapters, subtitles)
    }

    func subtitleLines(url: String) async throws -> [BilibiliSubtitleLine] {
        guard let address = URL(string: url), address.scheme?.lowercased() == "https",
              address.user == nil, address.password == nil, address.port == nil,
              let host = address.host?.lowercased(),
              host == "hdslb.com" || host.hasSuffix(".hdslb.com")
                || host == "bilibili.com" || host.hasSuffix(".bilibili.com") else {
            throw BilibiliAPIError.invalidResponse
        }
        var request = URLRequest(url: address)
        Self.setHeaders(&request)
        let data = try await decode(request)
        guard let body = data["body"] as? [[String: Any]] else { throw BilibiliAPIError.invalidResponse }
        return body.compactMap { line in
            guard let start = line["from"] as? Double, let end = line["to"] as? Double,
                  let text = line["content"] as? String else { return nil }
            return BilibiliSubtitleLine(start: start, end: end, text: text)
        }
    }

    func danmaku(cid: Int64) async throws -> [BilibiliDanmaku] {
        guard var components = URLComponents(string: Self.apiOrigin + "/x/v1/dm/list.so") else {
            throw BilibiliAPIError.invalidResponse
        }
        components.queryItems = [URLQueryItem(name: "oid", value: "\(cid)")]
        guard let url = components.url else { throw BilibiliAPIError.invalidResponse }
        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        Self.setHeaders(&request)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BilibiliAPIError.invalidResponse
        }
        let parser = DanmakuXMLParser()
        let xmlParser = XMLParser(data: data)
        xmlParser.delegate = parser
        guard xmlParser.parse() else { throw BilibiliAPIError.invalidResponse }
        return parser.messages
    }

    private func csrfToken() throws -> String {
        guard isLoggedIn,
              let token = cookie.split(separator: ";")
                .map({ $0.trimmingCharacters(in: .whitespaces) })
                .first(where: { $0.hasPrefix("bili_jct=") })?
                .split(separator: "=", maxSplits: 1).last.map(String.init),
              !token.isEmpty else { throw BilibiliAPIError.notLoggedIn }
        return token
    }

    private func postForm(_ path: String, fields: [(String, String)]) async throws -> [String: Any] {
        guard let url = URL(string: Self.apiOrigin + path) else { throw BilibiliAPIError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Self.form(fields).data(using: .utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let cookieHeader = requestCookieHeader() {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        Self.setHeaders(&request)
        return try await decode(request)
    }

    private func resolveVideoReference(in input: String) async throws -> (bvid: String, page: Int)? {
        if let parsed = Self.videoReference(in: input) { return parsed }
        guard let address = URL(string: input.hasPrefix("http") ? input : "https://" + input),
              address.host?.lowercased() == "b23.tv", address.port == nil,
              address.user == nil, address.password == nil, ["https", "http"].contains(address.scheme?.lowercased() ?? ""),
              address.path != "/" else { return nil }
        var request = URLRequest(url: address)
        request.httpMethod = "GET"
        request.timeoutInterval = 10
        let (_, response) = try await session.data(for: request)
        guard let finalURL = response.url, finalURL.port == nil,
              ["www.bilibili.com", "m.bilibili.com", "bilibili.com"].contains(finalURL.host?.lowercased() ?? ""),
              let parsed = Self.videoReference(in: finalURL.absoluteString) else {
            throw BilibiliAPIError.invalidVideo
        }
        return parsed
    }

    func playerHeaders() -> [String: String] {
        var headers = ["User-Agent": Self.userAgent, "Referer": "https://www.bilibili.com/"]
        if let cookieHeader = requestCookieHeader() { headers["Cookie"] = cookieHeader }
        return headers
    }

    static func videoReference(in input: String) -> (bvid: String, page: Int)? {
        let value: String
        if validBVID(input) {
            value = input
        } else {
            guard let address = URLComponents(string: input.hasPrefix("http") ? input : "https://" + input),
                  ["www.bilibili.com", "m.bilibili.com", "bilibili.com"].contains(address.host?.lowercased() ?? ""),
                  ["https", "http"].contains(address.scheme?.lowercased() ?? ""),
                  address.user == nil, address.password == nil, address.port == nil else {
                return nil
            }
            let path = address.path.split(separator: "/")
            guard path.count >= 2, path[0] == "video", validBVID(String(path[1])) else { return nil }
            value = String(path[1])
        }
        var page = 1
        if let components = URLComponents(string: input),
           let pageValue = components.queryItems?.first(where: { $0.name == "p" })?.value,
           let number = Int(pageValue), number > 0 { page = number }
        return (value.hasPrefix("BV") ? value : "BV" + String(value.dropFirst(2)), page)
    }

    static func validBVID(_ value: String) -> Bool {
        (10...16).contains(value.count) && value.hasPrefix("BV")
            && value.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
    }

    private func request(_ path: String, query: [(String, String)] = [], allowUnauthenticated: Bool = false,
                         allowQRStatus: Bool = false, referer: String? = nil) async throws -> [String: Any] {
        guard var components = URLComponents(string: Self.apiOrigin + path) else { throw BilibiliAPIError.invalidResponse }
        components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components.url else { throw BilibiliAPIError.invalidResponse }
        return try await request(url: url, allowUnauthenticated: allowUnauthenticated,
                                 allowQRStatus: allowQRStatus, referer: referer)
    }

    private func request(url: URL, allowUnauthenticated: Bool = false, allowQRStatus: Bool = false,
                         referer: String? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        Self.setHeaders(&request)
        if let referer { request.setValue(referer, forHTTPHeaderField: "Referer") }
        if let cookieHeader = requestCookieHeader() {
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
        return try await perform(request, allowUnauthenticated: allowUnauthenticated, allowQRStatus: allowQRStatus)
    }

    private func passportRequest(_ path: String, query: [(String, String)] = [],
                                 allowQRStatus: Bool = false) async throws -> [String: Any] {
        guard var components = URLComponents(string: Self.passportOrigin + path) else {
            throw BilibiliAPIError.invalidResponse
        }
        components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components.url else { throw BilibiliAPIError.invalidResponse }
        var request = URLRequest(url: url)
        Self.setHeaders(&request)
        if !passportCookie.isEmpty { request.setValue(passportCookie, forHTTPHeaderField: "Cookie") }
        let result = try await perform(request, allowQRStatus: allowQRStatus)
        let received = (result["_set_cookie"] as? [String] ?? []).compactMap {
            $0.split(separator: ";", maxSplits: 1).first.map(String.init)
        }
        if !received.isEmpty {
            passportCookie = Self.mergeCookies(passportCookie, received.joined(separator: "; "))
        }
        return result
    }

    private func perform(_ request: URLRequest, allowUnauthenticated: Bool = false,
                         allowQRStatus: Bool = false) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BilibiliAPIError.invalidResponse }
        let isPassportResponse = request.url?.host == "passport.bilibili.com"
        guard (200..<300).contains(http.statusCode) else {
            if isPassportResponse {
                throw BilibiliAPIError.invalidLoginResponse(http.statusCode)
            }
            throw BilibiliAPIError.invalidResponse
        }
        guard var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let code = Self.int64(json["code"]) else {
            if isPassportResponse {
                throw BilibiliAPIError.invalidLoginResponse(http.statusCode)
            }
            throw BilibiliAPIError.invalidResponse
        }
        let cookies = Self.setCookieHeaders(from: http)
        if !cookies.isEmpty { json["_set_cookie"] = cookies }
        if allowQRStatus, code != 0, [86090, 86101, 86038].contains(code) { return json }
        if code != 0 && !(allowUnauthenticated && code == -101) {
            throw BilibiliAPIError.api(Int(code), json["message"] as? String ?? "请求被拒绝")
        }
        return json
    }

    private func ensureSearchSession() async throws {
        if let searchSessionCreatedAt, Date().timeIntervalSince(searchSessionCreatedAt) < 600 {
            return
        }
        guard let url = URL(string: "https://www.bilibili.com/") else {
            throw BilibiliAPIError.invalidResponse
        }
        var request = URLRequest(url: url)
        Self.setHeaders(&request)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw BilibiliAPIError.invalidResponse
        }
        let values = Self.setCookieHeaders(from: http).compactMap {
            $0.split(separator: ";", maxSplits: 1).first.map(String.init)
        }.filter { value in
            guard let name = value.split(separator: "=", maxSplits: 1).first else { return false }
            return ["buvid3", "buvid4", "buvid_fp", "buvid_fp_plain", "b_nut"]
                .contains(String(name))
        }
        if !values.isEmpty { searchVisitorCookie = Self.mergeCookies(searchVisitorCookie, values.joined(separator: "; ")) }
        searchSessionCreatedAt = Date()
    }

    private func requestCookieHeader() -> String? {
        let merged = Self.mergeCookies(searchVisitorCookie, cookie)
        return merged.isEmpty ? nil : merged
    }

    private func wbiSalt(requireLogin: Bool) async throws -> String {
        if let cached = wbiSaltCache, Date().timeIntervalSince(cached.fetchedAt) < 600 {
            if requireLogin {
                guard try await verifiedLogin() != nil else {
                    throw BilibiliAPIError.notLoggedIn
                }
            }
            return cached.salt
        }
        let nav = try await request("/x/web-interface/nav", allowUnauthenticated: true)
        guard let data = nav["data"] as? [String: Any],
              !requireLogin || data["isLogin"] as? Bool == true,
              let images = data["wbi_img"] as? [String: Any] else {
            throw requireLogin ? BilibiliAPIError.notLoggedIn : BilibiliAPIError.invalidResponse
        }
        let keys = ["img_url", "sub_url"].compactMap { images[$0] as? String }.map { text in
            URL(string: text)?.lastPathComponent.split(separator: ".").first.map(String.init) ?? ""
        }.joined()
        guard keys.utf8.count == 64 else { throw BilibiliAPIError.invalidResponse }
        let mixin: [Int] = [
            46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
            27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
            37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
            22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52,
        ]
        let bytes = Array(keys.utf8)
        let salt = String(decoding: mixin.prefix(32).map { bytes[$0] }, as: UTF8.self)
        wbiSaltCache = (salt, Date())
        return salt
    }

    private static func signedQuery(_ values: [String: String], salt: String) -> String {
        var fields = values
        fields["wts"] = "\(Int(Date().timeIntervalSince1970))"
        let query = fields.keys.sorted().map { "\($0)=\(rfc3986(fields[$0] ?? ""))" }
            .joined(separator: "&")
        let digest = Insecure.MD5.hash(data: Data((query + salt).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return query + "&w_rid=" + digest
    }

    private static func mergeCookies(_ first: String, _ second: String) -> String {
        var values: [String: String] = [:]
        for pair in (first + ";" + second).split(separator: ";") {
            guard let separator = pair.firstIndex(of: "=") else { continue }
            let name = String(pair[..<separator]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(pair[pair.index(after: separator)...])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { values[name] = value }
        }
        return values.keys.sorted().compactMap { key in values[key].map { "\(key)=\($0)" } }
            .joined(separator: "; ")
    }

    private func decode(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BilibiliAPIError.invalidResponse
        }
        if let code = json["code"] as? Int, code != 0 {
            throw BilibiliAPIError.api(code, json["message"] as? String ?? "请求被拒绝")
        }
        return json
    }

    private static func rfc3986(_ value: String) -> String {
        value.utf8.map { byte in
            if (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
                || [45, 46, 95, 126].contains(Int(byte)) { return String(decoding: [byte], as: UTF8.self) }
            return String(format: "%%%02X", byte)
        }.joined()
    }

    private static func form(_ fields: [(String, String)]) -> String {
        fields.map { "\(rfc3986($0.0))=\(rfc3986($0.1))" }.joined(separator: "&")
    }

    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148"

    private static func setHeaders(_ request: inout URLRequest) {
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
        request.setValue("zh-CN,zh;q=0.9,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
    }

    private static func splitSetCookieHeader(_ header: String) -> [String] {
        guard let separator = try? NSRegularExpression(pattern: #",\s*(?=[^;,]+=)"#) else {
            return [header]
        }
        let range = NSRange(header.startIndex..<header.endIndex, in: header)
        var result: [String] = []
        var start = header.startIndex
        for match in separator.matches(in: header, range: range) {
            guard let split = Range(match.range, in: header) else { continue }
            result.append(String(header[start..<split.lowerBound]))
            start = split.upperBound
        }
        result.append(String(header[start...]))
        return result
    }

    private static func setCookieHeaders(from response: HTTPURLResponse) -> [String] {
        var cookies: [String] = []
        for (key, value) in response.allHeaderFields {
            guard String(describing: key).caseInsensitiveCompare("Set-Cookie") == .orderedSame else {
                continue
            }
            if let values = value as? [String] {
                cookies.append(contentsOf: values.flatMap(splitSetCookieHeader))
                continue
            }
            if let values = value as? [Any] {
                cookies.append(contentsOf: values.compactMap { $0 as? String }.flatMap(splitSetCookieHeader))
                continue
            }
            if let value = value as? String {
                cookies.append(contentsOf: splitSetCookieHeader(value))
            }
        }
        return cookies
    }

    private static func commentFromReply(_ reply: [String: Any]) -> BilibiliComment? {
        guard let id = int64(reply["rpid"]),
              let member = reply["member"] as? [String: Any],
              let content = reply["content"] as? [String: Any] else { return nil }
        let parentID = int64(reply["parent"]) ?? 0
        let rawRootID = int64(reply["root"]) ?? 0
        let children = (reply["replies"] as? [[String: Any]] ?? []).compactMap(commentFromReply)
        return BilibiliComment(
            id: id,
            rootID: rawRootID == 0 ? id : rawRootID,
            parentID: parentID,
            author: string(member["uname"]),
            message: string(content["message"]),
            likes: Int(int64(reply["like"]) ?? 0),
            isLiked: (int64(reply["action"]) ?? int64(reply["up_action"]) ?? 0) > 0,
            replyCount: Int(int64(reply["rcount"]) ?? 0),
            replies: children
        )
    }

    private static func videoFromSearch(_ item: [String: Any]) -> BilibiliVideo? {
        guard let bvid = item["bvid"] as? String, validBVID(bvid) else { return nil }
        let owner = item["owner"] as? [String: Any]
        let stats = item["stat"] as? [String: Any]
        let duration = parseDuration(item["duration"])
        let cid = int64(item["cid"]).flatMap { $0 > 0 ? $0 : nil }
        let parts = cid.map { [BilibiliVideo.Part(cid: $0, page: 1, title: "", duration: duration)] } ?? []
        return BilibiliVideo(bvid: bvid, aid: int64(item["aid"]) ?? 0,
                             title: string(item["title"]).replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression),
                             description: string(item["description"]),
                             uploader: string(item["author"] ?? owner?["name"]),
                             uploaderID: int64(item["mid"] ?? owner?["mid"]) ?? 0,
                             coverURL: webURL(item["pic"]),
                             duration: duration, playCount: int64(item["play"] ?? stats?["view"]) ?? 0,
                             parts: parts)
    }

    private static func videoFromDynamic(_ item: [String: Any], author: [String: Any]?) -> BilibiliVideo? {
        guard let bvid = item["bvid"] as? String, validBVID(bvid) else { return nil }
        let duration = parseDuration(item["duration"])
        let cid = int64(item["cid"]).flatMap { $0 > 0 ? $0 : nil }
        let parts = cid.map { [BilibiliVideo.Part(cid: $0, page: 1, title: "", duration: duration)] } ?? []
        return BilibiliVideo(bvid: bvid, aid: int64(item["aid"]) ?? 0, title: string(item["title"]),
                             description: string(item["desc"]), uploader: string(author?["name"]),
                             uploaderID: int64(author?["mid"]) ?? 0, coverURL: webURL(item["cover"]),
                             duration: duration, playCount: 0, parts: parts)
    }

    private static func partFromPage(_ item: [String: Any]) -> BilibiliVideo.Part? {
        guard let cid = int64(item["cid"]) else { return nil }
        return BilibiliVideo.Part(cid: cid, page: Int(int64(item["page"]) ?? 1),
                                  title: string(item["part"]), duration: TimeInterval(int64(item["duration"]) ?? 0))
    }

    private static func partFromEpisode(_ item: [String: Any]) -> BilibiliVideo.Part? {
        guard let cid = int64(item["cid"]) else { return nil }
        return BilibiliVideo.Part(cid: cid, page: Int(int64(item["page"]) ?? 1),
                                  title: string(item["title"]), duration: TimeInterval(int64(item["duration"]) ?? 0),
                                  videoBVID: item["bvid"] as? String)
    }

    private static func string(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        return String(describing: value)
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) }
        return nil
    }

    static func favoriteState(from data: Any, folderID: Int64) throws -> Bool {
        if let object = data as? [String: Any] {
            if let value = object["\(folderID)"] {
                if let state = int64(value) { return state > 0 }
                if let nested = value as? [String: Any] {
                    return try favoriteStateValue(in: nested)
                }
                throw BilibiliAPIError.invalidResponse
            }

            if let id = int64(object["id"] ?? object["fid"] ?? object["folder_id"]
                ?? object["folderId"] ?? object["media_id"] ?? object["mediaId"]),
               id == folderID {
                return try favoriteStateValue(in: object)
            }

            if ["fav_state", "favState", "state", "favoured", "favorited",
                "is_fav", "is_favorite", "isFavorited"].contains(where: { object[$0] != nil }) {
                return try favoriteStateValue(in: object)
            }

            for key in ["list", "medias"] {
                guard let rawList = object[key] else { continue }
                if rawList is NSNull { return false }
                guard let list = rawList as? [[String: Any]] else {
                    throw BilibiliAPIError.invalidResponse
                }
                for item in list {
                    if let state = try favoriteState(in: item, folderID: folderID) {
                        return state
                    }
                }
                return false
            }

            if object.isEmpty || object.keys.allSatisfy({ Int64($0) != nil }) {
                return false
            }
        } else if let list = data as? [[String: Any]] {
            for item in list {
                if let state = try favoriteState(in: item, folderID: folderID) {
                    return state
                }
            }
            return false
        } else if let state = int64(data) {
            return state > 0
        }
        throw BilibiliAPIError.invalidResponse
    }

    private static func favoriteState(in item: [String: Any], folderID: Int64) throws -> Bool? {
        guard int64(item["id"] ?? item["fid"] ?? item["folder_id"] ?? item["folderId"]
            ?? item["media_id"] ?? item["mediaId"]) == folderID else {
            return nil
        }
        return try favoriteStateValue(in: item)
    }

    private static func favoriteStateValue(in object: [String: Any]) throws -> Bool {
        for key in ["fav_state", "favState", "state", "favoured", "favorited",
                    "is_fav", "is_favorite", "isFavorited"] {
            guard let value = object[key] else { continue }
            guard let state = int64(value) else { throw BilibiliAPIError.invalidResponse }
            return state > 0
        }
        throw BilibiliAPIError.invalidResponse
    }

    private static func webURL(_ value: Any?) -> URL? {
        let text = string(value)
        guard !text.isEmpty else { return nil }
        return URL(string: text.hasPrefix("//") ? "https:" + text : text)
    }

    private static func parseDuration(_ value: Any?) -> TimeInterval {
        if let seconds = int64(value) { return TimeInterval(seconds) }
        let components = string(value).split(separator: ":").compactMap { Double($0) }
        return components.reversed().enumerated().reduce(0) { $0 + $1.element * pow(60, Double($1.offset)) }
    }
}

private final class DanmakuXMLParser: NSObject, XMLParserDelegate {
    private(set) var messages: [BilibiliDanmaku] = []
    private var currentParameters: [String] = []
    private var currentText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "d" {
            currentParameters = (attributeDict["p"] ?? "").split(separator: ",").map(String.init)
            currentText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if !currentParameters.isEmpty { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        guard elementName == "d" else { return }
        guard currentParameters.count >= 4,
              let time = Double(currentParameters[0]),
              let mode = Int(currentParameters[1]),
              let color = UInt32(currentParameters[3]),
              !currentText.isEmpty else {
            currentParameters = []
            return
        }
        messages.append(BilibiliDanmaku(id: messages.count, time: time, mode: mode,
                                        color: color, text: currentText))
        currentParameters = []
    }
}
#endif
