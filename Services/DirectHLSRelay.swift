import Foundation
import Network
import Darwin

/// 公网 Host 安全边界校验：供回环直连中继与本地 CONNECT 直连代理共用，
/// 严格拒绝回环、私网、链路本地与 `.local` 主机，防止恶意播放列表或网页诱导 SSRF 访问内网。
enum AnimeDirectHostPolicy {
    static func isPublicHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty, host.count <= 253 else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host == "0.0.0.0" {
            return false
        }
        // 校验 IPv4 字面量
        var v4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &v4) }) == 1 {
            let ip = UInt32(bigEndian: v4.s_addr)
            let first = (ip >> 24) & 0xFF
            let second = (ip >> 16) & 0xFF
            if first == 0 || first == 10 || first == 127 { return false }
            if first == 100 && (64...127).contains(second) { return false } // CGNAT
            if first == 169 && second == 254 { return false } // link-local
            if first == 172 && (16...31).contains(second) { return false }
            if first == 192 && second == 168 { return false }
            if first >= 224 { return false } // multicast/reserved
            return true
        }
        // 校验 IPv6 字面量
        var v6 = in6_addr()
        if host.withCString({ inet_pton(AF_INET6, $0, &v6) }) == 1 {
            let bytes = withUnsafeBytes(of: &v6) { Array($0) }
            guard bytes.count == 16 else { return false }
            let isZero = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] == 1
            let isUniqueLocal = (bytes[0] & 0xFE) == 0xFC // fc00::/7
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 // fe80::/10
            let isMulticast = bytes[0] == 0xFF
            if isZero || isLoopback || isUniqueLocal || isLinkLocal || isMulticast { return false }
            // IPv4-mapped IPv6 (::ffff:a.b.c.d)
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let mapped = "\(bytes[12]).\(bytes[13]).\(bytes[14]).\(bytes[15])"
                return isPublicHost(mapped)
            }
            return true
        }
        // 常规域名：必须含点且仅含合法主机字符
        guard host.contains("."),
              host.range(of: #"^[a-z0-9.-]+$"#, options: .regularExpression) != nil else {
            return false
        }
        return true
    }

    static func allowsMediaURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host, url.user == nil, url.password == nil else {
            return false
        }
        if let port = url.port, !(1...65535).contains(port) { return false }
        return isPublicHost(host)
    }
}

/// 回环直连媒体中继（同时支持 HLS m3u8/ts 与大文件 MP4 流式透传 + Range Seek）：
/// 当系统代理开启且直连可取时，把媒体请求经 127.0.0.1 回环转发到直连 URLSession，
/// AVPlayer 只与回环地址通信，不修改任何全局系统代理/DNS 设置。
/// 安全边界：仅服务本播放会话在初始化或播放列表重写阶段显式登记的白名单资源 URL，
/// 且所有目标与重定向地址均须通过 `AnimeDirectHostPolicy.allowsMediaURL` 公网校验；
/// 跨 host 重定向时自动剥离 Cookie / Authorization 等敏感头。
@MainActor
final class DirectHLSRelay {
    private static let playlistLimit = 2 * 1024 * 1024
    private static let maxRedirects = 5
    private static let streamChunkSize = 64 * 1024

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let nextURL = request.url, AnimeDirectHostPolicy.allowsMediaURL(nextURL) else {
                completionHandler(nil)
                return
            }
            var sanitized = request
            if let oldHost = task.originalRequest?.url?.host?.lowercased(),
               let newHost = nextURL.host?.lowercased(),
               oldHost != newHost {
                sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
                sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            }
            completionHandler(sanitized)
        }
    }

    private enum RouteError: Error { case invalid, tooLarge, closed }

    /// 本次播放的初始媒体 host（小写）。
    let mediaHost: String
    private let session: URLSession
    private let listener: NWListener
    private let networkQueue = DispatchQueue(label: "com.waifux.anime.direct-hls-relay", qos: .userInitiated)
    private let prefix = "/" + UUID().uuidString.lowercased() + "/"
    private let headers: [String: String]
    private var resources: [String: URL] = [:]
    private var paths: [URL: String] = [:]
    private var clients: [ObjectIdentifier: NWConnection] = [:]
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var headerDeadlines: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var bound: CheckedContinuation<NWEndpoint.Port, any Error>?
    private var stopped = false

    nonisolated func allows(_ url: URL) -> Bool {
        AnimeDirectHostPolicy.allowsMediaURL(url)
    }

    nonisolated private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 300
        return URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
    }

    private nonisolated func makeUpstreamRequest(for url: URL, range: String?, head: Bool) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = head ? "HEAD" : "GET"
        let sameHost = url.host?.lowercased() == mediaHost
            || (url.host?.lowercased().hasSuffix("." + mediaHost) ?? false)
        for (name, value) in headers {
            let lower = name.lowercased()
            if ["range", "host", "content-length"].contains(lower) { continue }
            // 跨 CDN host 请求不转发源站 Cookie/Authorization，但保留 Referer / User-Agent 防盗链头。
            if !sameHost && (lower == "cookie" || lower == "authorization") { continue }
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        return request
    }

    private nonisolated static func isPlaylist(_ body: Data) -> Bool {
        String(decoding: body.prefix(128), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            .hasPrefix("#EXTM3U")
    }

    init(mediaHost: String, headers: [String: String]) throws {
        let host = mediaHost.lowercased()
        guard AnimeDirectHostPolicy.isPublicHost(host) else {
            throw RouteError.invalid
        }
        self.mediaHost = host
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        session = Self.makeSession()
        self.headers = headers
    }

    deinit { listener.cancel(); session.invalidateAndCancel() }

    func start(at url: URL) async throws -> URL {
        guard allows(url) else { throw RouteError.invalid }
        let path = try localPath(for: url)
        let port = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !stopped, !Task.isCancelled else { continuation.resume(throwing: RouteError.closed); return }
                bound = continuation
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                        guard let self else { connection.cancel(); return }
                        self.accept(connection)
                    }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in self?.stateChanged(state) }
                }
                listener.start(queue: networkQueue)
            } as NWEndpoint.Port
        } onCancel: {
            Task { @MainActor [weak self] in self?.stop() }
        }
        guard !stopped, let local = URL(string: "http://127.0.0.1:\(port.rawValue)\(path)") else { throw RouteError.closed }
        return local
    }

    private func stateChanged(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port else { stop(); return }
            let continuation = bound
            bound = nil
            continuation?.resume(returning: port)
        case .failed, .cancelled: stop()
        default: break
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        let continuation = bound
        bound = nil
        continuation?.resume(throwing: RouteError.closed)
        listener.cancel()
        for key in Array(clients.keys) { close(key) }
        session.invalidateAndCancel()
        resources.removeAll()
        paths.removeAll()
    }

    private func localPath(for url: URL) throws -> String {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { throw RouteError.invalid }
        components.fragment = nil
        guard let clean = components.url, allows(clean) else { throw RouteError.invalid }
        if let existing = paths[clean] { return existing }
        guard resources.count < 8192 else { throw RouteError.tooLarge }
        let ext = clean.pathExtension.lowercased()
        let suffix = ["m3u8", "ts", "m4s", "mp4", "m4v", "aac", "key", "vtt", "webm", "mov"].contains(ext) ? "." + ext : ""
        let key = prefix + String(resources.count + 1) + suffix
        resources[key] = clean
        paths[clean] = key
        return key
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, clients.count < 24 else { connection.cancel(); return }
        let id = ObjectIdentifier(connection)
        clients[id] = connection
        connection.start(queue: networkQueue)
        // 仅限制客户端发完请求头的等待时间；进入流式媒体转发后取消，避免掐断大文件缓冲。
        headerDeadlines[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.close(id)
        }
        receive(id, prefixData: Data())
    }

    private func close(_ id: ObjectIdentifier) {
        headerDeadlines.removeValue(forKey: id)?.cancel()
        requests.removeValue(forKey: id)?.cancel()
        clients.removeValue(forKey: id)?.cancel()
    }

    private func receive(_ id: ObjectIdentifier, prefixData: Data) {
        clients[id]?.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, ended, error in
            Task { @MainActor in
                guard let self, self.clients[id] != nil else { return }
                guard error == nil else { self.close(id); return }
                var buffer = prefixData
                if let data { buffer.append(data) }
                guard buffer.count <= 12 * 1024 else { self.close(id); return }
                if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    self.headerDeadlines.removeValue(forKey: id)?.cancel()
                    self.respond(id, request: String(decoding: buffer[..<end.lowerBound], as: UTF8.self))
                } else if ended { self.close(id) }
                else { self.receive(id, prefixData: buffer) }
            }
        }
    }

    private func respond(_ id: ObjectIdentifier, request: String) {
        let lines = request.components(separatedBy: "\r\n")
        let words = lines.first?.split(separator: " ") ?? []
        guard words.count == 3, words[0] == "GET" || words[0] == "HEAD",
              let target = resources[String(words[1])] else { sendBuffered(id, status: 404); return }
        let head = words[0] == "HEAD"
        let looksLikeHLS = target.pathExtension.lowercased() == "m3u8"
        let range = lines.dropFirst().first { $0.lowercased().hasPrefix("range:") }
            .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        let safeRange = range.flatMap {
            $0.range(of: #"^bytes=(?:[0-9]+-[0-9]*|-[0-9]+)$"#, options: .regularExpression) == nil ? nil : $0
        }

        let upstreamRequest = makeUpstreamRequest(for: target, range: looksLikeHLS ? nil : safeRange, head: head)
        let session = self.session
        requests[id] = Task { [weak self] in
            guard let self else { return }
            do {
                let (bytes, response) = try await session.bytes(for: upstreamRequest)
                guard !Task.isCancelled, let client = self.clients[id] else { return }
                guard let info = response as? HTTPURLResponse,
                      let finalURL = info.url,
                      self.allows(finalURL) else {
                    self.sendBuffered(id, status: 502)
                    return
                }
                let code = info.statusCode
                guard code == 200 || code == 206 else {
                    self.sendBuffered(id, status: 502)
                    return
                }
                let mime = (info.mimeType ?? "application/octet-stream").lowercased()
                let mimeLooksHLS = mime.contains("mpegurl")

                if looksLikeHLS || mimeLooksHLS {
                    guard response.expectedContentLength <= Int64(Self.playlistLimit) else {
                        self.sendBuffered(id, status: 502)
                        return
                    }
                    var body = Data()
                    if !head {
                        for try await byte in bytes {
                            guard body.count < Self.playlistLimit else { throw RouteError.tooLarge }
                            body.append(byte)
                        }
                    }
                    guard !Task.isCancelled, self.clients[id] != nil else { return }
                    if head {
                        self.sendBuffered(id, status: 200, type: "application/vnd.apple.mpegurl", body: Data(), head: true)
                    } else if Self.isPlaylist(body) {
                        let rewritten = try self.rewrite(body, relativeTo: finalURL)
                        self.sendBuffered(id, status: 200, type: "application/vnd.apple.mpegurl", body: rewritten, head: false)
                    } else {
                        self.sendBuffered(id, status: 502)
                    }
                    return
                }

                // 媒体二进制（TS 分片 / MP4 直链 / AES Key）：流式分块转发，不整包囤内存。
                let contentType = Self.sanitizedContentType(info.mimeType ?? "application/octet-stream")
                let contentRange = info.value(forHTTPHeaderField: "Content-Range")
                let acceptRanges = info.value(forHTTPHeaderField: "Accept-Ranges")
                let contentLengthHeader = info.value(forHTTPHeaderField: "Content-Length")
                var headerBlock = "HTTP/1.1 \(code) \(Self.reasonPhrase(code))\r\nConnection: close\r\nContent-Type: \(contentType)\r\n"
                if let contentLengthHeader,
                   contentLengthHeader.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil {
                    headerBlock += "Content-Length: \(contentLengthHeader)\r\n"
                } else if response.expectedContentLength >= 0 {
                    headerBlock += "Content-Length: \(response.expectedContentLength)\r\n"
                }
                if let contentRange,
                   contentRange.range(of: #"^bytes [0-9]+-[0-9]+/(?:[0-9]+|\*)$"#, options: .regularExpression) != nil {
                    headerBlock += "Content-Range: \(contentRange)\r\n"
                }
                if let acceptRanges, acceptRanges.lowercased() == "bytes" {
                    headerBlock += "Accept-Ranges: bytes\r\n"
                } else if code == 206 {
                    headerBlock += "Accept-Ranges: bytes\r\n"
                }
                headerBlock += "\r\n"

                let headerData = Data(headerBlock.utf8)
                try await Self.sendChunk(headerData, on: client, isFinal: head)
                if head {
                    self.close(id)
                    return
                }

                var chunk = Data()
                chunk.reserveCapacity(Self.streamChunkSize)
                for try await byte in bytes {
                    guard !Task.isCancelled, self.clients[id] != nil else { return }
                    chunk.append(byte)
                    if chunk.count >= Self.streamChunkSize {
                        let batch = chunk
                        chunk = Data()
                        chunk.reserveCapacity(Self.streamChunkSize)
                        try await Self.sendChunk(batch, on: client, isFinal: false)
                    }
                }
                guard !Task.isCancelled, self.clients[id] != nil else { return }
                try await Self.sendChunk(chunk, on: client, isFinal: true)
                self.close(id)
            } catch {
                self.close(id)
            }
        }
    }

    private static func sendChunk(_ data: Data, on client: NWConnection, isFinal: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            // 在 TCP NWConnection 上，单次分段发送需保持 isComplete: true 以立即触发 .contentProcessed，
            // 通过 contentContext (.defaultMessage vs .finalMessage) 区分是否结束整条响应流。
            client.send(content: data.isEmpty ? nil : data,
                        contentContext: isFinal ? .finalMessage : .defaultMessage,
                        isComplete: true,
                        completion: .contentProcessed { error in
                            if let error { continuation.resume(throwing: error) }
                            else { continuation.resume() }
                        })
        }
    }

    private func rewrite(_ data: Data, relativeTo base: URL) throws -> Data {
        let matcher = try NSRegularExpression(pattern: #"\bURI="([^"\r\n]+)""#)
        func path(_ raw: String) throws -> String {
            guard let url = URL(string: raw, relativeTo: base)?.absoluteURL else { throw RouteError.invalid }
            return try localPath(for: url)
        }
        let lines = try String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map { raw in
            var line = String(raw).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
            guard !line.isEmpty else { return line }
            if !line.hasPrefix("#") { return try path(line) }
            // Content-steering manifests can supply arbitrary hosts and are not supported.
            guard !line.hasPrefix("#EXT-X-CONTENT-STEERING"), !line.hasPrefix("#EXT-X-DEFINE") else { throw RouteError.invalid }
            let declaration = line
            for match in matcher.matches(in: declaration, range: NSRange(declaration.startIndex..., in: declaration)).reversed() {
                guard let original = Range(match.range(at: 1), in: declaration),
                      let replacement = Range(match.range(at: 1), in: line) else { throw RouteError.invalid }
                line.replaceSubrange(replacement, with: try path(String(declaration[original])))
            }
            return line
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private static func reasonPhrase(_ status: Int) -> String {
        [200: "OK", 206: "Partial Content", 404: "Not Found", 502: "Bad Gateway"][status] ?? "Error"
    }

    private static func sanitizedContentType(_ type: String) -> String {
        type.range(of: #"^[a-zA-Z0-9.+_-]+/[a-zA-Z0-9.+_-]+$"#, options: .regularExpression) != nil
            ? type : "application/octet-stream"
    }

    private func sendBuffered(_ id: ObjectIdentifier, status: Int, type: String = "text/plain", body: Data = Data(),
                              head: Bool = false, range: String? = nil) {
        guard let client = clients[id] else { return }
        let safeType = Self.sanitizedContentType(type)
        var headers = "HTTP/1.1 \(status) \(Self.reasonPhrase(status))\r\nConnection: close\r\nContent-Type: \(safeType)\r\nContent-Length: \(body.count)\r\n"
        if let range, range.range(of: #"^bytes [0-9]+-[0-9]+/(?:[0-9]+|\*)$"#, options: .regularExpression) != nil {
            headers += "Content-Range: \(range)\r\n"
        }
        var response = Data((headers + "\r\n").utf8)
        if !head { response.append(body) }
        client.send(content: response, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }
}

/// 供提取阶段 WKWebView 使用的本地回环直连 HTTP CONNECT 代理：
/// 通过 `WKWebsiteDataStore.proxyConfigurations` 绑定到 `127.0.0.1:<随机端口>`，
/// 内部使用纯 TCP `NWConnection` 直连公网目标（绕开 macOS HTTP/HTTPS/SOCKS 系统代理）。
/// 仅在单次视频提取生命周期内存活，提取结束即关闭监听与所有隧道；严格拒绝访问私网/回环地址。
final class LocalDirectConnectProxy: @unchecked Sendable {
    private enum ProxyError: Error { case closed, invalid }

    private let queue = DispatchQueue(label: "com.waifux.anime.direct-connect-proxy", qos: .userInitiated)
    private let listener: NWListener
    private var tunnels: [ObjectIdentifier: Tunnel] = [:]
    private var boundContinuation: CheckedContinuation<NWEndpoint.Port, Error>?
    private var stopped = false

    private final class Tunnel: @unchecked Sendable {
        let client: NWConnection
        var upstream: NWConnection?
        var closed = false
        init(client: NWConnection) { self.client = client }
    }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    deinit { stop() }

    func start() async throws -> NWEndpoint.Port {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [weak self] in
                    guard let self, !self.stopped else {
                        continuation.resume(throwing: ProxyError.closed)
                        return
                    }
                    self.boundContinuation = continuation
                    self.listener.newConnectionHandler = { [weak self] connection in
                        self?.accept(connection)
                    }
                    self.listener.stateUpdateHandler = { [weak self] state in
                        self?.handleListenerState(state)
                    }
                    self.listener.start(queue: self.queue)
                }
            }
        } onCancel: { [weak self] in
            self?.stop()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.stopped = true
            let cont = self.boundContinuation
            self.boundContinuation = nil
            cont?.resume(throwing: ProxyError.closed)
            self.listener.cancel()
            for (_, tunnel) in self.tunnels {
                tunnel.closed = true
                tunnel.client.cancel()
                tunnel.upstream?.cancel()
            }
            self.tunnels.removeAll()
        }
    }

    private func handleListenerState(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port else { stop(); return }
            let cont = boundContinuation
            boundContinuation = nil
            cont?.resume(returning: port)
        case .failed, .cancelled:
            stop()
        default:
            break
        }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped, tunnels.count < 64 else {
            connection.cancel()
            return
        }
        let tunnel = Tunnel(client: connection)
        let id = ObjectIdentifier(tunnel)
        tunnels[id] = tunnel
        connection.start(queue: queue)
        readRequestHead(id: id, tunnel: tunnel, buffer: Data())
    }

    private func closeTunnel(_ id: ObjectIdentifier) {
        guard let tunnel = tunnels.removeValue(forKey: id) else { return }
        guard !tunnel.closed else { return }
        tunnel.closed = true
        tunnel.client.cancel()
        tunnel.upstream?.cancel()
    }

    private func readRequestHead(id: ObjectIdentifier, tunnel: Tunnel, buffer: Data) {
        tunnel.client.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, !tunnel.closed else { return }
            if error != nil { self.closeTunnel(id); return }
            var next = buffer
            if let data { next.append(data) }
            if next.count > 16 * 1024 { self.closeTunnel(id); return }
            if let separator = next.range(of: Data("\r\n\r\n".utf8)) {
                let headerText = String(decoding: next[..<separator.lowerBound], as: UTF8.self)
                let trailing = Data(next[separator.upperBound...])
                self.handleRequest(id: id, tunnel: tunnel, headerText: headerText, trailing: trailing)
            } else if isComplete {
                self.closeTunnel(id)
            } else {
                self.readRequestHead(id: id, tunnel: tunnel, buffer: next)
            }
        }
    }

    private func handleRequest(id: ObjectIdentifier, tunnel: Tunnel, headerText: String, trailing: Data) {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { closeTunnel(id); return }
        let parts = firstLine.split(separator: " ")
        guard parts.count == 3 else { closeTunnel(id); return }
        let method = String(parts[0])
        let target = String(parts[1])

        if method == "CONNECT" {
            guard let (host, port) = Self.parseHostPort(target, defaultPort: 443),
                  AnimeDirectHostPolicy.isPublicHost(host),
                  let nwPort = NWEndpoint.Port(rawValue: port) else {
                sendErrorAndClose(id: id, tunnel: tunnel, status: "403 Forbidden")
                return
            }
            connectUpstream(id: id, tunnel: tunnel, host: host, port: nwPort, initialForward: trailing, sendConnectOK: true)
            return
        }

        // 明文 HTTP 代理请求（如 GET http://example.com/path HTTP/1.1）
        guard let url = URL(string: target),
              url.scheme?.lowercased() == "http",
              let host = url.host,
              AnimeDirectHostPolicy.isPublicHost(host) else {
            sendErrorAndClose(id: id, tunnel: tunnel, status: "403 Forbidden")
            return
        }
        let portValue = UInt16(clamping: url.port ?? 80)
        guard portValue > 0, let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            sendErrorAndClose(id: id, tunnel: tunnel, status: "400 Bad Request")
            return
        }
        var pathAndQuery = url.path.isEmpty ? "/" : url.path
        if let query = url.query, !query.isEmpty { pathAndQuery += "?" + query }
        var rebuilt = "\(method) \(pathAndQuery) \(parts[2])\r\n"
        var hasHost = false
        for line in lines.dropFirst() where !line.isEmpty {
            let lower = line.lowercased()
            if lower.hasPrefix("proxy-connection:") || lower.hasPrefix("proxy-authorization:") || lower.hasPrefix("connection:") {
                continue
            }
            if lower.hasPrefix("host:") { hasHost = true }
            rebuilt += line + "\r\n"
        }
        if !hasHost {
            let hostHeader = portValue == 80 ? host : "\(host):\(portValue)"
            rebuilt += "Host: \(hostHeader)\r\n"
        }
        rebuilt += "Connection: close\r\n\r\n"
        var initial = Data(rebuilt.utf8)
        if !trailing.isEmpty { initial.append(trailing) }
        connectUpstream(id: id, tunnel: tunnel, host: host, port: nwPort, initialForward: initial, sendConnectOK: false)
    }

    private func connectUpstream(id: ObjectIdentifier, tunnel: Tunnel, host: String, port: NWEndpoint.Port,
                                 initialForward: Data, sendConnectOK: Bool) {
        let params = NWParameters.tcp
        // 关键：macOS 上 NWConnection 默认会继承系统代理；必须显式 preferNoProxies = true 才真正直连。
        params.preferNoProxies = true
        let upstream = NWConnection(host: NWEndpoint.Host(host), port: port, using: params)
        tunnel.upstream = upstream

        // 连接建立超时保护（10 秒连不上直接断开，避免拖死提取器）
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, !tunnel.closed, upstream.state != .ready else { return }
            self.sendErrorAndClose(id: id, tunnel: tunnel, status: "504 Gateway Timeout")
        }

        upstream.stateUpdateHandler = { [weak self] state in
            guard let self, !tunnel.closed else { return }
            switch state {
            case .ready:
                upstream.stateUpdateHandler = nil
                if sendConnectOK {
                    let ok = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)
                    tunnel.client.send(content: ok, completion: .contentProcessed { [weak self] error in
                        guard let self, !tunnel.closed else { return }
                        if error != nil { self.closeTunnel(id); return }
                        if !initialForward.isEmpty {
                            upstream.send(content: initialForward, completion: .idempotent)
                        }
                        self.pump(from: tunnel.client, to: upstream, id: id, tunnel: tunnel)
                        self.pump(from: upstream, to: tunnel.client, id: id, tunnel: tunnel)
                    })
                } else {
                    upstream.send(content: initialForward, completion: .contentProcessed { [weak self] error in
                        guard let self, !tunnel.closed else { return }
                        if error != nil { self.closeTunnel(id); return }
                        self.pump(from: tunnel.client, to: upstream, id: id, tunnel: tunnel)
                        self.pump(from: upstream, to: tunnel.client, id: id, tunnel: tunnel)
                    })
                }
            case .failed, .cancelled:
                self.sendErrorAndClose(id: id, tunnel: tunnel, status: "502 Bad Gateway")
            default:
                break
            }
        }
        upstream.start(queue: queue)
    }

    private func pump(from source: NWConnection, to destination: NWConnection, id: ObjectIdentifier, tunnel: Tunnel) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, !tunnel.closed else { return }
            if let data, !data.isEmpty {
                destination.send(content: data, completion: .contentProcessed { [weak self] sendError in
                    guard let self, !tunnel.closed else { return }
                    if sendError != nil || isComplete || error != nil {
                        self.closeTunnel(id)
                        return
                    }
                    self.pump(from: source, to: destination, id: id, tunnel: tunnel)
                })
            } else if isComplete || error != nil {
                self.closeTunnel(id)
            } else {
                self.pump(from: source, to: destination, id: id, tunnel: tunnel)
            }
        }
    }

    private func sendErrorAndClose(id: ObjectIdentifier, tunnel: Tunnel, status: String) {
        guard !tunnel.closed else { return }
        let payload = Data("HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n".utf8)
        tunnel.client.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.closeTunnel(id)
        })
    }

    private static func parseHostPort(_ authority: String, defaultPort: UInt16) -> (String, UInt16)? {
        if authority.hasPrefix("[") {
            guard let end = authority.firstIndex(of: "]") else { return nil }
            let host = String(authority[authority.index(after: authority.startIndex)..<end])
            let rest = authority[authority.index(after: end)...]
            if rest.isEmpty { return (host, defaultPort) }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
            return (host, port)
        }
        if let colon = authority.lastIndex(of: ":") {
            let host = String(authority[..<colon])
            guard !host.isEmpty, let port = UInt16(authority[authority.index(after: colon)...]), port > 0 else { return nil }
            return (host, port)
        }
        return authority.isEmpty ? nil : (authority, defaultPort)
    }
}
