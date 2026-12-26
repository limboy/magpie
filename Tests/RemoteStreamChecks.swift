import AVFoundation
import Foundation
import Network
import os

private actor MockResolver: TrackResolver {
    let id = "mock"
    let displayName = "Mock"
    var resolveCount = 0
    var ttl: TimeInterval = 60

    func setTTL(_ value: TimeInterval) { ttl = value }

    func search(_ candidate: TrackCandidate) async throws -> [ResolverMatch] {
        [ResolverMatch(externalID: "abc/1#2", title: candidate.title, artist: candidate.artist, duration: 3)]
    }

    func resolveStream(externalID: String) async throws -> ResolvedStream {
        resolveCount += 1
        return ResolvedStream(
            url: URL(string: "http://127.0.0.1/track/\(resolveCount).m4a")!,
            headers: ["X-Resolve-Count": "\(resolveCount)"],
            contentType: "audio/mp4",
            expiresAt: Date().addingTimeInterval(ttl)
        )
    }
}

/// Minimal local HTTP server that checks injected headers and serves Range requests.
nonisolated private final class MockUpstreamServer: @unchecked Sendable {
    private let payload: Data
    private let requiredHeader: (String, String)
    private let queue = DispatchQueue(label: "mock-upstream")
    private let listener: NWListener
    private let receivedHeaders = OSAllocatedUnfairLock(initialState: [[String: String]]())

    init(payload: Data, requiredHeader: (String, String)) throws {
        self.payload = payload
        self.requiredHeader = requiredHeader
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    let shouldResume = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume, let port = listener?.port?.rawValue {
                        continuation.resume(returning: port)
                    }
                case .failed(let error):
                    let shouldResume = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { continuation.resume(throwing: error) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            listener.start(queue: queue)
        }
    }

    func stop() { listener.cancel() }

    func recordedHeaders() -> [[String: String]] {
        receivedHeaders.withLock { $0 }
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        readMore(conn, buffer: Data())
    }

    private func readMore(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var next = buffer
            if let data { next.append(data) }
            if let range = next.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: next[..<range.lowerBound], on: conn)
                return
            }
            if isComplete || error != nil {
                conn.cancel()
                return
            }
            self.readMore(conn, buffer: next)
        }
    }

    private func respond(to headerData: Data, on conn: NWConnection) {
        let text = String(data: headerData, encoding: .utf8) ?? ""
        let lines = text.components(separatedBy: "\r\n")
        let method = lines.first?.split(separator: " ").first.map(String.init) ?? "GET"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let snapshot = headers
        receivedHeaders.withLock { $0.append(snapshot) }

        if headers[requiredHeader.0.lowercased()] != requiredHeader.1 {
            let res = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(res.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let total = payload.count
        var start = 0
        var end = total - 1
        var statusLine = "HTTP/1.1 200 OK"
        var contentRange: String?

        if let rangeHeader = headers["range"], rangeHeader.hasPrefix("bytes=") {
            let spec = rangeHeader.dropFirst("bytes=".count)
            let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 2 {
                if let s = Int(parts[0]) { start = max(0, min(s, total - 1)) }
                if !parts[1].isEmpty, let e = Int(parts[1]) { end = max(start, min(e, total - 1)) }
                statusLine = "HTTP/1.1 206 Partial Content"
                contentRange = "bytes \(start)-\(end)/\(total)"
            }
        }

        let slice = payload[start...end]
        var responseHeaders = [
            statusLine,
            "Content-Type: audio/mp4",
            "Accept-Ranges: bytes",
            "Content-Length: \(slice.count)",
        ]
        if let contentRange { responseHeaders.append("Content-Range: \(contentRange)") }
        responseHeaders.append("Connection: close")
        responseHeaders.append("")
        responseHeaders.append("")

        var out = Data(responseHeaders.joined(separator: "\r\n").utf8)
        if method != "HEAD" { out.append(slice) }
        conn.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

@main struct RemoteStreamChecks {
    static func main() async throws {
        // 1. RemoteTrackID encoding/decoding
        let rawID = "album/123#part?x=1 2"
        let uri = RemoteTrackID.make(resolverID: "itunes-preview", externalID: rawID)
        precondition(RemoteTrackID.isRemote(uri))
        precondition(!RemoteTrackID.isRemote("/Users/test/song.m4a"))
        precondition(!RemoteTrackID.isRemote("/Users/test/book.m4b#2"))
        let parsed = RemoteTrackID.parse(uri)
        precondition(parsed?.resolverID == "itunes-preview" && parsed?.externalID == rawID, "Round-trip failed: \(String(describing: parsed))")
        precondition(RemoteTrackID.parse("remote://only-resolver") == nil)
        precondition(RemoteTrackID.parse("remote:///empty-resolver") == nil)
        print("RemoteTrackID checks passed")

        // 2. EphemeralTrackStore lifecycle
        await MainActor.run {
            let store = EphemeralTrackStore()
            let m1 = RemoteTrackMeta(resolverID: "mock", match: ResolverMatch(externalID: "1", title: "One", artist: "A", duration: 30))
            let m2 = RemoteTrackMeta(resolverID: "mock", match: ResolverMatch(externalID: "2", title: "Two", artist: "B", duration: 30))
            store.register([m1, m2])
            precondition(store.track(for: m1.id)?.title == "One")
            precondition(store.meta(for: m2.id)?.externalID == "2")
            store.prune(keeping: [m1.id])
            precondition(store.meta(for: m1.id) != nil && store.meta(for: m2.id) == nil)
            store.clear()
            precondition(store.items.isEmpty)
        }
        print("EphemeralTrackStore checks passed")

        // 3. ResolverRegistry caching, TTL expiry & forceRefresh
        let mock = MockResolver()
        let registry = ResolverRegistry()
        await registry.register(mock)
        let meta = RemoteTrackMeta(resolverID: "mock", match: ResolverMatch(externalID: "x", title: "T", artist: "A"))
        let s1 = try await registry.resolveStream(for: meta)
        let s2 = try await registry.resolveStream(for: meta)
        let c1 = await mock.resolveCount
        precondition(s1.url == s2.url && c1 == 1, "Expected cached stream reuse")
        let s3 = try await registry.resolveStream(for: meta, forceRefresh: true)
        let c2 = await mock.resolveCount
        precondition(s3.url != s1.url && c2 == 2, "Expected forceRefresh to bypass cache")
        await mock.setTTL(-5)
        let s4 = try await registry.resolveStream(for: meta, forceRefresh: true)
        let s5 = try await registry.resolveStream(for: meta)
        let c4 = await mock.resolveCount
        precondition(s4.url != s5.url && c4 == 4, "Expected expired stream to re-resolve")
        print("ResolverRegistry caching & refresh checks passed")

        // 4. StreamProxyServer Range forwarding, header injection & AVFoundation playback verification
        precondition(CommandLine.arguments.count > 1, "Expected path to fixture .m4a")
        let fixtureData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let upstream = try MockUpstreamServer(payload: fixtureData, requiredHeader: ("X-Magpie-Secret", "token-42"))
        let upstreamPort = try await upstream.start()
        defer { upstream.stop() }

        let proxy = StreamProxyServer()
        defer { proxy.stop() }

        let stream = ResolvedStream(
            url: URL(string: "http://127.0.0.1:\(upstreamPort)/sample.m4a")!,
            headers: ["X-Magpie-Secret": "token-42", "Referer": "https://example.test/"],
            contentType: "audio/mp4"
        )
        let proxiedURL = try await proxy.register(stream)
        precondition(proxiedURL.host == "127.0.0.1" && proxiedURL.pathExtension == "m4a")

        // 4a. Unknown token returns 404
        let missingURL = URL(string: "http://127.0.0.1:\(proxiedURL.port!)/doesnotexist.m4a")!
        let (_, missingResp) = try await URLSession.shared.data(from: missingURL)
        precondition((missingResp as? HTTPURLResponse)?.statusCode == 404)

        // 4b. HEAD check
        var headReq = URLRequest(url: proxiedURL)
        headReq.httpMethod = "HEAD"
        let (headBody, headResp) = try await URLSession.shared.data(for: headReq)
        let headHTTP = headResp as! HTTPURLResponse
        precondition(headHTTP.statusCode == 200 && headBody.isEmpty)
        precondition(Int(headHTTP.value(forHTTPHeaderField: "Content-Length") ?? "") == fixtureData.count)

        // 4c. Range 206 check
        var rangeReq = URLRequest(url: proxiedURL)
        rangeReq.setValue("bytes=16-63", forHTTPHeaderField: "Range")
        let (rangeBody, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        let rangeHTTP = rangeResp as! HTTPURLResponse
        precondition(rangeHTTP.statusCode == 206)
        precondition(rangeBody == fixtureData[16...63], "Proxied range slice mismatch")
        precondition(rangeHTTP.value(forHTTPHeaderField: "Content-Range") == "bytes 16-63/\(fixtureData.count)")

        // 4d. Full GET check
        let (fullBody, fullResp) = try await URLSession.shared.data(from: proxiedURL)
        precondition((fullResp as? HTTPURLResponse)?.statusCode == 200)
        precondition(fullBody == fixtureData, "Proxied full body mismatch")

        // 4e. Verify AVURLAsset loads playable audio + accurate duration through the proxy
        let asset = AVURLAsset(url: proxiedURL)
        let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)
        precondition(isPlayable, "AVURLAsset should be playable via StreamProxyServer")
        precondition(abs(duration.seconds - 3.0) < 0.25, "Expected ~3s duration, got \(duration.seconds)")

        let headersSeen = upstream.recordedHeaders()
        precondition(!headersSeen.isEmpty && headersSeen.allSatisfy { $0["x-magpie-secret"] == "token-42" })
        print("StreamProxyServer + AVFoundation checks passed (\(headersSeen.count) upstream requests)")

        // 5. Optional live iTunes preview smoke test
        if CommandLine.arguments.contains("--live") {
            let itunes = ITunesPreviewResolver()
            let seed = Track(path: "/seed.mp3", title: "Yellow", artist: "Coldplay", album: "Parachutes", duration: 266, chapters: [])
            let metas = try await itunes.relatedPreviews(for: seed, limit: 3)
            precondition(!metas.isEmpty, "Expected iTunes previews for Coldplay")
            let liveStream = try await itunes.resolveStream(externalID: metas[0].externalID)
            let liveProxyURL = try await proxy.register(liveStream)
            let liveAsset = AVURLAsset(url: liveProxyURL)
            let (livePlayable, liveDuration) = try await liveAsset.load(.isPlayable, .duration)
            precondition(livePlayable && liveDuration.seconds > 20 && liveDuration.seconds < 35,
                         "Unexpected live preview asset: playable=\(livePlayable) duration=\(liveDuration.seconds)")
            print("Live iTunes preview check passed: \(metas[0].track.title) — \(metas[0].track.artist) (\(Int(liveDuration.seconds.rounded()))s)")
        }
    }
}
