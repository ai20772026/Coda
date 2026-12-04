import Foundation
import JavaScriptCore
import Network
import Security
import CommonCrypto
import CryptoKit
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

final class ExternalPluginRuntime: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    enum RuntimeError: LocalizedError {
        case disabled
        case unsupported(String)
        case failed(String)
        case timedOut
        case unavailable

        var errorDescription: String? {
            switch self {
            case .disabled: return "插件已停用"
            case .unsupported(let feature): return "插件不支持：\(feature)"
            case .failed(let message): return message
            case .timedOut: return "插件请求超时"
            case .unavailable: return "无法创建插件运行环境"
            }
        }
    }

    private let plugin: ExternalPlugin
    private let queue = DispatchQueue(label: "wow.caicai.coda.external-plugin")
    private var session: URLSession!
    private var context: JSContext?
    private var calls: [String: CheckedContinuation<String, Error>] = [:]
    private var tasks: [String: URLSessionTask] = [:]
    private var timers: [Int: DispatchWorkItem] = [:]
    private var nextTimerID = 0
    private var redirectListeners: [String: NWListener] = [:]
    private var redirectTimeouts: [String: DispatchWorkItem] = [:]
    private var storage: [String: Any]
    private var closed = false

    init(plugin: ExternalPlugin) throws {
        guard plugin.isEnabled else { throw RuntimeError.disabled }
        self.plugin = plugin
        storage = try Self.loadStorage(pluginID: plugin.id)
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard let host = request.url?.host?.lowercased(), permits(host: host) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func invoke(_ function: String, arguments: [Any], timeout: TimeInterval = 30,
                optional: Bool = false) async throws -> String {
        guard plugin.isEnabled else { throw RuntimeError.disabled }
        guard let encoded = Self.json(arguments) else { throw RuntimeError.failed("插件参数无法序列化") }
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            queue.async { [self] in
                guard !closed else {
                    continuation.resume(throwing: RuntimeError.disabled)
                    return
                }
                do {
                    let context = try prepareContext()
                    calls[id] = continuation
                    context.objectForKeyedSubscript("__coda_invoke")?
                        .call(withArguments: [function, encoded, id, optional])
                    if let exception = takeException(context) {
                        finish(id, .failure(RuntimeError.failed(exception)))
                        return
                    }
                    queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.finish(id, .failure(RuntimeError.timedOut))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func close() {
        queue.async { [self] in
            closed = true
            tasks.values.forEach { $0.cancel() }
            tasks.removeAll()
            timers.values.forEach { $0.cancel() }
            timers.removeAll()
            redirectListeners.values.forEach { $0.cancel() }
            redirectListeners.removeAll()
            redirectTimeouts.values.forEach { $0.cancel() }
            redirectTimeouts.removeAll()
            for id in Array(calls.keys) { finish(id, .failure(RuntimeError.disabled)) }
            context = nil
        }
    }

    func fetchUTF8Text(_ address: String) async throws -> String {
        guard let url = URL(string: address),
              let host = url.host?.lowercased(),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              permits(host: host) else {
            throw RuntimeError.failed("插件歌词下载地址超出网络权限")
        }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("Coda/1.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw RuntimeError.failed("插件歌词下载失败（HTTP \(status)）")
        }
        guard data.count <= 4 * 1024 * 1024,
              var text = String(data: data, encoding: .utf8) else {
            throw RuntimeError.failed("插件歌词不是有效的 UTF-8 文本")
        }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        return text
    }

    static func removeStorage(pluginID: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: storageService,
            kSecAttrAccount as String: pluginID,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RuntimeError.failed("插件登录数据删除失败（\(status)）")
        }
    }

    private func prepareContext() throws -> JSContext {
        if let context { return context }
        guard let context = JSContext(virtualMachine: JSVirtualMachine()) else { throw RuntimeError.unavailable }
        context.name = "Coda plugin: \(plugin.name)"
        context.exceptionHandler = { [weak context] _, exception in context?.exception = exception }
        installHost(in: context)
        let bootstrap: String
        switch plugin.manifest {
        case .some:
            bootstrap = try Self.myGoBootstrap(plugin.script)
        case .none:
            bootstrap = Self.musicFreeBootstrap(plugin.script, userVariables: plugin.settingValues)
        }
        self.context = context
        context.evaluateScript(bootstrap)
        if let exception = takeException(context) {
            self.context = nil
            throw RuntimeError.failed("插件加载失败：\(exception)")
        }
        return context
    }

    private func installHost(in context: JSContext) {
        let completion: @convention(block) (String, String) -> Void = { [weak self] id, raw in
            guard let self else { return }
            self.queue.async {
                guard let object = raw.data(using: .utf8)
                    .flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else {
                    self.finish(id, .failure(RuntimeError.failed("插件返回了无效响应")))
                    return
                }
                if let error = object["error"] as? String {
                    self.finish(id, .failure(RuntimeError.failed(error)))
                } else {
                    self.finish(id, .success(object["value"] as? String ?? "null"))
                }
            }
        }
        context.setObject(completion, forKeyedSubscript: "__coda_complete" as NSString)

        let fetch: @convention(block) (String, String, String, String) -> Void = { [weak self] id, url, method, options in
            guard let self else { return }
            self.queue.async { self.performFetch(id: id, urlString: url, method: method, options: options) }
        }
        context.setObject(fetch, forKeyedSubscript: "__coda_fetch" as NSString)
        let redirect: @convention(block) (String, String) -> Void = { [weak self] id, options in
            guard let self else { return }
            self.queue.async { self.waitForRedirect(id: id, options: options) }
        }
        context.setObject(redirect, forKeyedSubscript: "__coda_wait_redirect" as NSString)
        let openURL: @convention(block) (String) -> Bool = { [weak self] address in
            guard let self, let url = URL(string: address),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil else { return false }
            #if os(iOS)
            DispatchQueue.main.async { UIApplication.shared.open(url) }
            #elseif os(macOS)
            DispatchQueue.main.async { NSWorkspace.shared.open(url) }
            #endif
            return true
        }
        context.setObject(openURL, forKeyedSubscript: "__coda_open_url" as NSString)
        let signInPrompt: @convention(block) (String) -> Void = { [pluginID = plugin.id] raw in
            guard let data = raw.data(using: .utf8),
                  (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else { return }
            DispatchQueue.main.async {
                NotificationCenter.default.post(
                    name: .externalPluginSignInPrompt,
                    object: nil,
                    userInfo: ["pluginID": pluginID, "prompt": raw])
            }
        }
        context.setObject(signInPrompt, forKeyedSubscript: "__coda_sign_in_prompt" as NSString)
        let md5: @convention(block) (String) -> String = { text in
            Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let aesECB: @convention(block) (String, String) -> String? = { key, text in
            Self.aesECBEncrypt(key: key, text: text)
        }
        context.setObject(md5, forKeyedSubscript: "__coda_md5" as NSString)
        context.setObject(aesECB, forKeyedSubscript: "__coda_aes_ecb" as NSString)

        let host = JSValue(newObjectIn: context)
        #if os(iOS)
        host?.setObject("ios", forKeyedSubscript: "platform" as NSString)
        #elseif os(macOS)
        host?.setObject("darwin", forKeyedSubscript: "platform" as NSString)
        #endif
        host?.setObject("arm64", forKeyedSubscript: "arch" as NSString)
        let setting: @convention(block) (String) -> String = { [values = plugin.settingValues] key in values[key] ?? "" }
        host?.setObject(setting, forKeyedSubscript: "setting" as NSString)
        host?.setObject({ Locale.preferredLanguages.first?.hasPrefix("zh") == true ? "zh-CN" : "en" } as @convention(block) () -> String,
                        forKeyedSubscript: "language" as NSString)
        host?.setObject({ $0 } as @convention(block) (String) -> String, forKeyedSubscript: "t" as NSString)

        let storageAPI = JSValue(newObjectIn: context)
        let storageGet: @convention(block) (String) -> String = { [weak self] key in
            guard let self, let value = self.storage[key], let json = Self.json(value) else { return "null" }
            return json
        }
        let storageSet: @convention(block) (String, String) -> Bool = { [weak self] key, raw in
            guard let self, let data = raw.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return false }
            self.storage[key] = value
            do {
                try Self.saveStorage(self.storage, pluginID: self.plugin.id)
                return true
            } catch {
                return false
            }
        }
        let storageRemove: @convention(block) (String) -> Bool = { [weak self] key in
            guard let self else { return false }
            self.storage.removeValue(forKey: key)
            do {
                try Self.saveStorage(self.storage, pluginID: self.plugin.id)
                return true
            } catch {
                return false
            }
        }
        storageAPI?.setObject(storageGet, forKeyedSubscript: "get" as NSString)
        storageAPI?.setObject(storageSet, forKeyedSubscript: "set" as NSString)
        storageAPI?.setObject(storageRemove, forKeyedSubscript: "remove" as NSString)
        host?.setObject(storageAPI, forKeyedSubscript: "storage" as NSString)
        let console = JSValue(newObjectIn: context)
        let log: @convention(block) () -> Void = {}
        for method in ["log", "info", "warn", "error", "debug"] {
            console?.setObject(log, forKeyedSubscript: method as NSString)
        }
        context.setObject(console, forKeyedSubscript: "console" as NSString)
        let setTimeout: @convention(block) (JSValue, Double) -> Int = { [weak self] callback, delay in
            self?.schedule(callback, delay: delay) ?? 0
        }
        let clearTimeout: @convention(block) (Int) -> Void = { [weak self] id in
            self?.timers.removeValue(forKey: id)?.cancel()
        }
        context.setObject(setTimeout, forKeyedSubscript: "__coda_set_timeout" as NSString)
        context.setObject(clearTimeout, forKeyedSubscript: "__coda_clear_timeout" as NSString)
        context.setObject(host, forKeyedSubscript: "__coda_host" as NSString)
    }

    private func performFetch(id: String, urlString: String, method: String, options: String) {
        guard let url = URL(string: urlString), let host = url.host?.lowercased(),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              permits(host: host) else {
            completeFetch(id, ["error": "网络请求超出插件权限"])
            return
        }
        guard let data = options.data(using: .utf8),
              let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            completeFetch(id, ["error": "网络请求参数无效"])
            return
        }
        var request = URLRequest(url: url, timeoutInterval: min(max(values["timeout"] as? Double ?? 30, 1), 60))
        request.httpMethod = method.uppercased()
        for (name, value) in values["headers"] as? [String: Any] ?? [:] {
            request.setValue(String(describing: value), forHTTPHeaderField: name)
        }
        if let body = values["body"], !(body is NSNull) {
            if let text = body as? String {
                request.httpBody = Data(text.utf8)
            } else if JSONSerialization.isValidJSONObject(body) {
                request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            }
        }
        let task = session.dataTask(with: request) { [weak self] body, response, error in
            guard let self else { return }
            self.queue.async {
                self.tasks.removeValue(forKey: id)
                if let error {
                    self.completeFetch(id, ["error": error.localizedDescription])
                    return
                }
                let http = response as? HTTPURLResponse
                let headers = (http?.allHeaderFields ?? [:]).reduce(into: [String: String]()) {
                    $0[String(describing: $1.key).lowercased()] = String(describing: $1.value)
                }
                self.completeFetch(id, [
                    "status": http?.statusCode ?? 0,
                    "statusCode": http?.statusCode ?? 0,
                    "statusText": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 0),
                    "url": response?.url?.absoluteString ?? url.absoluteString,
                    "headers": headers,
                    "body": String(data: body ?? Data(), encoding: .utf8) ?? "",
                ])
            }
        }
        tasks[id] = task
        task.resume()
    }

    private func completeFetch(_ id: String, _ response: [String: Any]) {
        guard let context, let json = Self.json(response) else { return }
        context.objectForKeyedSubscript("__coda_fetch_complete")?.call(withArguments: [id, json])
        _ = takeException(context)
    }

    private func waitForRedirect(id: String, options: String) {
        guard let data = options.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let number = value["port"] as? NSNumber, (1...65535).contains(number.intValue),
              let path = value["path"] as? String, path.isEmpty || path.hasPrefix("/"),
              let networkPermission = plugin.manifest?.permissions?.network, !networkPermission.isEmpty,
              let port = NWEndpoint.Port(rawValue: number.uint16Value) else {
            completeRedirect(id, result: .failure(RuntimeError.failed("重定向监听参数无效或缺少 network 权限")))
            return
        }
        do {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
            let listener = try NWListener(using: parameters)
            redirectListeners[id] = listener
            listener.newConnectionHandler = { [weak self, weak listener] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                self.receiveRedirectRequest(connection, listener: listener, id: id,
                                            path: path,
                                            page: value["page"] as? String
                                                ?? "You're signed in. You can close this page.",
                                            accumulated: Data())
            }

            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                if case .failed(let error) = state {
                    listener?.cancel()
                    self.completeRedirect(id, result: .failure(error))
                }
            }
            listener.start(queue: queue)
            let timeoutMilliseconds = (value["timeout"] as? NSNumber)?.doubleValue ?? 0
            let timeout = timeoutMilliseconds > 0
                ? min(max(timeoutMilliseconds / 1000, 0.1), 600) : 180
            let work = DispatchWorkItem { [weak self, weak listener] in
                listener?.cancel()
                self?.completeRedirect(id, result: .failure(RuntimeError.timedOut))
            }
            redirectTimeouts[id] = work
            queue.asyncAfter(deadline: .now() + timeout, execute: work)
        } catch {
            completeRedirect(id, result: .failure(error))
        }
    }

    private func receiveRedirectRequest(_ connection: NWConnection, listener: NWListener?,
                                        id: String, path: String, page: String, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
            [weak self, weak listener] data, _, complete, error in
            guard let self else { return }
            var requestData = accumulated
            if let data { requestData.append(data) }
            guard requestData.count <= 32_768 else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            guard let request = String(data: requestData, encoding: .utf8) else {
                connection.cancel()
                return
            }
            guard request.contains("\r\n\r\n") else {
                guard !complete else {
                    connection.cancel()
                    return
                }
                self.receiveRedirectRequest(connection, listener: listener, id: id,
                                            path: path, page: page, accumulated: requestData)
                return
            }
            guard let firstLine = request.components(separatedBy: "\r\n").first,
                  let target = firstLine.split(separator: " ").dropFirst().first,
                  let components = URLComponents(string: "http://127.0.0.1\(target)"),
                  path.isEmpty || components.path == path else {
                let body = "Not found"
                let response = "HTTP/1.1 404 Not Found\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            var query: [String: String] = [:]
            for item in components.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
            let response = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                connection.cancel()
            })
            listener?.cancel()
            self.completeRedirect(id, result: .success(query))
        }
    }

    private func completeRedirect(_ id: String, result: Result<[String: String], Error>) {
        redirectListeners.removeValue(forKey: id)?.cancel()
        redirectTimeouts.removeValue(forKey: id)?.cancel()
        guard let context else { return }
        switch result {
        case .success(let query):
            guard let raw = Self.json(query) else {
                context.objectForKeyedSubscript("__coda_redirect_failed")?
                    .call(withArguments: [id, "登录回调无效"])
                return
            }
            context.objectForKeyedSubscript("__coda_redirect_complete")?.call(withArguments: [id, raw])
        case .failure(let error):
            context.objectForKeyedSubscript("__coda_redirect_failed")?
                .call(withArguments: [id, error.localizedDescription])
        }
        _ = takeException(context)
    }

    private func finish(_ id: String, _ result: Result<String, Error>) {
        calls.removeValue(forKey: id)?.resume(with: result)
    }

    private func schedule(_ callback: JSValue, delay: Double) -> Int {
        nextTimerID += 1
        let id = nextTimerID
        let work = DispatchWorkItem { [weak self] in
            guard let self, let context = self.context, !self.closed else { return }
            self.timers.removeValue(forKey: id)
            callback.call(withArguments: [])
            _ = self.takeException(context)
        }
        timers[id] = work
        queue.asyncAfter(deadline: .now() + .milliseconds(Int(max(0, min(delay, 600_000)))), execute: work)
        return id
    }

    private func takeException(_ context: JSContext) -> String? {
        guard let exception = context.exception else { return nil }
        context.exception = nil
        return exception.toString()
    }

    private func permits(host: String) -> Bool {
        guard let permissions = plugin.manifest?.permissions?.network else { return plugin.manifest == nil }
        return permissions.contains { rule in
            let rule = rule.lowercased()
            if rule == "*" { return true }
            if rule.hasPrefix("*.") { return host.hasSuffix(String(rule.dropFirst())) }
            return rule == host
        }
    }

    private static func myGoBootstrap(_ source: String) throws -> String {
        if source.range(of: #"(?m)^\s*import\s|^\s*export\s+\*|\bimport\s*\("#,
                        options: .regularExpression) != nil {
            throw RuntimeError.unsupported("MyGo 多文件 import")
        }
        guard let module = myGoModule(source) else { throw RuntimeError.failed("MyGo 插件没有可用导出") }
        return "\(bridge)\n(function(){ const host = globalThis.__coda_host; \(module.source); globalThis.__coda_plugin = { \(module.exports) }; })();"
    }

    private static func musicFreeBootstrap(_ source: String, userVariables: [String: String]) -> String {
        let userValues = ExternalPluginRuntime.json(userVariables)
        return """
        \(bridge)
        (function() {
          const module = { exports: {} };
          const exports = module.exports;
          const env = {
            appVersion: "1.0.0",
            os: "\(platform)",
            lang: globalThis.__coda_host.language(),
            getUserVariables: function() { return \(userValues ?? "{}"); },
            get userVariables() { return this.getUserVariables(); }
          };
          const process = { platform: "\(platform)", version: "1.0.0", env: env };
          \(musicFreeHTMLCompatibility)
          \(musicFreeAxios)
          const require = function(name) {
            if (name === "url") return { URL: URL, URLSearchParams: URLSearchParams };
            if (name === "axios") return axios;
            if (name === "cheerio") return cheerio;
            if (name === "he") return he;
            throw new Error("MusicFree require is not available: " + name);
          };
          (function(require, __musicfree_require, module, exports, console, env, URL, process) {
            \(source)
          })(require, require, module, module.exports, console, env, URL, process);
          globalThis.__coda_plugin = module.exports.default || module.exports;
        })();
        """
    }

    private static let base64Compatibility = #"""
    if (typeof globalThis.atob !== "function") {
      globalThis.atob = function(input) {
        const value = String(input).replace(/[\t\n\f\r ]/g, "");
        const paddingMatch = value.match(/=+$/);
        const padding = paddingMatch ? paddingMatch[0].length : 0;
        const data = padding ? value.slice(0, -padding) : value;
        const paddingIndex = value.indexOf("=");
        const remainder = data.length % 4;
        if (remainder === 1 || padding > 2
            || (padding && (value.length % 4 !== 0 || paddingIndex !== data.length
              || (padding === 1 && remainder !== 3) || (padding === 2 && remainder !== 2)))) {
          const error = new Error("The string to be decoded is not correctly encoded");
          error.name = "InvalidCharacterError";
          throw error;
        }
        const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let output = "";
        let buffer = 0;
        let bits = 0;
        for (let index = 0; index < data.length; index++) {
          const digit = alphabet.indexOf(data.charAt(index));
          if (digit < 0) {
            const error = new Error("The string to be decoded is not correctly encoded");
            error.name = "InvalidCharacterError";
            throw error;
          }
          buffer = (buffer << 6) | digit;
          bits += 6;
          if (bits >= 8) {
            bits -= 8;
            output += String.fromCharCode((buffer >> bits) & 0xff);
            buffer &= (1 << bits) - 1;
          }
        }
        return output;
      };
    }
    """#

    private static let textEncoderCompatibility = #"""
    if (typeof globalThis.TextEncoder !== "function") {
      (function() {
        const utf8Bytes = function(value) {
          const text = String(value);
          const bytes = [];
          for (let index = 0; index < text.length; index++) {
            let point = text.charCodeAt(index);
            if (point >= 0xd800 && point <= 0xdbff) {
              const next = index + 1 < text.length ? text.charCodeAt(index + 1) : 0;
              if (next >= 0xdc00 && next <= 0xdfff) {
                point = 0x10000 + ((point - 0xd800) << 10) + (next - 0xdc00);
                index++;
              } else {
                point = 0xfffd;
              }
            } else if (point >= 0xdc00 && point <= 0xdfff) {
              point = 0xfffd;
            }
            if (point <= 0x7f) bytes.push(point);
            else if (point <= 0x7ff) {
              bytes.push(0xc0 | (point >> 6), 0x80 | (point & 0x3f));
            } else if (point <= 0xffff) {
              bytes.push(0xe0 | (point >> 12), 0x80 | ((point >> 6) & 0x3f), 0x80 | (point & 0x3f));
            } else {
              bytes.push(0xf0 | (point >> 18), 0x80 | ((point >> 12) & 0x3f),
                0x80 | ((point >> 6) & 0x3f), 0x80 | (point & 0x3f));
            }
          }
          return bytes;
        };
        const CodaTextEncoder = function() {
          if (!(this instanceof CodaTextEncoder)) throw new TypeError("TextEncoder must be constructed with new");
          this.encoding = "utf-8";
        };
        CodaTextEncoder.prototype.encode = function(input) {
          return new Uint8Array(utf8Bytes(input === undefined ? "" : String(input)));
        };
        CodaTextEncoder.prototype.encodeInto = function(input, destination) {
          if (!(destination instanceof Uint8Array)) throw new TypeError("encodeInto destination must be a Uint8Array");
          const text = input === undefined ? "" : String(input);
          let read = 0;
          let written = 0;
          while (read < text.length) {
            const first = text.charCodeAt(read);
            let point = first;
            let units = 1;
            if (first >= 0xd800 && first <= 0xdbff) {
              const next = read + 1 < text.length ? text.charCodeAt(read + 1) : 0;
              if (next >= 0xdc00 && next <= 0xdfff) {
                point = 0x10000 + ((first - 0xd800) << 10) + (next - 0xdc00);
                units = 2;
              } else {
                point = 0xfffd;
              }
            } else if (first >= 0xdc00 && first <= 0xdfff) {
              point = 0xfffd;
            }
            let bytes;
            if (point <= 0x7f) bytes = [point];
            else if (point <= 0x7ff) bytes = [0xc0 | (point >> 6), 0x80 | (point & 0x3f)];
            else if (point <= 0xffff) {
              bytes = [0xe0 | (point >> 12), 0x80 | ((point >> 6) & 0x3f), 0x80 | (point & 0x3f)];
            } else {
              bytes = [0xf0 | (point >> 18), 0x80 | ((point >> 12) & 0x3f),
                0x80 | ((point >> 6) & 0x3f), 0x80 | (point & 0x3f)];
            }
            if (destination.length - written < bytes.length) break;
            bytes.forEach(function(byte) { destination[written++] = byte; });
            read += units;
          }
          return { read: read, written: written };
        };
        globalThis.TextEncoder = CodaTextEncoder;
      })();
    }
    """#

    private static let textDecoderCompatibility = #"""
    if (typeof globalThis.TextDecoder !== "function") {
      (function() {
        function CodaTextDecoder(label, options) {
          const encoding = String(label == null ? "utf-8" : label).trim().toLowerCase().replace(/_/g, "-");
          if (encoding !== "utf-8" && encoding !== "utf8" && encoding !== "unicode-1-1-utf-8") {
            throw new RangeError("TextDecoder supports UTF-8 only");
          }
          options = options || {};
          this.encoding = "utf-8";
          this.fatal = !!options.fatal;
          this.ignoreBOM = !!options.ignoreBOM;
          this._pending = [];
          this._streaming = false;
          this._bomSeen = false;
        }
        CodaTextDecoder.prototype.decode = function(input, options) {
          options = options || {};
          const stream = !!options.stream;
          if (!this._streaming) this._bomSeen = false;
          let bytes = [];
          if (input != null) {
            if (input instanceof ArrayBuffer) {
              bytes = Array.prototype.slice.call(new Uint8Array(input));
            } else if (ArrayBuffer.isView(input)) {
              bytes = Array.prototype.slice.call(
                new Uint8Array(input.buffer, input.byteOffset, input.byteLength)
              );
            } else {
              throw new TypeError("TextDecoder input must be an ArrayBuffer or view");
            }
          }
          bytes = this._pending.concat(bytes);
          this._pending = [];
          let output = "";
          const replacement = () => {
            if (this.fatal) throw new TypeError("The encoded data was not valid UTF-8");
            output += "\ufffd";
          };
          let index = 0;
          while (index < bytes.length) {
            const first = bytes[index];
            if (first <= 0x7f) {
              output += String.fromCharCode(first);
              index++;
              continue;
            }
            let extra = 0;
            let point = 0;
            if (first >= 0xc2 && first <= 0xdf) {
              extra = 1;
              point = first & 0x1f;
            } else if (first >= 0xe0 && first <= 0xef) {
              extra = 2;
              point = first & 0x0f;
            } else if (first >= 0xf0 && first <= 0xf4) {
              extra = 3;
              point = first & 0x07;
            } else {
              replacement();
              index++;
              continue;
            }
            let invalidAt = -1;
            const available = Math.min(extra, bytes.length - index - 1);
            for (let offset = 1; offset <= available; offset++) {
              const next = bytes[index + offset];
              const invalidContinuation = next < 0x80 || next > 0xbf;
              const invalidBoundary = offset === 1 && (
                (first === 0xe0 && next < 0xa0) || (first === 0xed && next > 0x9f)
                || (first === 0xf0 && next < 0x90) || (first === 0xf4 && next > 0x8f)
              );
              if (invalidContinuation || invalidBoundary) {
                invalidAt = index + offset;
                break;
              }
            }
            if (invalidAt >= 0) {
              replacement();
              index = invalidAt;
              continue;
            }
            if (available < extra) {
              if (stream) this._pending = bytes.slice(index);
              else replacement();
              break;
            }
            for (let offset = 1; offset <= extra; offset++) {
              point = (point << 6) | (bytes[index + offset] & 0x3f);
            }
            if (point <= 0xffff) {
              output += String.fromCharCode(point);
            } else {
              point -= 0x10000;
              output += String.fromCharCode(0xd800 + (point >> 10), 0xdc00 + (point & 0x3ff));
            }
            index += extra + 1;
          }
          if (!this._bomSeen && output.length) {
            this._bomSeen = true;
            if (!this.ignoreBOM && output.charCodeAt(0) === 0xfeff) output = output.slice(1);
          }
          this._streaming = stream;
          return output;
        };
        globalThis.TextDecoder = CodaTextDecoder;
      })();
    }
    """#

    private static let musicFreeHTMLCompatibility = #"""
    const htmlEntities = {
      amp: "&", apos: "'", bull: "\u2022", cent: "\u00a2", copy: "\u00a9",
      deg: "\u00b0", divide: "\u00f7", emsp: "\u2003", ensp: "\u2002",
      euro: "\u20ac", gt: ">", hellip: "\u2026", laquo: "\u00ab",
      ldquo: "\u201c", lsquo: "\u2018", lt: "<", mdash: "\u2014",
      micro: "\u00b5", middot: "\u00b7", nbsp: "\u00a0", ndash: "\u2013",
      para: "\u00b6", pound: "\u00a3", quot: "\"", raquo: "\u00bb",
      rdquo: "\u201d", reg: "\u00ae", rsquo: "\u2019", sect: "\u00a7",
      trade: "\u2122", yen: "\u00a5"
    };
    const decodeHTML = function(value) {
      return String(value == null ? "" : value).replace(
        /&(#(?:x[0-9a-f]+|[0-9]+)|[a-z][a-z0-9]+);?/gi,
        function(entity, name) {
          if (name.charAt(0) === "#") {
            const hex = name.charAt(1).toLowerCase() === "x";
            const code = parseInt(name.slice(hex ? 2 : 1), hex ? 16 : 10);
            if (!code || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) return "\ufffd";
            if (code <= 0xffff) return String.fromCharCode(code);
            const point = code - 0x10000;
            return String.fromCharCode(0xd800 + (point >> 10), 0xdc00 + (point & 0x3ff));
          }
          const decoded = htmlEntities[name.toLowerCase()];
          return decoded === undefined ? entity : decoded;
        }
      );
    };
    const escapeHTML = function(value) {
      return String(value == null ? "" : value).replace(/[&<>"']/g, function(character) {
        return { "&": "&amp;", "<": "&lt;", ">": "&gt;", "\"": "&quot;", "'": "&#x27;" }[character];
      });
    };
    const he = {
      decode: decodeHTML,
      decodeStrict: decodeHTML,
      unescape: decodeHTML,
      encode: escapeHTML,
      escape: escapeHTML
    };
    he.default = he;

    const voidElements = {
      area: true, base: true, br: true, col: true, embed: true, hr: true,
      img: true, input: true, link: true, meta: true, param: true,
      source: true, track: true, wbr: true
    };
    const makeNode = function(type, name, data, attribs) {
      return { type: type, name: name || "", data: data || "", attribs: attribs || {},
        children: [], parent: null };
    };
    const appendNode = function(parent, child) {
      child.parent = parent;
      parent.children.push(child);
    };
    const parseHTML = function(markup) {
      const root = makeNode("root", "root");
      const stack = [root];
      const input = String(markup == null ? "" : markup);
      const tokens = /<!--[\s\S]*?-->|<![^>]*>|<\/?[a-zA-Z][^>]*>|[^<]+|</g;
      let match;
      while ((match = tokens.exec(input))) {
        const token = match[0];
        if (token.slice(0, 4) === "<!--" || /^<!/i.test(token)) continue;
        if (/^<\//.test(token)) {
          const close = token.match(/^<\/\s*([^\s>]+)/);
          if (close) {
            for (let index = stack.length - 1; index > 0; index--) {
              if (stack[index].name === close[1].toLowerCase()) {
                stack.length = index;
                break;
              }
            }
          }
          continue;
        }
        if (token.charAt(0) === "<" && /^<[a-zA-Z]/.test(token)) {
          const opening = token.match(/^<\s*([^\s/>]+)/);
          if (!opening) continue;
          const name = opening[1].toLowerCase();
          const node = makeNode("tag", name, "", {});
          const attributes = token.slice(opening[0].length, token.length - 1);
          const attributePattern = /([^\s=/>]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+)))?/g;
          let attribute;
          while ((attribute = attributePattern.exec(attributes))) {
            const key = attribute[1].toLowerCase();
            node.attribs[key] = decodeHTML(attribute[2] ?? attribute[3] ?? attribute[4] ?? "");
          }
          appendNode(stack[stack.length - 1], node);
          if (!voidElements[name] && !/\/\s*>$/.test(token)) {
            if (name === "script" || name === "style") {
              const closePattern = new RegExp("</\\s*" + name + "\\s*>", "ig");
              closePattern.lastIndex = tokens.lastIndex;
              const close = closePattern.exec(input);
              const end = close ? close.index : input.length;
              if (end > tokens.lastIndex) {
                appendNode(node, makeNode("text", "", input.slice(tokens.lastIndex, end)));
              }
              tokens.lastIndex = close ? close.index : input.length;
            } else {
              stack.push(node);
            }
          }
          continue;
        }
        appendNode(stack[stack.length - 1], makeNode("text", "", decodeHTML(token)));
      }
      return root;
    };
    const nodeText = function(node) {
      if (!node) return "";
      if (node.type === "text") return node.data;
      return node.children.map(nodeText).join("");
    };
    const escapeAttribute = function(value) {
      return escapeHTML(value).replace(/`/g, "&#x60;");
    };
    const serializeNode = function(node) {
      if (node.type === "text") return escapeHTML(node.data);
      if (node.type === "root") return node.children.map(serializeNode).join("");
      const attributes = Object.keys(node.attribs).map(function(key) {
        return " " + key + "=\"" + escapeAttribute(node.attribs[key]) + "\"";
      }).join("");
      const opening = "<" + node.name + attributes + ">";
      if (voidElements[node.name]) return opening;
      return opening + node.children.map(serializeNode).join("") + "</" + node.name + ">";
    };
    const descendants = function(node) {
      const found = [];
      (node && node.children || []).forEach(function(child) {
        if (child.type === "tag") found.push(child);
        found.push.apply(found, descendants(child));
      });
      return found;
    };
    const splitOutside = function(value, separator) {
      const parts = [];
      let start = 0, quote = "", square = 0, round = 0;
      for (let index = 0; index < value.length; index++) {
        const character = value.charAt(index);
        if (quote) {
          if (character === quote && value.charAt(index - 1) !== "\\") quote = "";
        } else if (character === "\"" || character === "'") quote = character;
        else if (character === "[") square++;
        else if (character === "]") square--;
        else if (character === "(") round++;
        else if (character === ")") round--;
        else if (character === separator && square === 0 && round === 0) {
          parts.push(value.slice(start, index));
          start = index + 1;
        }
      }
      parts.push(value.slice(start));
      return parts;
    };
    const selectorParts = function(group) {
      const parts = [];
      let token = "", relation = null, quote = "", square = 0, round = 0;
      const flush = function() {
        if (!token.trim()) return;
        parts.push({ selector: token.trim(), relation: parts.length ? (relation || " ") : null });
        token = "";
        relation = null;
      };
      for (let index = 0; index < group.length; index++) {
        const character = group.charAt(index);
        if (quote) {
          token += character;
          if (character === quote && group.charAt(index - 1) !== "\\") quote = "";
        } else if (character === "\"" || character === "'") {
          quote = character;
          token += character;
        } else if (character === "[" || character === "(") {
          if (character === "[") square++; else round++;
          token += character;
        } else if (character === "]" || character === ")") {
          if (character === "]") square--; else round--;
          token += character;
        } else if (square === 0 && round === 0 && character === ">") {
          flush();
          relation = ">";
        } else if (square === 0 && round === 0 && /\s/.test(character)) {
          flush();
          if (parts.length && relation == null) relation = " ";
        } else {
          token += character;
        }
      }
      flush();
      return parts;
    };
    const applyPositions = function(nodes, positions) {
      positions.forEach(function(position) {
        if (position === "first") nodes = nodes.slice(0, 1);
        else if (position === "last") nodes = nodes.slice(-1);
        else {
          let index = parseInt(position, 10);
          if (index < 0) index = nodes.length + index;
          nodes = index >= 0 && index < nodes.length ? [nodes[index]] : [];
        }
      });
      return nodes;
    };
    const matchesSimple = function(node, selector) {
      if (!node || node.type !== "tag") return false;
      let value = selector;
      const positions = [];
      value = value.replace(/:(first|last|eq)(?:\(\s*(-?\d+)\s*\))?(?![\w-])/g,
        function(_, kind, index) { positions.push(kind === "eq" ? index : kind); return ""; });
      if (positions.length) return false;
      const tag = value.match(/^([a-zA-Z][\w-]*|\*)/);
      if (tag) {
        if (tag[1] !== "*" && node.name !== tag[1].toLowerCase()) return false;
        value = value.slice(tag[0].length);
      }
      while (value.length) {
        let match;
        if ((match = value.match(/^#([\w-]+)/))) {
          if (node.attribs.id !== match[1]) return false;
        } else if ((match = value.match(/^\.([\w-]+)/))) {
          if ((node.attribs.class || "").split(/\s+/).indexOf(match[1]) < 0) return false;
        } else if ((match = value.match(/^\[([^\]]+)\]/))) {
          const attribute = match[1].match(/^\s*([^\s~|^$*!=]+)\s*(?:(~=|\|=|\^=|\$=|\*=|=)\s*(['"]?)(.*?)\3)?\s*$/);
          if (!attribute) return false;
          const actual = node.attribs[attribute[1].toLowerCase()];
          if (actual === undefined) return false;
          const expected = attribute[4];
          switch (attribute[2]) {
          case "=": if (actual !== expected) return false; break;
          case "~=": if (actual.split(/\s+/).indexOf(expected) < 0) return false; break;
          case "|=": if (actual !== expected && actual.indexOf(expected + "-") !== 0) return false; break;
          case "^=": if (actual.indexOf(expected) !== 0) return false; break;
          case "$=": if (actual.slice(-expected.length) !== expected) return false; break;
          case "*=": if (actual.indexOf(expected) < 0) return false; break;
          }
        } else if ((match = value.match(/^:contains\((['"]?)(.*?)\1\)/))) {
          if (nodeText(node).indexOf(decodeHTML(match[2])) < 0) return false;
        } else if ((match = value.match(/^:not\(([^()]*)\)/))) {
          if (matchesSimple(node, match[1])) return false;
        } else if ((match = value.match(/^:nth-child\(([^)]+)\)/))) {
          const siblings = node.parent ? node.parent.children.filter(function(child) { return child.type === "tag"; }) : [];
          const index = siblings.indexOf(node) + 1;
          const nth = match[1].trim().toLowerCase();
          if (nth === "odd" ? index % 2 !== 1 : nth === "even" ? index % 2 !== 0 : index !== parseInt(nth, 10)) return false;
        } else if ((match = value.match(/^:(first-child|last-child|checked|selected|empty|root)\b/))) {
          const pseudo = match[1];
          if (pseudo === "root" && node.name !== "html") return false;
          if (pseudo === "checked" && node.attribs.checked === undefined) return false;
          if (pseudo === "selected" && node.attribs.selected === undefined) return false;
          if (pseudo === "empty" && (node.children.some(function(child) {
            return child.type === "tag" || (child.type === "text" && child.data.length > 0);
          }))) return false;
          if (pseudo === "first-child" || pseudo === "last-child") {
            const siblings = node.parent ? node.parent.children.filter(function(child) { return child.type === "tag"; }) : [];
            if (pseudo === "first-child" ? siblings[0] !== node : siblings[siblings.length - 1] !== node) return false;
          }
        } else {
          return false;
        }
        value = value.slice(match[0].length);
      }
      return true;
    };
    const queryGroup = function(roots, group) {
      const parts = selectorParts(group);
      if (!parts.length) return [];
      let current = [];
      parts.forEach(function(part, index) {
        let candidates = [];
        if (index === 0) {
          roots.forEach(function(root) { candidates.push.apply(candidates, descendants(root)); });
        } else {
          current.forEach(function(node) {
            if (part.relation === ">") {
              candidates.push.apply(candidates, node.children.filter(function(child) { return child.type === "tag"; }));
            } else {
              candidates.push.apply(candidates, descendants(node));
            }
          });
        }
        const positions = [];
        const simple = part.selector.replace(/:(first|last|eq)(?:\(\s*(-?\d+)\s*\))?(?![\w-])/g,
          function(_, kind, position) { positions.push(kind === "eq" ? position : kind); return ""; });
        const seen = [];
        current = candidates.filter(function(node) {
          if (seen.indexOf(node) >= 0 || !matchesSimple(node, simple)) return false;
          seen.push(node);
          return true;
        });
        current = applyPositions(current, positions);
      });
      return current;
    };
    const querySelector = function(roots, selector) {
      let found = [];
      splitOutside(String(selector || ""), ",").forEach(function(group) {
        found = found.concat(queryGroup(roots, group));
      });
      return found.filter(function(node, index) { return found.indexOf(node) === index; });
    };
    const collectionPrototype = {
      get: function(index) {
        if (index === undefined) return this.nodes.slice();
        const normalized = index < 0 ? this.nodes.length + index : index;
        return this.nodes[normalized];
      },
      toArray: function() { return this.nodes.slice(); },
      each: function(callback) {
        this.nodes.forEach(function(node, index) { callback.call(node, index, node); });
        return this;
      },
      map: function(callback) {
        const values = this.nodes.map(function(node, index) { return callback.call(node, index, node); });
        return makeCollection(values, false);
      },
      first: function() { return makeCollection(this.nodes.slice(0, 1)); },
      last: function() { return makeCollection(this.nodes.slice(-1)); },
      eq: function(index) {
        const value = this.get(index);
        return makeCollection(value === undefined ? [] : [value]);
      },
      slice: function(start, end) { return makeCollection(this.nodes.slice(start, end)); },
      find: function(selector) { return makeCollection(querySelector(this.nodes, selector)); },
      children: function(selector) {
        let nodes = [];
        this.nodes.forEach(function(node) {
          nodes = nodes.concat((node.children || []).filter(function(child) { return child.type === "tag"; }));
        });
        nodes = nodes.filter(function(node, index) { return nodes.indexOf(node) === index; });
        return makeCollection(selector ? nodes.filter(function(node) { return matchesSimple(node, selector); }) : nodes);
      },
      parent: function(selector) {
        let nodes = this.nodes.map(function(node) { return node.parent; }).filter(Boolean);
        nodes = nodes.filter(function(node, index) { return nodes.indexOf(node) === index; });
        return makeCollection(selector ? nodes.filter(function(node) { return matchesSimple(node, selector); }) : nodes);
      },
      parents: function(selector) {
        let nodes = [];
        this.nodes.forEach(function(node) {
          for (let parent = node.parent; parent && parent.type !== "root"; parent = parent.parent) {
            if (!selector || matchesSimple(parent, selector)) nodes.push(parent);
          }
        });
        return makeCollection(nodes.filter(function(node, index) { return nodes.indexOf(node) === index; }));
      },
      closest: function(selector) {
        let nodes = [];
        this.nodes.forEach(function(node) {
          for (let current = node; current && current.type !== "root"; current = current.parent) {
            if (matchesSimple(current, selector)) { nodes.push(current); break; }
          }
        });
        return makeCollection(nodes.filter(function(node, index) { return nodes.indexOf(node) === index; }));
      },
      filter: function(selector) {
        const filtered = typeof selector === "function"
          ? this.nodes.filter(function(node, index) { return selector.call(node, index, node); })
          : this.nodes.filter(function(node) { return matchesSimple(node, selector); });
        return makeCollection(filtered);
      },
      not: function(selector) {
        return makeCollection(this.nodes.filter(function(node) { return !matchesSimple(node, selector); }));
      },
      is: function(selector) {
        return this.nodes.some(function(node) { return matchesSimple(node, selector); });
      },
      text: function(value) {
        if (value === undefined) return this.nodes.map(nodeText).join("");
        return this.each(function() {
          this.children = [];
          appendNode(this, makeNode("text", "", String(value)));
        });
      },
      html: function(value) {
        if (value === undefined) {
          const node = this.nodes[0];
          return node ? node.children.map(serializeNode).join("") : null;
        }
        return this.each(function() {
          const fragment = parseHTML(String(value));
          this.children = [];
          fragment.children.slice().forEach(function(child) {
            child.parent = null;
            appendNode(this, child);
          }, this);
        });
      },
      attr: function(name, value) {
        if (name && typeof name === "object") {
          return this.each(function() { Object.assign(this.attribs, name); });
        }
        if (value === undefined) return this.nodes[0] && this.nodes[0].attribs[name];
        return this.each(function() { this.attribs[name] = String(value); });
      },
      removeAttr: function(name) {
        return this.each(function() { delete this.attribs[name]; });
      },
      prop: function(name, value) {
        if (value !== undefined) return this.attr(name, value);
        const node = this.nodes[0];
        if (!node) return undefined;
        if (name === "tagName" || name === "nodeName") return node.name.toUpperCase();
        if (name === "textContent" || name === "innerText") return nodeText(node);
        if (name === "innerHTML") return this.html();
        return node.attribs[name];
      },
      val: function(value) {
        if (value !== undefined) return this.attr("value", value);
        const node = this.nodes[0];
        if (!node) return undefined;
        if (node.name === "textarea") return nodeText(node);
        if (node.name === "select") {
          const selected = this.find("option[selected]").first();
          return selected.length ? selected.attr("value") || selected.text() : undefined;
        }
        return node.attribs.value;
      },
      hasClass: function(name) {
        const node = this.nodes[0];
        return !!node && (node.attribs.class || "").split(/\s+/).indexOf(name) >= 0;
      },
      addClass: function(name) {
        const additions = String(name).split(/\s+/).filter(Boolean);
        return this.each(function() {
          const classes = (this.attribs.class || "").split(/\s+/).filter(Boolean);
          additions.forEach(function(item) { if (classes.indexOf(item) < 0) classes.push(item); });
          this.attribs.class = classes.join(" ");
        });
      },
      removeClass: function(name) {
        const removals = String(name).split(/\s+/);
        return this.each(function() {
          this.attribs.class = (this.attribs.class || "").split(/\s+/)
            .filter(function(item) { return removals.indexOf(item) < 0; }).join(" ");
        });
      },
      remove: function() {
        return this.each(function() {
          if (this.parent) this.parent.children = this.parent.children.filter(function(child) { return child !== this; }, this);
        });
      }
    };
    const makeCollection = function(nodes, filter) {
      const collection = Object.create(collectionPrototype);
      collection.nodes = filter === false ? nodes.slice() : nodes.filter(Boolean);
      collection.length = collection.nodes.length;
      collection.nodes.forEach(function(node, index) { collection[index] = node; });
      return collection;
    };
    const loadCheerio = function(markup) {
      const root = parseHTML(markup);
      const $ = function(selector) {
        if (selector && selector.nodes) return makeCollection(selector.nodes);
        if (typeof selector === "string") {
          return selector.trim().charAt(0) === "<"
            ? makeCollection(parseHTML(selector).children)
            : makeCollection(querySelector([root], selector));
        }
        if (Array.isArray(selector)) return makeCollection(selector);
        return makeCollection(selector ? [selector] : []);
      };
      $.root = function() { return makeCollection([root]); };
      $.html = function(value) {
        if (value === undefined) return serializeNode(root);
        return value && value.nodes ? value.nodes.map(serializeNode).join("") : serializeNode(value);
      };
      $.text = function(value) { return value && value.nodes ? value.nodes.map(nodeText).join("") : nodeText(value); };
      $.xml = $.html;
      $.contains = function(container, child) {
        for (let node = child && child.parent; node; node = node.parent) if (node === container) return true;
        return false;
      };
      return $;
    };
    const cheerio = { load: loadCheerio };
    cheerio.default = cheerio;
    """#

    private static let musicFreeAxios = #"""
    const makeAxios = function(initialDefaults) {
      const defaults = Object.assign({ headers: { common: {} } }, initialDefaults || {});
      defaults.headers = Object.assign({ common: {} }, defaults.headers || {});
      const mergeConfig = function(base, config) {
        const merged = Object.assign({}, base || {}, config || {});
        merged.headers = Object.assign({}, (base || {}).headers || {}, (config || {}).headers || {});
        return merged;
      };
      const instance = function(config, options) { return request(config, options); };
      const request = async function(config, options) {
        if (typeof config === "string") {
          config = Object.assign({}, options || {}, { url: config });
        }
        config = mergeConfig(defaults, config || {});
        const method = String(config.method || "get").toLowerCase();
        const address = String(config.url || "");
        if (!address) throw new Error("axios: request URL is required");

        let target = address;
        if (config.baseURL && !/^[a-z][a-z0-9+.-]*:/i.test(target)) {
          target = String(config.baseURL).replace(/\/+$/, "") + "/" + target.replace(/^\/+/, "");
        }
        if (config.params) {
          let query;
          if (typeof config.paramsSerializer === "function") {
            query = config.paramsSerializer(config.params);
          } else if (config.paramsSerializer && typeof config.paramsSerializer.serialize === "function") {
            query = config.paramsSerializer.serialize(config.params);
          } else if (config.params instanceof URLSearchParams) {
            query = config.params.toString();
          } else {
            const params = new URLSearchParams();
            Object.keys(config.params).forEach(function(key) {
              const value = config.params[key];
              if (value === undefined || value === null) return;
              const values = Array.isArray(value) ? value : [value];
              values.forEach(function(item) {
                const normalized = item instanceof Date ? item.toISOString()
                  : (item && typeof item === "object" ? JSON.stringify(item) : String(item));
                params.append(Array.isArray(value) ? key + "[]" : key, normalized);
              });
            });
            query = params.toString();
          }
          if (query) {
            const hashIndex = target.indexOf("#");
            const hash = hashIndex < 0 ? "" : target.slice(hashIndex);
            if (hashIndex >= 0) target = target.slice(0, hashIndex);
            target += (target.indexOf("?") < 0 ? "?" : "&") + query;
            target += hash;
          }
        }

        const headers = {};
        const headerModes = ["common", method];
        const reservedHeaderModes = ["common", "get", "post", "put", "patch", "delete", "head", "options"];
        [defaults.headers, config.headers].forEach(function(source) {
          if (!source) return;
          headerModes.forEach(function(mode) {
            if (source[mode] && typeof source[mode] === "object") {
              Object.assign(headers, source[mode]);
            }
          });
          Object.keys(source).forEach(function(key) {
            if (reservedHeaderModes.indexOf(key.toLowerCase()) < 0) headers[key] = source[key];
          });
        });

        let body;
        if (config.data !== undefined && config.data !== null) {
          if (typeof config.data === "string") {
            body = config.data;
          } else if (config.data instanceof URLSearchParams) {
            body = config.data.toString();
            if (!Object.keys(headers).some(function(key) { return key.toLowerCase() === "content-type"; })) {
              headers["Content-Type"] = "application/x-www-form-urlencoded;charset=utf-8";
            }
          } else {
            body = JSON.stringify(config.data);
            if (!Object.keys(headers).some(function(key) { return key.toLowerCase() === "content-type"; })) {
              headers["Content-Type"] = "application/json";
            }
          }
        }

        let raw;
        try {
          raw = await globalThis.fetch(target, {
            method: method.toUpperCase(),
            headers: headers,
            body: body,
            timeout: config.timeout
          });
        } catch (cause) {
          const error = new Error(cause && cause.message || String(cause));
          error.config = config;
          error.isAxiosError = true;
          error.cause = cause;
          throw error;
        }

        const text = await raw.text();
        let data = text;
        if (config.responseType !== "text" && text) {
          try { data = JSON.parse(text); } catch (_) {}
        }
        const responseHeaders = Object.assign({}, raw.headers && raw.headers.values || {});
        const response = {
          data: data,
          status: raw.status,
          statusText: raw.statusText,
          headers: responseHeaders,
          config: config,
          request: null
        };
        const validateStatus = config.validateStatus || function(status) {
          return status >= 200 && status < 300;
        };
        if (validateStatus && !validateStatus(response.status)) {
          const error = new Error("Request failed with status code " + response.status);
          error.config = config;
          error.request = null;
          error.response = response;
          error.isAxiosError = true;
          throw error;
        }
        return response;
      };
      instance.request = request;
      ["get", "delete", "head", "options"].forEach(function(verb) {
        instance[verb] = function(url, config) {
          return request(Object.assign({}, config || {}, { url: url, method: verb }));
        };
      });
      ["post", "put", "patch"].forEach(function(verb) {
        instance[verb] = function(url, data, config) {
          return request(Object.assign({}, config || {}, { url: url, method: verb, data: data }));
        };
      });
      instance.create = function(config) { return makeAxios(mergeConfig(defaults, config || {})); };
      instance.all = function(values) { return Promise.all(values); };
      instance.spread = function(callback) {
        return function(values) { return callback.apply(null, values); };
      };
      instance.isAxiosError = function(error) { return !!(error && error.isAxiosError); };
      instance.defaults = defaults;
      instance.default = instance;
      return instance;
    };
    const axios = makeAxios({});
    """#

    private static func myGoModule(_ source: String) -> (source: String, exports: String)? {
        var source = source
        var exports: [String] = []
        let declarations = #"export\s+(async\s+)?(function|const|let|var|class)\s+([A-Za-z_$][A-Za-z0-9_$]*)"#
        guard let regex = try? NSRegularExpression(pattern: declarations) else { return nil }
        let ns = source as NSString
        for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)).reversed() {
            guard let nameRange = Range(match.range(at: 3), in: source),
                  let fullRange = Range(match.range, in: source) else { continue }
            let async = match.range(at: 1).location == NSNotFound ? "" : "async "
            let type = ns.substring(with: match.range(at: 2))
            let name = String(source[nameRange])
            exports.append("\(name): \(name)")
            source.replaceSubrange(fullRange, with: "\(async)\(type) \(name)")
        }
        let named = #"(?m)^\s*export\s*\{([^}]+)\}\s*;?\s*$"#
        if let regex = try? NSRegularExpression(pattern: named) {
            let ns = source as NSString
            for match in regex.matches(in: source, range: NSRange(location: 0, length: ns.length)).reversed() {
                let items = ns.substring(with: match.range(at: 1))
                for item in items.split(separator: ",") {
                    let names = item.split(whereSeparator: \.isWhitespace).map(String.init)
                    guard let local = names.first else { continue }
                    exports.append("\(names.count > 2 ? names[2] : local): \(local)")
                }
                if let range = Range(match.range, in: source) { source.replaceSubrange(range, with: "") }
            }
        }
        guard !exports.isEmpty else { return nil }
        return (source, exports.reversed().joined(separator: ", "))
    }

    private static let bridge = #"""
    (function() {
      \#(base64Compatibility)
      \#(textEncoderCompatibility)
      \#(textDecoderCompatibility)
      const pending = new Map();
      let next = 0;
      const storage = globalThis.__coda_host.storage;
      const nativeGet = storage.get;
      const nativeSet = storage.set;
      const nativeRemove = storage.remove;
      globalThis.__coda_host.openURL = function(url) {
        if (!__coda_open_url(url)) throw new Error("无法打开此 URL");
      };
      globalThis.__coda_host.crypto = {
        md5: function(text) { return __coda_md5(String(text)); },
        aesEcbEncrypt: function(key, text) {
          const value = __coda_aes_ecb(String(key), String(text));
          if (!value) throw new Error("AES-ECB 加密失败，请检查密钥长度");
          return value;
        }
      };
      globalThis.__coda_host.waitForRedirect = function(options) {
        const id = String(++next);
        return new Promise(function(resolve, reject) {
          pending.set(id, { resolve: resolve, reject: reject });
          __coda_wait_redirect(id, JSON.stringify(options || {}));
        });
      };
      globalThis.__coda_host.signInPrompt = function(prompt) {
        __coda_sign_in_prompt(JSON.stringify(prompt || {}));
      };
      globalThis.__coda_host.webSignIn = function() {
        return Promise.reject(new Error("此 Coda 版本尚不支持 MyGo 内嵌网页登录"));
      };
      globalThis.setTimeout = function(callback, delay) {
        return __coda_set_timeout(callback, delay || 0);
      };
      globalThis.clearTimeout = function(id) { __coda_clear_timeout(id); };
      storage.get = function(key) {
        const value = nativeGet(key);
        return value === "null" ? undefined : JSON.parse(value);
      };
      storage.set = function(key, value) {
        if (!nativeSet(key, JSON.stringify(value))) throw new Error("could not save plugin data");
      };
      storage.remove = function(key) {
        if (!nativeRemove(key)) throw new Error("could not remove plugin data");
      };
      class URLSearchParams {
        constructor(value) {
          this.pairs = [];
          if (typeof value === "string") {
            value.replace(/^\?/, "").split("&").filter(Boolean).forEach((part) => {
              const pair = part.split("=");
              this.append(decodeURIComponent(pair[0].replace(/\+/g, " ")),
                decodeURIComponent((pair[1] || "").replace(/\+/g, " ")));
            });
          } else if (value && typeof value === "object") {
            Object.keys(value).forEach((key) => this.append(key, value[key]));
          }
        }
        append(key, value) { this.pairs.push([String(key), String(value)]); }
        set(key, value) {
          this.delete(key);
          this.append(key, value);
        }
        get(key) {
          const pair = this.pairs.find((item) => item[0] === String(key));
          return pair ? pair[1] : null;
        }
        getAll(key) { return this.pairs.filter((item) => item[0] === String(key)).map((item) => item[1]); }
        has(key) { return this.pairs.some((item) => item[0] === String(key)); }
        delete(key) { this.pairs = this.pairs.filter((item) => item[0] !== String(key)); }
        toString() {
          return this.pairs.map((item) => encodeURIComponent(item[0]) + "="
            + encodeURIComponent(item[1]).replace(/%20/g, "+")).join("&");
        }
        forEach(callback, receiver) {
          this.pairs.forEach((item) => callback.call(receiver, item[1], item[0], this));
        }
        [Symbol.iterator]() { return this.pairs[Symbol.iterator](); }
      }
      class URL {
        constructor(value, base) {
          let address = String(value);
          if (base && !/^[a-z][a-z0-9+.-]*:/i.test(address)) {
            const parent = typeof base === "string" ? base : base.toString();
            address = address.startsWith("/")
              ? parent.replace(/^(https?:\/\/[^/]+).*$/, "$1") + address
              : parent.replace(/\/[^/]*([?#].*)?$/, "/") + address;
          }
          const match = /^([a-z][a-z0-9+.-]*:)?(?:\/\/([^/?#]*))?([^?#]*)(\?[^#]*)?(#.*)?$/i.exec(address);
          if (!match) throw new TypeError("Invalid URL");
          this.protocol = match[1] || "";
          this.host = match[2] || "";
          this.hostname = this.host.split(":")[0];
          this.pathname = match[3] || "";
          this.hash = match[5] || "";
          this._searchParams = new URLSearchParams(match[4] || "");
        }
        get search() {
          const value = this._searchParams.toString();
          return value ? "?" + value : "";
        }
        set search(value) { this._searchParams = new URLSearchParams(value); }
        get searchParams() { return this._searchParams; }
        get origin() { return this.protocol + "//" + this.host; }
        get href() { return this.toString(); }
        toString() { return this.protocol + (this.host ? "//" + this.host : "")
          + this.pathname + this.search + this.hash; }
      }
      globalThis.URL = globalThis.URL || URL;
      globalThis.URLSearchParams = globalThis.URLSearchParams || URLSearchParams;
      class Headers {
        constructor(values) { this.values = values || {}; }
        get(name) { return this.values[String(name).toLowerCase()] || null; }
      }
      class Response {
        constructor(data) {
          this.status = data.status || data.statusCode || 0;
          this.statusCode = this.status;
          this.statusText = data.statusText || "";
          this.url = data.url || "";
          this.headers = new Headers(data.headers);
          this.ok = this.status >= 200 && this.status < 300;
          this._body = data.body || "";
        }
        text() { return Promise.resolve(this._body); }
        json() {
          try { return Promise.resolve(JSON.parse(this._body)); }
          catch (error) { return Promise.reject(error); }
        }
      }
      globalThis.fetch = function(input, init) {
        const address = typeof input === "string" ? input : (input.url || input.href || input.toString());
        const options = init || {};
        const id = String(++next);
        return new Promise(function(resolve, reject) {
          pending.set(id, { resolve: resolve, reject: reject });
          __coda_fetch(id, address, options.method || "GET", JSON.stringify(options));
        });
      };
      globalThis.__coda_host.fetch = globalThis.fetch;
      globalThis.__coda_fetch_complete = function(id, raw) {
        const callback = pending.get(id);
        if (!callback) return;
        pending.delete(id);
        const result = JSON.parse(raw);
        if (result.error) callback.reject(new Error(result.error));
        else callback.resolve(new Response(result));
      };
      globalThis.__coda_redirect_complete = function(id, raw) {
        const callback = pending.get(id);
        if (!callback) return;
        pending.delete(id);
        callback.resolve(JSON.parse(raw));
      };
      globalThis.__coda_redirect_failed = function(id, message) {
        const callback = pending.get(id);
        if (!callback) return;
        pending.delete(id);
        callback.reject(new Error(message));
      };
      globalThis.__coda_invoke = function(name, encoded, id, optional) {
        try {
          const root = globalThis.__coda_plugin;
          const fn = root && root[name];
          if (typeof fn !== "function") {
            if (optional) {
              __coda_complete(id, JSON.stringify({ value: "null" }));
              return;
            }
            throw new Error("插件未实现 " + name);
          }
          const args = JSON.parse(encoded);
          Promise.resolve(fn.apply(root, args)).then(function(value) {
            __coda_complete(id, JSON.stringify({ value: JSON.stringify(value === undefined ? null : value) }));
          }, function(error) {
            __coda_complete(id, JSON.stringify({ error: String(error && error.message || error) }));
          });
        } catch (error) {
          __coda_complete(id, JSON.stringify({ error: String(error && error.message || error) }));
        }
      };
    })();
    """#

    private static var platform: String {
        #if os(iOS)
        "ios"
        #elseif os(macOS)
        "darwin"
        #else
        "unknown"
        #endif
    }

    private static func json(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func aesECBEncrypt(key: String, text: String) -> String? {
        let keyData = Data(key.utf8)
        let input = Data(text.utf8)
        guard [kCCKeySizeAES128, kCCKeySizeAES192, kCCKeySizeAES256].contains(keyData.count) else { return nil }
        var output = Data(count: input.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var written = 0
        let status = output.withUnsafeMutableBytes { destination in
            input.withUnsafeBytes { source in
                keyData.withUnsafeBytes { material in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                            material.baseAddress, keyData.count, nil,
                            source.baseAddress, input.count,
                            destination.baseAddress, outputCapacity, &written)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return output.prefix(written).map { String(format: "%02x", $0) }.joined()
    }

    private static let storageService = CodaIdentity.keychainService("external-plugin-runtime")

    private static func loadStorage(pluginID: String) throws -> [String: Any] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: storageService,
            kSecAttrAccount as String: pluginID,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [:] }
        guard status == errSecSuccess, let data = result as? Data,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RuntimeError.failed("插件登录数据读取失败（\(status)）")
        }
        return value
    }

    private static func saveStorage(_ storage: [String: Any], pluginID: String) throws {
        let data = try JSONSerialization.data(withJSONObject: storage, options: [.fragmentsAllowed])
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: storageService,
            kSecAttrAccount as String: pluginID,
        ]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        let result: OSStatus
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            result = SecItemAdd(insert as CFDictionary, nil)
        } else {
            result = status
        }
        guard result == errSecSuccess else { throw RuntimeError.failed("插件登录数据保存失败（\(result)）") }
    }
}
