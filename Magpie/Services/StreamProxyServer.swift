import Foundation
import Network
import os

/// Local loopback HTTP proxy (`127.0.0.1`) that fronts remote audio streams for
/// `AVQueuePlayer`. Injects per-source HTTP headers without relying on private
/// `AVURLAsset` options, forwards `Range` / `206 Partial Content` for seeking,
/// and cancels upstream transfers immediately when playback moves on.
nonisolated final class StreamProxyServer: @unchecked Sendable {
    struct Route: Sendable {
        let upstreamURL: URL
        let headers: [String: String]
        let contentType: String?
    }

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var startTask: Task<UInt16, Error>?
        var routes: [String: Route] = [:]
        var routeOrder: [String] = []
        var activeHandlers: [ObjectIdentifier: ProxyConnectionHandler] = [:]
    }

    private static let maxRoutes = 64
    private static let supportedExtensions: Set<String> = [
        "m4a", "mp4", "mp3", "aac", "flac", "wav", "aiff", "caf", "m3u8",
    ]

    private let queue = DispatchQueue(label: "com.limboy.magpie.stream-proxy")
    private let state = OSAllocatedUnfairLock(initialState: State())

    deinit {
        stop()
    }

    /// Registers a resolved stream and returns a local loopback URL for `AVPlayerItem`.
    func register(_ stream: ResolvedStream) async throws -> URL {
        let port = try await ensureStarted()
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let route = Route(
            upstreamURL: stream.url,
            headers: stream.headers,
            contentType: stream.contentType
        )
        state.withLock { state in
            state.routes[token] = route
            state.routeOrder.append(token)
            if state.routeOrder.count > Self.maxRoutes {
                let evicted = state.routeOrder.removeFirst()
                state.routes.removeValue(forKey: evicted)
            }
        }
        let ext = Self.fileExtension(for: stream)
        let path = ext.map { "/\(token).\($0)" } ?? "/\(token)"
        return URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func stop() {
        let (listener, startTask, handlers) = state.withLock { state -> (NWListener?, Task<UInt16, Error>?, [ProxyConnectionHandler]) in
            let listener = state.listener
            let startTask = state.startTask
            let handlers = Array(state.activeHandlers.values)
            state.listener = nil
            state.port = nil
            state.startTask = nil
            state.routes.removeAll()
            state.routeOrder.removeAll()
            state.activeHandlers.removeAll()
            return (listener, startTask, handlers)
        }
        startTask?.cancel()
        listener?.cancel()
        for handler in handlers { handler.cancel() }
    }

    fileprivate func route(forToken token: String) -> Route? {
        state.withLock { $0.routes[token] }
    }

    fileprivate func removeHandler(_ handler: ProxyConnectionHandler) {
        let id = ObjectIdentifier(handler)
        state.withLock { _ = $0.activeHandlers.removeValue(forKey: id) }
    }

    private func ensureStarted() async throws -> UInt16 {
        let task: Task<UInt16, Error> = state.withLock { state in
            if let port = state.port { return Task { port } }
            if let existing = state.startTask { return existing }
            let created = Task { [weak self] () throws -> UInt16 in
                guard let self else { throw CancellationError() }
                do {
                    return try await self.startListener()
                } catch {
                    self.state.withLock { $0.startTask = nil }
                    throw error
                }
            }
            state.startTask = created
            return created
        }
        return try await task.value
    }

    private func startListener() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak self, weak listener] newState in
                switch newState {
                case .ready:
                    let activeListener = listener
                    let boundPort = activeListener?.port?.rawValue
                    let shouldResume = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    guard shouldResume else { return }
                    if let activeListener, let boundPort {
                        self?.state.withLock { state in
                            state.listener = activeListener
                            state.port = boundPort
                            state.startTask = nil
                        }
                        continuation.resume(returning: boundPort)
                    } else {
                        activeListener?.cancel()
                        continuation.resume(throwing: URLError(.cannotOpenFile))
                    }
                case .failed(let error):
                    let activeListener = listener
                    let shouldResume = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    activeListener?.cancel()
                    self?.state.withLock { state in
                        if state.listener === activeListener {
                            state.listener = nil
                            state.port = nil
                        }
                        state.startTask = nil
                    }
                    if shouldResume { continuation.resume(throwing: error) }
                case .cancelled:
                    let shouldResume = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
        }
        return port
    }

    private func accept(_ connection: NWConnection) {
        let handler = ProxyConnectionHandler(connection: connection, server: self, queue: queue)
        let id = ObjectIdentifier(handler)
        state.withLock { $0.activeHandlers[id] = handler }
        handler.start()
    }

    private static func fileExtension(for stream: ResolvedStream) -> String? {
        let urlExt = stream.url.pathExtension.lowercased()
        if supportedExtensions.contains(urlExt) { return urlExt }
        guard let mime = stream.contentType?.lowercased().split(separator: ";").first.map(String.init) else {
            return nil
        }
        switch mime {
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/aac", "audio/aacp": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "application/vnd.apple.mpegurl", "application/x-mpegurl": return "m3u8"
        default: return nil
        }
    }
}

/// Handles a single HTTP/1.1 connection from `AVPlayer` on the proxy's serial queue.
nonisolated private final class ProxyConnectionHandler: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxHeaderBytes = 16 * 1024
    private static let highWaterBytes = 2 * 1024 * 1024
    private static let lowWaterBytes = 512 * 1024
    private static let sensitiveHeaders: Set<String> = ["cookie", "authorization", "referer"]

    private let connection: NWConnection
    private weak var server: StreamProxyServer?
    private let queue: DispatchQueue

    private var requestBuffer = Data()
    private var method = "GET"
    private var routeContentType: String?
    private var upstreamHost: String?
    private var upstreamScheme: String?
    private var session: URLSession?
    private var dataTask: URLSessionDataTask?
    private var sentResponseHeader = false
    private var pendingBytes = 0
    private var isTaskSuspended = false
    private var isClosed = false

    init(connection: NWConnection, server: StreamProxyServer, queue: DispatchQueue) {
        self.connection = connection
        self.server = server
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.cleanup()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receiveRequestHeader()
    }

    func cancel() {
        queue.async { [weak self] in
            self?.cleanup()
        }
    }

    // MARK: Incoming request

    private func receiveRequestHeader() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self, !self.isClosed else { return }
            if let data, !data.isEmpty {
                self.requestBuffer.append(data)
            }
            if let headerEnd = self.requestBuffer.range(of: Data("\r\n\r\n".utf8)) {
                let headerData = self.requestBuffer[..<headerEnd.lowerBound]
                self.handleHeader(headerData)
                return
            }
            if self.requestBuffer.count > Self.maxHeaderBytes {
                self.sendSimpleResponse(status: 431, reason: "Request Header Fields Too Large")
                return
            }
            if isComplete || error != nil {
                self.cleanup()
                return
            }
            self.receiveRequestHeader()
        }
    }

    private func handleHeader(_ headerData: Data) {
        guard let text = String(data: headerData, encoding: .utf8) ?? String(data: headerData, encoding: .isoLatin1) else {
            sendSimpleResponse(status: 400, reason: "Bad Request")
            return
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleResponse(status: 400, reason: "Bad Request")
            return
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendSimpleResponse(status: 400, reason: "Bad Request")
            return
        }
        let httpMethod = String(parts[0]).uppercased()
        guard httpMethod == "GET" || httpMethod == "HEAD" else {
            sendSimpleResponse(status: 405, reason: "Method Not Allowed")
            return
        }
        method = httpMethod

        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget
        let trimmed = pathOnly.hasPrefix("/") ? String(pathOnly.dropFirst()) : pathOnly
        let token = trimmed.split(separator: ".", maxSplits: 1).first.map(String.init) ?? trimmed

        guard let route = server?.route(forToken: token) else {
            sendSimpleResponse(status: 404, reason: "Not Found")
            return
        }

        var clientRange: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "range", !value.isEmpty {
                clientRange = value
            }
        }

        startUpstream(route: route, range: clientRange)
    }

    // MARK: Upstream forwarding

    private func startUpstream(route: StreamProxyServer.Route, range: String?) {
        var request = URLRequest(url: route.upstreamURL)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData

        for (key, value) in route.headers {
            let lower = key.lowercased()
            if lower == "range" || lower == "accept-encoding" || lower == "host" { continue }
            request.setValue(value, forHTTPHeaderField: key)
        }
        // Prevent transparent decompression from invalidating Content-Length / Range offsets.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }

        routeContentType = route.contentType
        upstreamHost = route.upstreamURL.host?.lowercased()
        upstreamScheme = route.upstreamURL.scheme?.lowercased()

        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let delegateQueue = OperationQueue()
        delegateQueue.underlyingQueue = queue
        delegateQueue.maxConcurrentOperationCount = 1

        let session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
        self.session = session
        let task = session.dataTask(with: request)
        self.dataTask = task
        task.resume()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard !isClosed else {
            completionHandler(nil)
            return
        }
        var next = request
        let nextHost = request.url?.host?.lowercased()
        let nextScheme = request.url?.scheme?.lowercased()
        if nextHost != upstreamHost || nextScheme != upstreamScheme {
            for key in (next.allHTTPHeaderFields ?? [:]).keys where Self.sensitiveHeaders.contains(key.lowercased()) {
                next.setValue(nil, forHTTPHeaderField: key)
            }
        }
        completionHandler(next)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard !isClosed else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            sendSimpleResponse(status: 502, reason: "Bad Gateway")
            completionHandler(.cancel)
            return
        }

        let status = http.statusCode
        let reason = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        var headerLines = ["HTTP/1.1 \(status) \(reason)"]

        let forwardNames = ["Content-Type", "Content-Length", "Content-Range", "Accept-Ranges", "ETag", "Last-Modified"]
        var hasContentType = false
        var hasAcceptRanges = false
        for name in forwardNames {
            if let value = http.value(forHTTPHeaderField: name), !value.isEmpty {
                headerLines.append("\(name): \(value)")
                if name == "Content-Type" { hasContentType = true }
                if name == "Accept-Ranges" { hasAcceptRanges = true }
            }
        }
        if !hasContentType {
            let fallback = routeContentType ?? "application/octet-stream"
            headerLines.append("Content-Type: \(fallback)")
        }
        if !hasAcceptRanges, status == 206 {
            headerLines.append("Accept-Ranges: bytes")
        }
        headerLines.append("Connection: close")
        headerLines.append("")
        headerLines.append("")

        let headerBytes = Data(headerLines.joined(separator: "\r\n").utf8)
        sentResponseHeader = true

        if method == "HEAD" {
            connection.send(content: headerBytes, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.cleanup()
            })
            completionHandler(.cancel)
            return
        }

        connection.send(content: headerBytes, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.cleanup() }
        })
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !isClosed, !data.isEmpty else { return }
        let chunkSize = data.count
        pendingBytes += chunkSize
        if pendingBytes >= Self.highWaterBytes, !isTaskSuspended {
            isTaskSuspended = true
            dataTask.suspend()
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.cleanup()
                return
            }
            self.pendingBytes = max(0, self.pendingBytes - chunkSize)
            if self.isTaskSuspended, self.pendingBytes <= Self.lowWaterBytes {
                self.isTaskSuspended = false
                self.dataTask?.resume()
            }
        })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard !isClosed else { return }
        if !sentResponseHeader {
            sendSimpleResponse(status: 502, reason: "Bad Gateway")
            return
        }
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.cleanup()
        })
    }

    // MARK: Helpers

    private func sendSimpleResponse(status: Int, reason: String) {
        guard !isClosed else { return }
        sentResponseHeader = true
        let response = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.cleanup()
        })
    }

    private func cleanup() {
        guard !isClosed else { return }
        isClosed = true
        dataTask?.cancel()
        dataTask = nil
        session?.invalidateAndCancel()
        session = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        server?.removeHandler(self)
    }
}
