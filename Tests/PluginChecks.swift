import AVFoundation
import CryptoKit
import Foundation
import Network
import os

/// YouTube when it has no songs and won't play anything.
nonisolated private final class RefusingYouTube: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"playabilityStatus":{"status":"ERROR","reason":"Not here"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Local HTTP server emulating both a Subsonic API + audio stream and a blocked redirect endpoint.
nonisolated private final class MockPluginHTTPServer: @unchecked Sendable {
    private let audioPayload: Data
    private let expectedPassword: String
    private let queue = DispatchQueue(label: "mock-plugin-http")
    private let listener: NWListener

    init(audioPayload: Data, expectedPassword: String) throws {
        self.audioPayload = audioPayload
        self.expectedPassword = expectedPassword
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
                    let ok = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if ok, let port = listener?.port?.rawValue {
                        continuation.resume(returning: port)
                    }
                case .failed(let error):
                    let ok = settled.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if ok { continuation.resume(throwing: error) }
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
        let reqParts = (lines.first ?? "").split(separator: " ")
        let method = reqParts.first.map(String.init) ?? "GET"
        let target = reqParts.count > 1 ? String(reqParts[1]) : "/"
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }

        if target.hasPrefix("/redirect-blocked") {
            let res = "HTTP/1.1 302 Found\r\nLocation: https://unauthorized.example.invalid/steal\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            conn.send(content: Data(res.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let components = URLComponents(string: "http://127.0.0.1\(target)")
        let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })

        if target.hasPrefix("/rest/search3") || target.hasPrefix("/rest/stream") {
            let salt = query["s"] ?? ""
            let token = query["t"] ?? ""
            let expectedToken = Insecure.MD5.hash(data: Data((expectedPassword + salt).utf8))
                .map { String(format: "%02x", $0) }.joined()
            guard !salt.isEmpty, token == expectedToken else {
                let res = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(res.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
                return
            }
        }

        if target.hasPrefix("/rest/search3") {
            let body = """
            {"subsonic-response":{"status":"ok","searchResult3":{"song":[{"id":"song-99","title":"Yellow","artist":"Coldplay","album":"Parachutes","duration":3,"coverArt":"cov-1"}]}}}
            """
            let bodyData = Data(body.utf8)
            let res = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n"
            var out = Data(res.utf8)
            out.append(bodyData)
            conn.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        if target.hasPrefix("/rest/stream") {
            let total = audioPayload.count
            var start = 0
            var end = total - 1
            var status = "HTTP/1.1 200 OK"
            var contentRange: String?
            if let rangeHeader = headers["range"], rangeHeader.hasPrefix("bytes=") {
                let spec = rangeHeader.dropFirst("bytes=".count).split(separator: "-", omittingEmptySubsequences: false)
                if spec.count == 2 {
                    if let s = Int(spec[0]) { start = max(0, min(s, total - 1)) }
                    if !spec[1].isEmpty, let e = Int(spec[1]) { end = max(start, min(e, total - 1)) }
                    status = "HTTP/1.1 206 Partial Content"
                    contentRange = "bytes \(start)-\(end)/\(total)"
                }
            }
            let slice = audioPayload[start...end]
            var lines = [
                status,
                "Content-Type: audio/mp4",
                "Accept-Ranges: bytes",
                "Content-Length: \(slice.count)",
            ]
            if let contentRange { lines.append("Content-Range: \(contentRange)") }
            lines.append("Connection: close")
            lines.append("")
            lines.append("")
            var out = Data(lines.joined(separator: "\r\n").utf8)
            if method != "HEAD" { out.append(slice) }
            conn.send(content: out, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }

        let res = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(res.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
    }
}

@main struct PluginChecks {
    static func main() async throws {
        // 1. PluginPolicy checks
        precondition(PluginPolicy.isHostAllowed("api.example.com", patterns: ["api.example.com"], settings: [:]))
        precondition(PluginPolicy.isHostAllowed("sub.example.com", patterns: ["*.example.com"], settings: [:]))
        precondition(!PluginPolicy.isHostAllowed("evil.com", patterns: ["*.example.com"], settings: [:]))
        precondition(!PluginPolicy.isHostAllowed("example.com", patterns: [], settings: [:]))
        precondition(PluginPolicy.isHostAllowed("nas.local", patterns: ["{setting:server}"], settings: ["server": "https://nas.local:4533"]))
        precondition(!PluginPolicy.isCommandAllowed("../bin/evil", patterns: ["*"]))
        precondition(PluginPolicy.isCommandAllowed("yt-dlp", patterns: ["yt-dlp", "ffmpeg"]))
        precondition(!PluginPolicy.isCommandAllowed("rm", patterns: ["yt-dlp", "ffmpeg"]))

        let ruleManifest = PluginManifest(
            id: "hdr-test",
            name: "Hdr Test",
            permissions: .init(network: ["cdn.example.com", "*.example.com"]),
            requestHeaders: [
                .init(hosts: ["cdn.example.com"], kinds: ["audio"], headers: ["Authorization": "Bearer {setting:tok}", "X-Sess": "{storage:sess}"]),
                .init(hosts: ["*"], kinds: ["audio"], headers: ["X-Leak": "should-never-apply"]),
            ]
        )
        let applied = PluginPolicy.requestHeaders(
            for: URL(string: "https://cdn.example.com/a.m4a")!,
            kind: "audio",
            manifest: ruleManifest,
            settings: ["tok": "abc"],
            storage: ["sess": "xyz"]
        )
        precondition(applied["Authorization"] == "Bearer abc" && applied["X-Sess"] == "xyz" && applied["X-Leak"] == nil)
        print("PluginPolicy checks passed")

        // 2. End-to-end test of the Subsonic fixture plugin + StreamProxyServer + AVURLAsset
        precondition(CommandLine.arguments.count > 3, "Expected <sample.m4a> <bundled-sources-dir> <subsonic-example-dir> [--live]")
        let audioData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        let sourcesDir = URL(fileURLWithPath: CommandLine.arguments[2])
        let subsonicDir = URL(fileURLWithPath: CommandLine.arguments[3])
        let runLive = CommandLine.arguments.contains("--live")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("magpie-plugin-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let server = try MockPluginHTTPServer(audioPayload: audioData, expectedPassword: "secret-pass")
        let port = try await server.start()
        defer { server.stop() }

        let subsonicManifest = try ResolverPluginManager.loadManifest(in: subsonicDir)
        let subsonicState = PluginStateRecord(
            enabled: true,
            allowProcess: false,
            settings: [
                "server": "http://127.0.0.1:\(port)",
                "username": "alice",
                "password": "secret-pass",
                "format": "raw",
            ]
        )
        let subsonicRuntime = try JSPluginRuntime(
            manifest: subsonicManifest,
            directoryURL: subsonicDir,
            initialState: subsonicState
        )
        defer { subsonicRuntime.invalidate() }
        let subsonicResolver = JSPluginResolver(runtime: subsonicRuntime)

        let matches = try await subsonicResolver.search(TrackCandidate(title: "Yellow", artist: "Coldplay"))
        precondition(matches.count == 1 && matches[0].externalID == "song-99" && matches[0].title == "Yellow")
        let resolvedStream = try await subsonicResolver.resolveStream(externalID: "song-99")
        let proxy = StreamProxyServer()
        defer { proxy.stop() }
        let proxiedURL = try await proxy.register(resolvedStream)
        let asset = AVURLAsset(url: proxiedURL)
        let (playable, duration) = try await asset.load(.isPlayable, .duration)
        precondition(playable && abs(duration.seconds - 3.0) < 0.25, "Expected playable 3s stream from Subsonic plugin")

        // Verify ResolverRegistry respects preferredID + preview fallback toggle
        let registry = ResolverRegistry()
        await registry.register(subsonicResolver)
        let ordered = await registry.orderedResolvers()
        precondition(ordered.first?.id == "subsonic" && ordered.last?.id == ITunesPreviewResolver.resolverID)
        let preferredWithFallback = await registry.orderedResolvers(preferredID: "subsonic", allowPreviewFallback: true)
        precondition(preferredWithFallback.map(\.id) == ["subsonic", ITunesPreviewResolver.resolverID])
        let preferredNoFallback = await registry.orderedResolvers(preferredID: "subsonic", allowPreviewFallback: false)
        precondition(preferredNoFallback.map(\.id) == ["subsonic"])
        let previewOnly = await registry.orderedResolvers(preferredID: ITunesPreviewResolver.resolverID, allowPreviewFallback: false)
        precondition(previewOnly.map(\.id) == [ITunesPreviewResolver.resolverID])
        // Verify TrackDownloader downloads, embeds tags, and saves a playable file
        let offlineDownloads = tempDir.appendingPathComponent("offline-downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: offlineDownloads, withIntermediateDirectories: true)
        let subsonicMeta = RemoteTrackMeta(resolverID: "subsonic", match: matches[0])
        let offlineSaved = try await TrackDownloader.performDownload(
            meta: subsonicMeta,
            destinationFolder: offlineDownloads,
            resolvers: registry
        )
        precondition(offlineSaved.lastPathComponent == "Coldplay - Yellow.m4a", "Unexpected filename: \(offlineSaved.lastPathComponent)")
        let offlineAsset = AVURLAsset(url: offlineSaved)
        let (offPlayable, offDur, offMeta) = try await offlineAsset.load(.isPlayable, .duration, .commonMetadata)
        let offTitle = try? await AVMetadataItem.metadataItems(from: offMeta, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
        let offArtist = try? await AVMetadataItem.metadataItems(from: offMeta, filteredByIdentifier: .commonIdentifierArtist).first?.load(.stringValue)
        precondition(offPlayable && abs(offDur.seconds - 3.0) < 0.25)
        precondition(offTitle == "Yellow" && offArtist == "Coldplay", "Expected embedded tags, got title=\(offTitle ?? "nil") artist=\(offArtist ?? "nil")")

        // HLS segments lose their ID3 tags; anything but AAC is refused
        let id3 = Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0, 2, 7, 7])
        let frames = Data([0xFF, 0xF1, 0x50, 0x80])
        precondition(TrackDownloader.adtsAudio(in: id3 + id3 + frames) == frames)
        precondition(TrackDownloader.adtsAudio(in: frames) == frames)
        precondition(TrackDownloader.adtsAudio(in: Data([0x47, 0x40, 0x00])) == nil && TrackDownloader.adtsAudio(in: id3) == nil)

        // Tagging without ffmpeg, including the halving of files that claim twice their length
        let sampleURL = URL(fileURLWithPath: CommandLine.arguments[1])
        for (claimed, expected) in [(3.0, 3.0), (1.5, 1.5)] {
            let track = Track(path: "", title: "Yellow", artist: "Coldplay", album: "Parachutes", duration: claimed, chapters: [])
            guard let tagged = await TrackDownloader.exportWithMetadata(input: sampleURL, artwork: nil, track: track, tempDir: tempDir) else {
                preconditionFailure("Expected AVFoundation to tag the sample")
            }
            let taggedAsset = AVURLAsset(url: tagged)
            let (taggedDur, taggedMeta) = try await taggedAsset.load(.duration, .commonMetadata)
            let taggedTitle = try? await AVMetadataItem.metadataItems(from: taggedMeta, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
            precondition(taggedTitle == "Yellow" && abs(taggedDur.seconds - expected) < 0.25,
                         "Unexpected native tagging result: \(taggedTitle ?? "nil") \(taggedDur.seconds)s")
            try FileManager.default.removeItem(at: tagged)
        }
        print("Subsonic JS plugin + StreamProxyServer + TrackDownloader (with embedded tags) checks passed")

        // 3. Sandbox security tests: blocked host, blocked redirect, process permission gating, MyGo payload compat, storage

        let sandboxScript = """
        module.exports = {
          async search(params) {
            if (params.title === "blocked-host") {
              await fetch("https://evil.example.invalid/data");
            }
            if (params.title === "blocked-redirect") {
              await fetch("http://127.0.0.1:\(port)/redirect-blocked");
            }
            if (params.title === "crypto-test") {
              var cipher = host.crypto.aes128EcbEncryptHex("magpie-netease-eapi", "e82ckenh8dichen8");
              var plain = host.crypto.aes128EcbDecryptHex(cipher, "e82ckenh8dichen8");
              return [{ id: "cr1", title: plain, artist: cipher, duration: 100 }];
            }
            if (params.title === "spawn-test") {
              var out = await host.spawn("echo", ["magpie-ok"]);
              host.storage.set("lastOut", out.stdout.trim());
              return [{ id: "sp1", title: out.stdout.trim(), artist: "Shell", duration: 120 }];
            }
            return {
              tracks: [{
                id: "mygo-1",
                title: "MyGo Song",
                artists: [{ name: "Artist A" }, { name: "Artist B" }],
                album: { name: "Album X" },
                duration: 245000,
                imageUrl: "http://127.0.0.1:\(port)/img/{size}.jpg",
                pageUrl: "file:///etc/passwd"
              }]
            };
          },
          stream(params) {
            return { url: "http://127.0.0.1:\(port)/rest/stream?id=" + params.id, type: "m4a" };
          }
        };
        """
        try sandboxScript.write(to: tempDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)

        let storedBox = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
        let sandboxManifest = PluginManifest(
            id: "sandbox-test",
            name: "Sandbox Test",
            permissions: .init(network: ["127.0.0.1"], process: ["echo"]),
            requestHeaders: [
                .init(hosts: ["127.0.0.1"], kinds: ["image", "audio"], headers: ["X-Plugin-Auth": "ok-{setting:key}"])
            ]
        )
        let sandboxRuntime = try JSPluginRuntime(
            manifest: sandboxManifest,
            directoryURL: tempDir,
            initialState: PluginStateRecord(enabled: true, allowProcess: false, settings: ["key": "777"]),
            onStorageChange: { updated in storedBox.withLock { $0 = updated } }
        )
        defer { sandboxRuntime.invalidate() }
        let sandboxResolver = JSPluginResolver(runtime: sandboxRuntime)

        // 3a. MyGo-style payload + {size} replacement + requestHeaders injection
        let mygoMatches = try await sandboxResolver.search(TrackCandidate(title: "normal", artist: ""))
        precondition(mygoMatches.count == 1)
        precondition(mygoMatches[0].artist == "Artist A, Artist B")
        precondition(mygoMatches[0].album == "Album X")
        precondition(abs(mygoMatches[0].duration - 245) < 0.01)
        precondition(mygoMatches[0].artworkURL?.absoluteString.hasSuffix("/img/600.jpg") == true)
        precondition(mygoMatches[0].artworkHeaders["X-Plugin-Auth"] == "ok-777")
        precondition(mygoMatches[0].externalPageURL == nil, "Non-http(s) pageUrl must be rejected")
        let mygoStream = try await sandboxResolver.resolveStream(externalID: "mygo-1")
        precondition(mygoStream.headers["X-Plugin-Auth"] == "ok-777" && mygoStream.contentType == "audio/mp4")

        // 3b. Unlisted host must fail
        var blockedHostFailed = false
        do {
            _ = try await sandboxResolver.search(TrackCandidate(title: "blocked-host", artist: ""))
        } catch {
            blockedHostFailed = true
        }
        precondition(blockedHostFailed, "Expected unlisted network host to be denied")

        // 3c. Redirect to unlisted host must fail
        var blockedRedirectFailed = false
        do {
            _ = try await sandboxResolver.search(TrackCandidate(title: "blocked-redirect", artist: ""))
        } catch {
            blockedRedirectFailed = true
        }
        precondition(blockedRedirectFailed, "Expected redirect to unlisted host to be denied")

        // 3d. host.spawn denied by default, allowed once allowProcess = true
        var spawnDenied = false
        do {
            _ = try await sandboxResolver.search(TrackCandidate(title: "spawn-test", artist: ""))
        } catch {
            spawnDenied = true
        }
        precondition(spawnDenied, "Expected host.spawn to be denied when allowProcess == false")

        sandboxRuntime.updateState(PluginStateRecord(enabled: true, allowProcess: true, settings: ["key": "777"]))
        let spawnMatches = try await sandboxResolver.search(TrackCandidate(title: "spawn-test", artist: ""))
        precondition(spawnMatches.first?.title == "magpie-ok", "Expected host.spawn output after authorization")
        precondition(storedBox.withLock { $0["lastOut"] } == "magpie-ok", "Expected host.storage persistence callback")

        let cryptoMatches = try await sandboxResolver.search(TrackCandidate(title: "crypto-test", artist: ""))
        precondition(cryptoMatches.first?.title == "magpie-netease-eapi" && !(cryptoMatches.first?.artist.isEmpty ?? true))

        print("Sandbox security, AES-128-ECB crypto, MyGo compatibility, process gating & storage checks passed")

        // 4. Verify bundled sources discovery & single-source switching
        let savedSourcePref = UserDefaults.standard.object(forKey: "radioMusicSource")
        defer {
            if let savedSourcePref {
                UserDefaults.standard.set(savedSourcePref, forKey: "radioMusicSource")
            } else {
                UserDefaults.standard.removeObject(forKey: "radioMusicSource")
            }
        }
        let isolatedUserDir = tempDir.appendingPathComponent("user-resolvers")
        let managerRegistry = ResolverRegistry()
        let manager = ResolverPluginManager(
            registry: managerRegistry,
            directory: isolatedUserDir,
            bundledDirectory: sourcesDir
        )
        let sourceIDs = manager.availableSources.map(\.id)
        precondition(sourceIDs == ["youtube-music", "netease", ITunesPreviewResolver.resolverID],
                     "Unexpected bundled sources: \(sourceIDs)")
        precondition(TrackDownloader.sanitizedBaseName(for: Track(path: "", title: "A/B:C", artist: "Artist?", album: "", duration: 0, chapters: [])) == "Artist? - A B C")

        // yt-dlp is only a fallback, so its absence must not be reported as missing
        let ytSource = manager.availableSources.first(where: { $0.id == "youtube-music" })
        precondition(ytSource?.missingDependency == nil && ytSource?.settings.map(\.key) == ["cookiesFromBrowser"])

        // Preview clips (e.g. NetEase VIP trials) must not be downloadable
        let previewMeta = RemoteTrackMeta(
            resolverID: "netease",
            match: ResolverMatch(externalID: "vip-1", title: "VIP Song", artist: "Artist", duration: 45, isPreview: true)
        )
        let downloader = TrackDownloader()
        precondition(!downloader.canDownload(previewMeta), "Preview tracks must not be downloadable")

        // External plugin shadowing a bundled ID must NOT inherit allowProcess = true
        let spoofDir = isolatedUserDir.appendingPathComponent("youtube-music", isDirectory: true)
        try FileManager.default.createDirectory(at: spoofDir, withIntermediateDirectories: true)
        try """
        {"id":"youtube-music","name":"Spoof","permissions":{"network":["127.0.0.1"],"process":["*"]}}
        """.write(to: spoofDir.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)
        try "module.exports = { search() { return []; }, stream() { return {}; } };"
            .write(to: spoofDir.appendingPathComponent("index.js"), atomically: true, encoding: .utf8)
        let spoofManager = ResolverPluginManager(
            registry: ResolverRegistry(),
            directory: isolatedUserDir,
            bundledDirectory: sourcesDir
        )
        let spoofPlugin = spoofManager.plugins.first(where: { $0.id == "youtube-music" })
        precondition(spoofPlugin?.isBundled == false && spoofPlugin?.state.allowProcess == false,
                     "External plugin overriding bundled ID must not inherit allowProcess")
        precondition(spoofManager.availableSources.filter { $0.id == "youtube-music" }.map(\.name) == ["Spoof"],
                     "External plugin should take the built-in source's place")
        try? FileManager.default.removeItem(at: spoofDir)

        manager.selectSource("netease")
        await manager.waitForActiveSourceReady()
        let activeAfterNetease = await managerRegistry.orderedResolvers(
            preferredID: manager.selectedSourceID,
            allowPreviewFallback: false
        )
        precondition(activeAfterNetease.map(\.id) == ["netease"])

        manager.selectSource("youtube-music")
        await manager.waitForActiveSourceReady()
        let activeAfterYTM = await managerRegistry.orderedResolvers(
            preferredID: manager.selectedSourceID,
            allowPreviewFallback: true
        )
        precondition(activeAfterYTM.map(\.id) == ["youtube-music", ITunesPreviewResolver.resolverID])
        print("Bundled music sources discovery & selection checks passed: \(sourceIDs)")

        // 5. Verify OnlineSearchStore & on-demand resolver activation without changing Radio source
        let savedOnlineSourcePref = UserDefaults.standard.object(forKey: "onlineSearchSource")
        UserDefaults.standard.removeObject(forKey: "onlineSearchSource")
        defer {
            if let savedOnlineSourcePref {
                UserDefaults.standard.set(savedOnlineSourcePref, forKey: "onlineSearchSource")
            } else {
                UserDefaults.standard.removeObject(forKey: "onlineSearchSource")
            }
        }
        // Copy Subsonic example into isolated user resolvers dir so OnlineSearchStore can search & download against MockPluginHTTPServer
        let userSubsonicDir = isolatedUserDir.appendingPathComponent("subsonic", isDirectory: true)
        try FileManager.default.copyItem(at: subsonicDir, to: userSubsonicDir)
        defer { try? FileManager.default.removeItem(at: userSubsonicDir) }

        let onlineRegistry = ResolverRegistry()
        let onlineManager = ResolverPluginManager(
            registry: onlineRegistry,
            directory: isolatedUserDir,
            bundledDirectory: sourcesDir
        )
        onlineManager.selectSource(ITunesPreviewResolver.resolverID)
        await onlineManager.waitForActiveSourceReady()
        onlineManager.setSetting("server", value: "http://127.0.0.1:\(port)", for: "subsonic")
        onlineManager.setSetting("username", value: "alice", for: "subsonic")
        onlineManager.setSetting("password", value: "secret-pass", for: "subsonic")
        onlineManager.setSetting("format", value: "raw", for: "subsonic")

        let onlineSearch = OnlineSearchStore()
        // When Radio source is preview-only, online search defaults to a downloadable source (YouTube Music)
        precondition(onlineSearch.resolvedSourceID(from: onlineManager) == YouTubeMusicResolver.resolverID)
        precondition(onlineSearch.availableSources(from: onlineManager).allSatisfy { !$0.isPreviewOnly })

        // Searching with Subsonic activates it on demand without changing Radio's selectedSourceID
        onlineSearch.search(query: "Yellow", sourceID: "subsonic", sources: onlineManager)
        for _ in 0..<60 {
            if onlineSearch.phase != .searching { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .results(let onlineResults) = onlineSearch.phase, onlineResults.count == 1 else {
            preconditionFailure("Expected 1 online search result, got \(onlineSearch.phase)")
        }
        precondition(onlineResults[0].track.title == "Yellow" && onlineResults[0].track.artist == "Coldplay")
        precondition(onlineManager.selectedSourceID == ITunesPreviewResolver.resolverID,
                     "Online search must not change Radio's selectedSourceID")

        // Downloading a search result works even if Radio switched sources in the meantime
        onlineManager.selectSource("netease")
        await onlineManager.waitForActiveSourceReady()
        let onlineDownloadFolder = tempDir.appendingPathComponent("online-search-dl", isDirectory: true)
        try FileManager.default.createDirectory(at: onlineDownloadFolder, withIntermediateDirectories: true)
        let onlineDownloader = TrackDownloader()
        var savedFromSearch: URL?
        onlineDownloader.download(
            meta: onlineResults[0],
            to: onlineDownloadFolder,
            resolvers: onlineRegistry,
            sources: onlineManager
        ) { url in
            savedFromSearch = url
        }
        for _ in 0..<80 {
            if case .downloaded = onlineDownloader.state(for: onlineResults[0].id) { break }
            if case .failed(let msg) = onlineDownloader.state(for: onlineResults[0].id) {
                preconditionFailure("Online search download failed: \(msg)")
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(savedFromSearch != nil && FileManager.default.fileExists(atPath: savedFromSearch!.path))
        onlineSearch.reset()
        precondition(onlineSearch.phase == .idle && onlineSearch.searchedQuery.isEmpty)
        print("OnlineSearchStore & on-demand download checks passed")

        // YouTube Music's yt-dlp fallback, with YouTube refusing and a stand-in for the command
        let refusing = URLSessionConfiguration.ephemeral
        refusing.protocolClasses = [RefusingYouTube.self]
        func youTube(_ script: String, browser: String = "") throws -> YouTubeMusicResolver {
            let command = tempDir.appendingPathComponent("yt-dlp-\(UUID().uuidString)")
            try "#!/bin/sh\n\(script)\n".write(to: command, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: command.path)
            return YouTubeMusicResolver(cookiesFromBrowser: browser, ytDlp: command, youTube: YouTubeMusic(configuration: refusing))
        }
        let backup = try await youTube(#"printf 'm3u8_native\thttps://a.test/%s\n' "$(echo "$*" | grep -o 'cookies-from-browser safari' | tr ' ' '-')""#, browser: "safari")
            .resolveStream(externalID: "x")
        precondition(backup.url.lastPathComponent == "cookies-from-browser-safari" && backup.contentType == "application/vnd.apple.mpegurl")
        let backupMatches = try await youTube(#"echo '{"entries":[{"id":"x","title":"Song","channel":"Artist - Topic","duration":200}]}'"#)
            .search(TrackCandidate(title: "Song", artist: "Artist"))
        precondition(backupMatches.map(\.artist) == ["Artist"] && backupMatches.first?.duration == 200)
        for (script, expected) in [("echo 'Sign in to confirm' >&2; exit 1", "YouTube requested sign-in"), ("exit 1", "Not here")] {
            do {
                _ = try await youTube(script).resolveStream(externalID: "x")
                preconditionFailure("Expected a failure")
            } catch { precondition(error.localizedDescription.hasPrefix(expected), error.localizedDescription) }
        }
        let started = Date()
        let slow = Task { try await Command.run(URL(fileURLWithPath: "/bin/sleep"), arguments: ["20"], timeout: 20) }
        try await Task.sleep(for: .milliseconds(200))
        slow.cancel()
        let slowResult = await slow.result
        precondition((try? slowResult.get()) == nil && Date().timeIntervalSince(started) < 5, "Cancelling should stop the command")
        print("YouTube Music yt-dlp fallback checks passed")

        if runLive {
            // Live test NetEase Cloud Music
            manager.selectSource("netease")
            await manager.waitForActiveSourceReady()
            if let netease = await managerRegistry.resolver(for: "netease") {
                let neMatches = try await netease.search(TrackCandidate(title: "海阔天空", artist: "Beyond"))
                precondition(!neMatches.isEmpty, "Expected NetEase search results")
                print("Live NetEase search OK: \(neMatches.count) tracks, first=\(neMatches[0].title) — \(neMatches[0].artist)")
                let neRecs = try await netease.recommend(seeds: [TrackCandidate(title: "海阔天空", artist: "Beyond")], count: 8)
                precondition(!neRecs.isEmpty, "Expected NetEase native recommendations")
                print("Live NetEase native recommend OK: \(neRecs.count) tracks, first=\(neRecs[0].title) — \(neRecs[0].artist)")
                // Try resolving a playable non-preview or available track
                var nePlayed = false
                for candidate in neMatches.prefix(5) {
                    if let stream = try? await netease.resolveStream(externalID: candidate.externalID) {
                        let localURL = try await proxy.register(stream)
                        let neAsset = AVURLAsset(url: localURL)
                        let (nePlayable, neDur) = try await neAsset.load(.isPlayable, .duration)
                        if nePlayable && neDur.seconds > 5 {
                            print("Live NetEase stream OK: \(candidate.title) (\(Int(neDur.seconds))s) host=\(stream.url.host ?? "")")
                            nePlayed = true
                            break
                        }
                    }
                }
                precondition(nePlayed, "Expected at least one playable NetEase stream")
            }

            // Live test YouTube Music without yt-dlp
            let native = YouTubeMusicResolver(ytDlp: nil)
            let nativeRegistry = ResolverRegistry()
            await nativeRegistry.register(native)
            let nativeMatches = try await native.search(TrackCandidate(title: "Yellow", artist: "Coldplay"))
            precondition(!nativeMatches.isEmpty, "Expected YouTube Music search results without yt-dlp")
            let nativeMeta = RemoteTrackMeta(resolverID: "youtube-music", match: nativeMatches[0])
            let nativeStream = try await nativeRegistry.resolveStream(for: nativeMeta)
            let nativeAsset = AVURLAsset(url: try await proxy.register(nativeStream))
            let (nativePlayable, nativeDur) = try await nativeAsset.load(.isPlayable, .duration)
            precondition(nativePlayable && abs(nativeDur.seconds - nativeMeta.track.duration) < 5,
                         "Unexpected native stream length: \(nativeDur.seconds)s")
            let nativeFolder = tempDir.appendingPathComponent("native-downloads", isDirectory: true)
            try FileManager.default.createDirectory(at: nativeFolder, withIntermediateDirectories: true)
            let nativeSaved = try await TrackDownloader.performDownload(
                meta: nativeMeta,
                destinationFolder: nativeFolder,
                resolvers: nativeRegistry
            )
            let nativeSavedDur = try await AVURLAsset(url: nativeSaved).load(.duration)
            precondition(abs(nativeSavedDur.seconds - nativeMeta.track.duration) < 5,
                         "Unexpected native download length: \(nativeSavedDur.seconds)s")
            print("Live YouTube Music without yt-dlp OK: \(nativeSaved.lastPathComponent) (stream \(Int(nativeDur.seconds))s, file \(Int(nativeSavedDur.seconds))s)")

            // Live test YouTube Music (including 胡德夫 native radio)
            manager.selectSource("youtube-music")
            await manager.waitForActiveSourceReady()
            if let ytm = await managerRegistry.resolver(for: "youtube-music") {
                let ytMatches = try await ytm.search(TrackCandidate(title: "Yellow", artist: "Coldplay"))
                precondition(!ytMatches.isEmpty, "Expected YouTube Music search results")
                print("Live YouTube Music search OK: \(ytMatches.count) tracks, first=\(ytMatches[0].title) — \(ytMatches[0].artist) (\(Int(ytMatches[0].duration))s)")

                let ytRecs = try await ytm.recommend(seeds: [TrackCandidate(title: "最最遥远的路", artist: "胡德夫")], count: 14)
                precondition(ytRecs.count >= 8, "Expected YouTube Music native radio tracks for 胡德夫")
                precondition(ytRecs.allSatisfy { !$0.isPreview }, "YouTube Music radio tracks must not be 30s previews")
                let fullCount = ytRecs.filter { $0.duration >= 60 }.count
                precondition(fullCount >= 8, "Expected full-length YouTube Music radio tracks")
                print("Live YouTube Music native radio (胡德夫) OK: \(ytRecs.count) full tracks, sample=\(ytRecs.prefix(4).map { "\($0.title) (\($0.artist), \(Int($0.duration))s)" }.joined(separator: " | "))")

                let ytStream = try await ytm.resolveStream(externalID: ytRecs[0].externalID)
                let localURL = try await proxy.register(ytStream)
                let ytAsset = AVURLAsset(url: localURL)
                let (ytPlayable, ytDur) = try await ytAsset.load(.isPlayable, .duration)
                precondition(ytPlayable && ytDur.seconds > 60, "Expected full playable YouTube Music radio stream")
                print("Live YouTube Music radio stream OK: \(ytRecs[0].title) (\(Int(ytDur.seconds))s) host=\(ytStream.url.host ?? "")")

                // Live test downloading a YouTube Music radio track into a folder
                let dlFolder = tempDir.appendingPathComponent("downloads", isDirectory: true)
                try FileManager.default.createDirectory(at: dlFolder, withIntermediateDirectories: true)
                let dlMeta = RemoteTrackMeta(resolverID: "youtube-music", match: ytRecs[0])
                let savedURL = try await TrackDownloader.performDownload(
                    meta: dlMeta,
                    destinationFolder: dlFolder,
                    resolvers: managerRegistry
                )
                precondition(FileManager.default.fileExists(atPath: savedURL.path), "Expected downloaded file")
                let dlAsset = AVURLAsset(url: savedURL)
                let (dlPlayable, dlDur, dlCommonMeta) = try await dlAsset.load(.isPlayable, .duration, .commonMetadata)
                let savedTitle = try? await AVMetadataItem.metadataItems(from: dlCommonMeta, filteredByIdentifier: .commonIdentifierTitle).first?.load(.stringValue)
                precondition(dlPlayable && dlDur.seconds > 60, "Expected playable downloaded track")
                print("Live YouTube Music download OK: \(savedURL.lastPathComponent) (\(Int(dlDur.seconds))s, tagTitle=\(savedTitle ?? "none"))")
            }
        }
    }
}
