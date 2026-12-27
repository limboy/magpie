import Foundation

/// A song as YouTube Music describes it.
nonisolated struct YouTubeSong: Hashable, Sendable {
    let videoID: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let artwork: URL?
}

/// Keyless YouTube Music client behind Radio: finds a song, asks for the station built around it,
/// and turns a video ID into something AVPlayer can play.
///
/// Recommendations come from the web player's "start radio" playlist (`RDAMVM<videoID>`). Streams come
/// from the player API asked as YouTube's visionOS app, whose URLs need no JavaScript deciphering.
actor YouTubeMusic {
    static let shared = YouTubeMusic()

    nonisolated struct Stream: Sendable {
        let url: URL
        /// A plain m4a rather than HLS. AVPlayer reports twice the real length for these.
        let isProgressive: Bool
        let expires: Date
        /// The same audio as a file, for downloading.
        let file: File?
    }

    nonisolated struct File: Sendable {
        let url: URL
        let size: Int64

        /// YouTube slows downloads to a crawl unless they ask for a range of at most about 10 MB,
        /// so a long song comes in several parts.
        var parts: [URL] {
            let length: Int64 = 8 << 20
            return stride(from: 0, to: size, by: Int(length)).compactMap { start in
                URL(string: url.absoluteString + "&range=\(start)-\(min(start + length, size) - 1)")
            }
        }
    }

    nonisolated enum Failure: LocalizedError {
        case badResponse
        /// YouTube wants proof of a human. It passes by itself, usually within seconds.
        case botCheck
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .badResponse: "YouTube Music didn’t respond as expected."
            case .botCheck: "YouTube is turning requests away right now. Try again in a moment."
            case .unavailable(let reason): reason
            }
        }
    }

    /// Ties the player API to an earlier visit; without it YouTube asks to sign in.
    private var visitor: String?
    private var streams: [String: Task<Stream, Error>] = [:]

    private let session: URLSession

    /// Without cookies, so requests carry only the visitor they were given.
    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration)
    }

    // MARK: Songs

    func search(_ query: String) async throws -> [YouTubeSong] {
        let body = try await music("search", [
            "query": query,
            "params": "EgWKAQIIAWoKEAkQBRAKEAMQBA==",   // songs only
        ], chinese: Self.hasCJK(query))

        var songs: [YouTubeSong] = []
        Self.walk(body) { key, node in
            guard key == "musicResponsiveListItemRenderer" else { return true }
            if let song = Self.searchResult(node), !songs.contains(where: { $0.videoID == song.videoID }) {
                songs.append(song)
            }
            return false
        }
        return Array(songs.prefix(10))
    }

    /// The best match for a song.
    func find(title: String, artist: String) async throws -> YouTubeSong? {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = [artist, title].filter { !$0.isEmpty }.joined(separator: " ")
        guard !query.isEmpty else { return nil }
        var songs = try await search(query)
        if songs.isEmpty, !artist.isEmpty, !title.isEmpty { songs = try await search(title) }
        return Self.bestMatch(in: songs, title: title, artist: artist)
    }

    /// Prefers a song with the same title over the top hit, unless it's someone else's: a cover, say. The
    /// top hit tells who the artist is when the names can't be compared, like "宇多田ヒカル" and "Hikaru Utada".
    static nonisolated func bestMatch(in songs: [YouTubeSong], title: String, artist: String) -> YouTubeSong? {
        guard let top = songs.first else { return nil }
        let wanted = SongMatcher.title(title)
        let named = songs.prefix(5).filter { SongMatcher.title($0.title) == wanted }
        if artist.isEmpty { return named.first ?? top }
        return named.first { SongMatcher.sameArtist($0.artist, 0, artist, 0) }
            ?? named.first { SongMatcher.sameArtist($0.artist, 0, top.artist, 0) }
            ?? top
    }

    /// A song to build a station around. Looked up when its `videoID` isn't known.
    nonisolated struct Seed: Sendable {
        let title: String
        let artist: String
        var videoID: String?
    }

    /// Stations for each seed, interleaved, without the seeds. Fails only if none of them could be loaded.
    func stations(for seeds: [Seed]) async throws -> [YouTubeSong] {
        typealias Station = (seed: String, songs: [YouTubeSong])
        let results = await withTaskGroup(of: (Int, Result<Station?, Error>).self) { group in
            for (i, seed) in seeds.enumerated() {
                group.addTask {
                    do { return (i, .success(try await self.station(for: seed))) } catch { return (i, .failure(error)) }
                }
            }
            var results: [Int: Result<Station?, Error>] = [:]
            for await (i, result) in group { results[i] = result }
            return results
        }
        let ordered = seeds.indices.compactMap { results[$0] }
        let loaded = ordered.compactMap { try? $0.get() }
        if loaded.isEmpty, case .failure(let error)? = ordered.first { throw error }

        var seen = Set(loaded.map(\.seed))
        let longest = loaded.map(\.songs.count).max() ?? 0
        return (0..<longest)
            .flatMap { i in loaded.compactMap { $0.songs.indices.contains(i) ? $0.songs[i] : nil } }
            .filter { seen.insert($0.videoID).inserted }
    }

    private func station(for seed: Seed) async throws -> (seed: String, songs: [YouTubeSong])? {
        var videoID = seed.videoID
        if videoID == nil { videoID = try await find(title: seed.title, artist: seed.artist)?.videoID }
        guard let videoID else { return nil }
        return (videoID, try await station(for: videoID, chinese: Self.hasCJK(seed.title + seed.artist)))
    }

    /// The station YouTube Music would play after this song.
    private func station(for videoID: String, chinese: Bool) async throws -> [YouTubeSong] {
        let body = try await music("next", [
            "videoId": videoID,
            "playlistId": "RDAMVM\(videoID)",
            "isAudioOnly": true,
        ], chinese: chinese)

        var songs: [YouTubeSong] = []
        func collect(_ node: Any) {
            Self.walk(node) { key, node in
                switch key {
                case "playlistPanelVideoWrapperRenderer":
                    // Holds the song and its music video; the first is the one to play.
                    if let primary = node["primaryRenderer"] { collect(primary) }
                    return false
                case "playlistPanelVideoRenderer":
                    if let song = Self.stationSong(node) { songs.append(song) }
                    return false
                default:
                    return true
                }
            }
        }
        collect(body)
        return songs
    }

    // MARK: Streams

    /// Playable audio for a video. Cached until shortly before YouTube expires it, so the next
    /// track can be looked up ahead of time.
    func stream(for videoID: String) async throws -> Stream {
        if let task = streams[videoID] {
            if let stream = try? await task.value, stream.expires > .now { return stream }
            if streams[videoID] == task { streams[videoID] = nil }
        }
        if let task = streams[videoID] { return try await task.value }
        let task = Task { try await freshStream(for: videoID) }
        streams[videoID] = task
        do {
            return try await task.value
        } catch {
            if streams[videoID] == task { streams[videoID] = nil }
            throw error
        }
    }

    /// Forget a stream that stopped working, e.g. after changing networks: URLs are tied to an IP address.
    func forgetStream(for videoID: String) {
        streams[videoID] = nil
    }

    /// Asks YouTube again, whatever `stream(for:)` has cached.
    ///
    /// `fallback` is another way to get the stream, tried once when YouTube says no, or when its bot
    /// check doesn't pass right away. It returns nil if it can't help, and throws only what the user
    /// should be told instead.
    func freshStream(for videoID: String, fallback: (@Sendable () async throws -> Stream?)? = nil) async throws -> Stream {
        var fallback = fallback
        var advice: Error?
        var attempt = 0
        while true {
            let failure: Error
            do { return try await askForStream(videoID) } catch { failure = error }
            try Task.checkCancellation()

            var isBotCheck = false
            if case Failure.botCheck = failure { isBotCheck = true }
            if let last = fallback, !isBotCheck || attempt >= 1 {
                fallback = nil
                do { if let stream = try await last() { return stream } } catch { advice = error }
                try Task.checkCancellation()
            }
            // YouTube's bot check comes in short bursts, so wait it out, then try as someone new.
            guard isBotCheck, attempt < 3 else { throw advice ?? failure }
            try await Task.sleep(for: .seconds(attempt + 1))
            if attempt >= 1 { visitor = nil }
            attempt += 1
        }
    }

    private func askForStream(_ videoID: String) async throws -> Stream {
        if visitor == nil {
            _ = try? await music("next", ["videoId": videoID], chinese: false)
        }
        let body = try await player(videoID)
        let status = body["playabilityStatus"] as? [String: Any]
        if status?["status"] as? String == "OK" { return try await audio(in: body) }
        let reason = status?["reason"] as? String ?? ""
        if status?["status"] as? String == "LOGIN_REQUIRED", reason.contains(/\bbot\b/.ignoresCase()) {
            throw Failure.botCheck
        }
        throw Failure.unavailable(reason.isEmpty ? "This song isn’t available." : reason)
    }

    private func audio(in body: [String: Any]) async throws -> Stream {
        let data = body["streamingData"] as? [String: Any] ?? [:]
        let lifetime = (data["expiresInSeconds"] as? String).flatMap(Double.init) ?? 3600
        let expires = Date.now.addingTimeInterval(max(60, lifetime - 600))

        // 128 kbps AAC, or the low-bitrate version.
        let formats = data["adaptiveFormats"] as? [[String: Any]] ?? []
        let format = [140, 139].lazy.compactMap { itag -> [String: Any]? in
            let matches = formats.filter { $0["itag"] as? Int == itag && $0["url"] != nil }
            // Dubbed videos list several languages; the original is the default.
            return matches.first { ($0["audioTrack"] as? [String: Any])?["audioIsDefault"] as? Bool == true } ?? matches.first
        }.first
        let formatURL = (format?["url"] as? String).flatMap(URL.init(string:))
        let size = (format?["contentLength"] as? String).flatMap(Int64.init) ?? 0
        let file = formatURL.flatMap { size > 0 ? File(url: $0, size: size) : nil }

        // The audio-only rendition of the HLS manifest: right duration, quick seeking, no video.
        if let manifest = (data["hlsManifestUrl"] as? String).flatMap(URL.init(string:)),
           let (text, _) = try? await session.data(from: manifest),
           let url = Self.audioRendition(in: String(decoding: text, as: UTF8.self)) {
            return Stream(url: url, isProgressive: false, expires: expires, file: file)
        }
        if let formatURL {
            return Stream(url: formatURL, isProgressive: true, expires: expires, file: file)
        }
        throw Failure.unavailable("This song has no playable audio.")
    }

    /// Group 234 is 128 kbps AAC, 233 the low-bitrate version.
    private static func audioRendition(in manifest: String) -> URL? {
        var renditions: [String: URL] = [:]
        for line in manifest.split(whereSeparator: \.isNewline)
        where line.hasPrefix("#EXT-X-MEDIA:") && line.contains("TYPE=AUDIO") {
            guard let uri = line.firstMatch(of: /URI="([^"]+)"/)?.1,
                  let group = line.firstMatch(of: /GROUP-ID="([^"]+)"/)?.1,
                  renditions[String(group)] == nil || line.contains("DEFAULT=YES") else { continue }
            renditions[String(group)] = URL(string: String(uri))
        }
        return renditions["234"] ?? renditions["233"]
    }

    // MARK: Requests

    private static let webAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    private static let visionAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"

    private func music(_ endpoint: String, _ body: [String: Any], chinese: Bool) async throws -> [String: Any] {
        var client: [String: Any] = [
            "clientName": "WEB_REMIX",
            "clientVersion": "1.20250101.01.00",
            "hl": chinese ? "zh-CN" : "en",
            "gl": chinese ? "TW" : "US",
        ]
        if let visitor { client["visitorData"] = visitor }
        var body = body
        body["context"] = ["client": client]
        let response = try await post("https://music.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false",
                                      body: body, headers: [
            "User-Agent": Self.webAgent,
            "Origin": "https://music.youtube.com",
            "Referer": "https://music.youtube.com/",
        ])
        if visitor == nil {
            visitor = (response["responseContext"] as? [String: Any])?["visitorData"] as? String
        }
        return response
    }

    private func player(_ videoID: String) async throws -> [String: Any] {
        var client: [String: Any] = [
            "clientName": "VISIONOS",
            "clientVersion": "1.02",
            "deviceMake": "Apple",
            "deviceModel": "RealityDevice17,1",
            "osName": "visionOS",
            "osVersion": "26.5.23O471",
            "hl": "en",
            "gl": "US",
            "userAgent": Self.visionAgent,
        ]
        var headers = [
            "User-Agent": Self.visionAgent,
            "Origin": "https://www.youtube.com",
            "X-YouTube-Client-Name": "101",
            "X-YouTube-Client-Version": "1.02",
        ]
        if let visitor {
            client["visitorData"] = visitor
            headers["X-Goog-Visitor-Id"] = visitor
        }
        return try await post("https://www.youtube.com/youtubei/v1/player?prettyPrint=false", body: [
            "context": ["client": client],
            "videoId": videoID,
            "contentCheckOk": true,
            "racyCheckOk": true,
        ], headers: headers)
    }

    private func post(_ url: String, body: [String: Any], headers: [String: String]) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: url)!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.badResponse
        }
        return object
    }

    // MARK: Parsing

    static nonisolated func hasCJK(_ text: String) -> Bool {
        text.contains(/[\u{3400}-\u{9FFF}\u{3040}-\u{30FF}\u{AC00}-\u{D7AF}]/)
    }

    /// Visits every named object in a response; returning false skips what's inside it.
    private static func walk(_ node: Any, _ visit: (String, [String: Any]) -> Bool) {
        if let list = node as? [Any] {
            for item in list { walk(item, visit) }
        } else if let object = node as? [String: Any] {
            for (key, value) in object {
                if let child = value as? [String: Any], !visit(key, child) { continue }
                walk(value, visit)
            }
        }
    }

    private static func runs(_ text: Any?) -> [[String: Any]] {
        (text as? [String: Any])?["runs"] as? [[String: Any]] ?? []
    }

    private static func string(_ text: Any?) -> String {
        let plain = (text as? [String: Any])?["simpleText"] as? String
        return (plain ?? runs(text).compactMap { $0["text"] as? String }.joined()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func searchResult(_ node: [String: Any]) -> YouTubeSong? {
        let columns = (node["flexColumns"] as? [[String: Any]] ?? []).map {
            ($0["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"]
        }
        let linked = columns.lazy.flatMap(runs).compactMap { run in
            ((run["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any])?["videoId"] as? String
        }.first
        guard let videoID = (node["playlistItemData"] as? [String: Any])?["videoId"] as? String ?? linked else { return nil }
        guard let first = columns.first else { return nil }
        let title = string(first)
        guard !title.isEmpty else { return nil }
        let credit = byline(columns.count > 1 ? runs(columns[1]) : [])
        let thumbnail = (node["thumbnail"] as? [String: Any])?["musicThumbnailRenderer"] as? [String: Any]
        return YouTubeSong(videoID: videoID, title: title, artist: credit.artist, album: credit.album,
                           duration: credit.duration, artwork: artwork(thumbnail?["thumbnail"]))
    }

    private static func stationSong(_ node: [String: Any]) -> YouTubeSong? {
        guard let videoID = node["videoId"] as? String else { return nil }
        let title = string(node["title"])
        guard !title.isEmpty else { return nil }
        // Skip music videos and fan uploads, which come with intros, talking and odd titles.
        let endpoint = (node["navigationEndpoint"] as? [String: Any])?["watchEndpoint"] as? [String: Any]
        let configs = endpoint?["watchEndpointMusicSupportedConfigs"] as? [String: Any]
        let type = (configs?["watchEndpointMusicConfig"] as? [String: Any])?["musicVideoType"] as? String
        guard type == nil || type == "MUSIC_VIDEO_TYPE_ATV" else { return nil }

        let long = runs(node["longBylineText"])
        let text = long.isEmpty ? runs(node["shortBylineText"]) : long
        // Only videos count views and likes.
        guard !text.contains(where: { ($0["text"] as? String ?? "").contains(/\d.*(?:views?|likes?|次观看|人赞)/.ignoresCase()) }) else {
            return nil
        }
        let credit = byline(text)
        return YouTubeSong(videoID: videoID, title: title, artist: credit.artist, album: credit.album,
                           duration: seconds(string(node["lengthText"])), artwork: artwork(node["thumbnail"]))
    }

    /// "Artist & Artist • Album • 2017" (or a duration last), with links saying which part is which.
    private static func byline(_ runs: [[String: Any]]) -> (artist: String, album: String, duration: TimeInterval) {
        var artist = "", album = "", duration: TimeInterval = 0
        let parts = runs.split { ["•", "·"].contains(($0["text"] as? String)?.trimmingCharacters(in: .whitespaces)) }
        for part in parts {
            let text = part.compactMap { $0["text"] as? String }.joined().trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.wholeMatch(of: /\d{4}年?/) != nil { continue }
            if text.wholeMatch(of: /(?:song|video|single|ep)|[\d.]+[KMB]?\s+plays?/.ignoresCase()) != nil { continue }
            let length = seconds(text)
            if length > 0 { duration = length; continue }

            let pageType = part.lazy.compactMap { run -> String? in
                let browse = (run["navigationEndpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
                let configs = browse?["browseEndpointContextSupportedConfigs"] as? [String: Any]
                return (configs?["browseEndpointContextMusicConfig"] as? [String: Any])?["pageType"] as? String
            }.first
            if pageType == "MUSIC_PAGE_TYPE_ALBUM" {
                album = text
            } else if artist.isEmpty {
                artist = text
            } else if pageType == "MUSIC_PAGE_TYPE_ARTIST" {
                artist += ", " + text
            } else if album.isEmpty {
                album = text
            }
        }
        return (artist, album, duration)
    }

    private static func artwork(_ thumbnail: Any?) -> URL? {
        let list = (thumbnail as? [String: Any])?["thumbnails"] as? [[String: Any]]
        return (list?.last?["url"] as? String).flatMap(URL.init(string:))
    }

    /// "3:07" or "1:02:03"; 0 for anything else.
    private static func seconds(_ clock: String) -> TimeInterval {
        guard clock.wholeMatch(of: /(\d+:)?\d+:\d{2}/) != nil else { return 0 }
        return clock.split(separator: ":").reduce(0) { $0 * 60 + (Double($1) ?? 0) }
    }
}
