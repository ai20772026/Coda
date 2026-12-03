#if os(iOS)
import AVFoundation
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

struct BilibiliComment: Identifiable, Hashable {
    let id: Int64
    let author: String
    let message: String
    let likes: Int
    let isLiked: Bool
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
    private let session: URLSession
    private(set) var cookie: String
    private var verifiedLoginCache: (cookie: String, accountID: Int64, nickname: String, verifiedAt: Date)?

    private init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.timeoutIntervalForRequest = 20
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
        cookie = (ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String])?["cookie"] ?? ""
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
            guard ProviderCredentialDefaults.shared.set(["cookie": importedCookie], forKey: Self.credentialKey) else {
                throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
            }
            verifiedLoginCache = (importedCookie, expectedAccountID, nickname, Date())
        } catch {
            cookie = previousCookie
            throw error
        }
    }

    func qrCode() async throws -> BilibiliQR {
        let result = try await passportRequest("/x/passport-login/web/qrcode/generate")
        guard let data = result["data"] as? [String: Any],
              let text = data["url"] as? String, let url = URL(string: text),
              url.scheme?.lowercased() == "https",
              ["account.bilibili.com", "passport.bilibili.com"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil,
              let key = data["qrcode_key"] as? String, !key.isEmpty else {
            throw BilibiliAPIError.invalidLoginResponse(200)
        }
        return BilibiliQR(key: key, url: url)
    }

    func pollQR(_ key: String) async throws -> BilibiliQRStatus {
        let result = try await passportRequest("/x/passport-login/web/qrcode/poll",
                                               query: [("qrcode_key", key)], allowQRStatus: true)
        guard let code = Self.int64(result["code"]) else {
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
                guard ProviderCredentialDefaults.shared.set(["cookie": value], forKey: Self.credentialKey) else {
                    throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
                }
                verifiedLoginCache = (value, accountID, nickname, Date())
            } catch {
                cookie = previousCookie
                throw error
            }
            return .confirmed
        case 86090: return .scanned
        case 86101: return .waiting
        case 86038: return .expired
        default:
            throw BilibiliAPIError.api(Int(code), result["message"] as? String ?? "二维码登录失败")
        }
    }

    func logout() throws {
        ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
        if let error = ProviderCredentialDefaults.shared.lastError {
            throw MusicProviderError.storage(error)
        }
        cookie = ""
        verifiedLoginCache = nil
    }

    func search(_ text: String, page: Int = 1, pageSize: Int = 20) async throws -> [BilibiliVideo] {
        if let parsed = try await resolveVideoReference(in: text) {
            var video = try await video(bvid: parsed.bvid)
            video.requestedPage = parsed.page
            return [video]
        }
        let result = try await request("/x/web-interface/search/type", query: [
            ("search_type", "video"), ("keyword", text), ("page", "\(max(1, page))"),
            ("page_size", "\(min(50, max(1, pageSize)))"),
        ])
        guard let data = result["data"] as? [String: Any],
              let items = data["result"] as? [[String: Any]] else { throw BilibiliAPIError.invalidResponse }
        return items.compactMap(Self.videoFromSearch)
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

    func recommendedVideos() async throws -> [BilibiliVideo] {
        let result = try await request("/x/web-interface/index/top/rcmd", query: [("ps", "20")])
        guard let items = (result["data"] as? [String: Any])?["item"] as? [[String: Any]] else {
            throw BilibiliAPIError.invalidResponse
        }
        return items.compactMap(Self.videoFromSearch)
    }

    func dynamicVideos() async throws -> [BilibiliVideo] {
        let result = try await request("/x/polymer/web-dynamic/v1/feed/all", query: [("type", "all"), ("page", "1")])
        guard let items = (result["data"] as? [String: Any])?["items"] as? [[String: Any]] else {
            throw BilibiliAPIError.invalidResponse
        }
        return items.compactMap { item in
            guard let modules = item["modules"] as? [String: Any],
                  let dynamic = modules["module_dynamic"] as? [String: Any],
                  let archive = (dynamic["major"] as? [String: Any])?["archive"] as? [String: Any] else { return nil }
            return Self.videoFromDynamic(archive, author: modules["module_author"] as? [String: Any])
        }
    }

    func favoriteFolders() async throws -> [BilibiliFavoriteFolder] {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        guard let profile = try await verifiedLogin() else {
            throw BilibiliAPIError.invalidResponse
        }
        let result = try await request("/x/v3/fav/folder/created/list-all",
                                       query: [("up_mid", "\(profile.accountID)")])
        guard let folders = (result["data"] as? [String: Any])?["list"] as? [[String: Any]] else {
            throw BilibiliAPIError.invalidResponse
        }
        return folders.compactMap { folder in
            guard let id = Self.int64(folder["id"]) else { return nil }
            return BilibiliFavoriteFolder(id: id, title: Self.string(folder["title"]),
                                          count: Int(Self.int64(folder["media_count"]) ?? 0))
        }
    }

    func defaultFavoriteFolder() async throws -> BilibiliFavoriteFolder {
        let folders = try await favoriteFolders()
        guard let first = folders.first else { throw BilibiliAPIError.invalidResponse }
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
            ("title", trimmed), ("intro", ""), ("privacy", "0"),
            ("cover", ""), ("csrf", try csrfToken()),
        ])
        guard let data = result["data"] as? [String: Any],
              let id = Self.int64(data["id"]), id > 0 else {
            throw BilibiliAPIError.invalidResponse
        }
        return BilibiliFavoriteFolder(id: id, title: trimmed, count: 0)
    }

    func favoriteVideos(folderID: Int64, page: Int = 1) async throws -> [BilibiliVideo] {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        let result = try await request("/x/v3/fav/resource/list", query: [
            ("media_id", "\(folderID)"), ("pn", "\(max(1, page))"), ("ps", "20"),
            ("order", "mtime"), ("type", "0"),
        ])
        guard let medias = (result["data"] as? [String: Any])?["medias"] as? [[String: Any]] else {
            throw BilibiliAPIError.invalidResponse
        }
        return medias.compactMap { media in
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
    }

    func isFavorited(aid: Int64, folderID: Int64) async throws -> Bool {
        guard isLoggedIn else { throw BilibiliAPIError.notLoggedIn }
        let result = try await request("/x/v3/fav/resource/has", query: [
            ("rid", "\(aid)"), ("type", "2"),
        ])
        let data = result["data"]
        let folders: [[String: Any]]?
        if let list = data as? [[String: Any]] {
            folders = list
        } else if let object = data as? [String: Any] {
            folders = object["list"] as? [[String: Any]]
        } else {
            folders = nil
        }
        guard let folders else { throw BilibiliAPIError.invalidResponse }
        guard let folder = folders.first(where: {
            Self.int64($0["id"] ?? $0["media_id"] ?? $0["mediaId"]) == folderID
        }) else { return false }
        guard let state = Self.int64(folder["fav_state"] ?? folder["favState"]) else {
            throw BilibiliAPIError.invalidResponse
        }
        return state > 0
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

        if let audio = (data["dash"] as? [String: Any])?["audio"] as? [[String: Any]] {
            for item in audio.sorted(by: {
                (Self.int64($0["bandwidth"]) ?? 0) > (Self.int64($1["bandwidth"]) ?? 0)
            }) {
                if let text = (item["baseUrl"] as? String) ?? (item["base_url"] as? String),
                   let stream = URL(string: text), stream.scheme?.lowercased() == "https" {
                    return stream
                }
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

    func comments(aid: Int64, page: Int = 1) async throws -> [BilibiliComment] {
        let result = try await request("/x/v2/reply", query: [
            ("type", "1"), ("oid", "\(aid)"), ("pn", "\(max(1, page))"), ("sort", "2"),
        ])
        guard let replies = (result["data"] as? [String: Any])?["replies"] as? [[String: Any]] else {
            return []
        }
        return replies.compactMap { reply in
            guard let id = Self.int64(reply["rpid"]),
                  let member = reply["member"] as? [String: Any],
                  let content = reply["content"] as? [String: Any] else { return nil }
            return BilibiliComment(id: id, author: Self.string(member["uname"]),
                                   message: Self.string(content["message"]),
                                   likes: Int(Self.int64(reply["like"]) ?? 0),
                                   isLiked: (Self.int64(reply["up_action"]) ?? Self.int64(reply["action"]) ?? 0) > 0)
        }
    }

    func likeComment(aid: Int64, replyID: Int64, liked: Bool) async throws {
        let csrf = try csrfToken()
        _ = try await postForm("/x/v2/reply/action", fields: [
            ("type", "1"), ("oid", "\(aid)"), ("rpid", "\(replyID)"),
            ("action", liked ? "1" : "0"), ("csrf", csrf),
        ])
    }

    func sendComment(aid: Int64, message: String, replyTo: Int64? = nil) async throws {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 1000 else {
            throw BilibiliAPIError.api(-1, "评论须为 1 到 1000 个字符")
        }
        let csrf = try csrfToken()
        _ = try await postForm("/x/v2/reply/add", fields: [
            ("type", "1"), ("oid", "\(aid)"), ("message", trimmed),
            ("root", "\(replyTo ?? 0)"), ("parent", "\(replyTo ?? 0)"),
            ("plat", "1"), ("csrf", csrf),
        ])
    }

    func chaptersAndSubtitles(bvid: String, cid: Int64) async throws -> (chapters: [BilibiliChapter], subtitles: [(String, String)]) {
        let result = try await request("/x/player/v2", query: [("bvid", bvid), ("cid", "\(cid)")])
        guard let data = result["data"] as? [String: Any] else { throw BilibiliAPIError.invalidResponse }
        let chapters = (data["chapter"] as? [[String: Any]] ?? []).compactMap { item -> BilibiliChapter? in
            guard let start = item["start_time"],
                  let time = Double(String(describing: start)) else { return nil }
            return BilibiliChapter(start: time, title: Self.string(item["title"]))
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
        guard let address = URL(string: url), address.scheme == "https",
              ["aisubtitle.hdslb.com", "i0.hdslb.com", "i2.hdslb.com", "subtitle.hdslb.com"].contains(address.host ?? "") else {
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
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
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
        if !cookie.isEmpty { headers["Cookie"] = cookie }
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
                         allowQRStatus: Bool = false) async throws -> [String: Any] {
        guard var components = URLComponents(string: Self.apiOrigin + path) else { throw BilibiliAPIError.invalidResponse }
        components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components.url else { throw BilibiliAPIError.invalidResponse }
        var request = URLRequest(url: url)
        Self.setHeaders(&request)
        if !cookie.isEmpty { request.setValue(cookie, forHTTPHeaderField: "Cookie") }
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
        return try await perform(request, allowQRStatus: allowQRStatus)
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
        if allowQRStatus, code != 0, [86090, 86101, 86038].contains(code) { return json }
        if code != 0 && !(allowUnauthenticated && code == -101) {
            throw BilibiliAPIError.api(Int(code), json["message"] as? String ?? "请求被拒绝")
        }
        let cookies = Self.setCookieHeaders(from: http)
        if !cookies.isEmpty { json["_set_cookie"] = cookies }
        return json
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
