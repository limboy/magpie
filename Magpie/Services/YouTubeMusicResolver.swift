import Foundation

/// Full tracks from YouTube Music, through the client the iPhone app uses too.
/// yt-dlp, when installed, steps in where that fails.
nonisolated struct YouTubeMusicResolver: TrackResolver {
    static let resolverID = "youtube-music"

    let id = YouTubeMusicResolver.resolverID
    let displayName = "YouTube Music"
    /// The browser whose cookies yt-dlp may use; empty for none.
    var cookiesFromBrowser = ""
    /// Where yt-dlp is, if it's installed.
    var ytDlp = Command.find("yt-dlp")
    var youTube = YouTubeMusic.shared

    static let settings = [
        PluginManifest.SettingField(
            key: "cookiesFromBrowser",
            label: "Browser Cookies",
            type: "select",
            help: "Optional, needs yt-dlp. Used if YouTube asks to sign in.",
            options: [
                .init(value: "", label: "None"),
                .init(value: "safari", label: "Safari"),
                .init(value: "chrome", label: "Google Chrome"),
                .init(value: "firefox", label: "Firefox"),
                .init(value: "brave", label: "Brave"),
                .init(value: "edge", label: "Microsoft Edge"),
            ]
        ),
    ]

    func search(_ candidate: TrackCandidate) async throws -> [ResolverMatch] {
        let query = [candidate.artist, candidate.title]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return [] }
        return try await within(12) {
            var failure: Error?
            do {
                let songs = try await youTube.search(query)
                if !songs.isEmpty { return songs.map(Self.match) }
            } catch {
                try Task.checkCancellation()
                failure = error
            }
            if let ytDlp { return try await Self.search(query, with: ytDlp) }
            if let failure { throw failure }
            return []
        }
    }

    func resolveStream(externalID: String) async throws -> ResolvedStream {
        // Long enough to retry and then fall back to yt-dlp, which gets 20 s itself.
        let stream = try await within(35) {
            try await youTube.freshStream(for: externalID) {
                guard let ytDlp else { return nil }
                return try await Self.stream(for: externalID, with: ytDlp, cookiesFromBrowser: cookiesFromBrowser)
            }
        }
        return ResolvedStream(
            url: stream.url,
            contentType: stream.isProgressive ? "audio/mp4" : "application/vnd.apple.mpegurl",
            expiresAt: stream.expires
        )
    }

    func recommend(seeds: [TrackCandidate], count: Int) async throws -> [ResolverMatch] {
        let songs = try await within(18) {
            try await youTube.stations(for: seeds.prefix(3).map {
                YouTubeMusic.Seed(title: $0.title, artist: $0.artist)
            })
        }
        return songs.prefix(max(10, count)).map(Self.match)
    }

    private static func match(_ song: YouTubeSong) -> ResolverMatch {
        ResolverMatch(
            externalID: song.videoID,
            title: song.title,
            artist: song.artist,
            album: song.album,
            duration: song.duration,
            artworkURL: song.artwork.flatMap(largeArtwork),
            externalPageURL: page(song.videoID)
        )
    }

    /// Google's image server takes the size at the end of the address.
    private static func largeArtwork(_ url: URL) -> URL? {
        let address = url.absoluteString.replacing(/=w\d+-h\d+[^&]*/, with: "=w544-h544-l90-rj")
        return URL(string: address.hasPrefix("//") ? "https:" + address : address)
    }

    private static func page(_ videoID: String) -> URL? {
        var components = URLComponents(string: "https://music.youtube.com/watch")
        components?.queryItems = [URLQueryItem(name: "v", value: videoID)]
        return components?.url
    }

    // MARK: yt-dlp

    private static func search(_ query: String, with ytDlp: URL) async throws -> [ResolverMatch] {
        struct Results: Decodable {
            struct Entry: Decodable {
                struct Thumbnail: Decodable { let url: String? }
                let id: String?
                let title: String?
                let uploader: String?
                let channel: String?
                let duration: Double?
                let thumbnails: [Thumbnail]?
            }
            let entries: [Entry]?
        }

        let result = try await Command.run(ytDlp, arguments: [
            "--no-warnings", "--flat-playlist", "--dump-single-json", "ytsearch6:" + query,
        ], timeout: 20)
        guard result.status == 0 else {
            throw ResolverError.streamUnavailable(message(result.error, or: "yt-dlp search failed"))
        }
        let results = try JSONDecoder().decode(Results.self, from: Data(result.output.utf8))
        return (results.entries ?? []).compactMap { entry in
            guard let id = entry.id, let title = entry.title, !id.isEmpty, !title.isEmpty else { return nil }
            return ResolverMatch(
                externalID: id,
                title: title,
                artist: (entry.uploader ?? entry.channel ?? "").replacing(/\s*-\s*Topic$/.ignoresCase(), with: ""),
                duration: entry.duration ?? 0,
                artworkURL: entry.thumbnails?.last?.url.flatMap(URL.init(string:)),
                externalPageURL: page(id)
            )
        }
    }

    /// Nil if yt-dlp can't get it either; throws only to ask for a browser's cookies.
    private static func stream(
        for videoID: String,
        with ytDlp: URL,
        cookiesFromBrowser: String
    ) async throws -> YouTubeMusic.Stream? {
        var arguments = [
            "--no-playlist",
            "--no-warnings",
            "-f", "234/233/bestaudio[protocol^=m3u8]/bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]/140/139",
            "--print", "%(protocol)s\t%(url)s",
        ]
        let browser = cookiesFromBrowser.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !browser.isEmpty, browser != "arc" { arguments += ["--cookies-from-browser", browser] }
        guard let page = page(videoID) else { return nil }
        arguments.append(page.absoluteString)

        guard let result = try? await Command.run(ytDlp, arguments: arguments, timeout: 20) else { return nil }
        guard result.status == 0 else {
            guard result.error.localizedCaseInsensitiveContains("sign in to confirm") else { return nil }
            throw ResolverError.streamUnavailable("YouTube requested sign-in. Choose Browser Cookies in Radio Settings.")
        }
        for line in result.output.split(whereSeparator: \.isNewline).reversed() {
            let parts = line.split(separator: "\t", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, let url = URL(string: parts[1]), ["http", "https"].contains(url.scheme) else { continue }
            let isHLS = parts[0].contains("m3u8") || parts[1].contains("hls_playlist") || url.pathExtension == "m3u8"
            return YouTubeMusic.Stream(url: url, isProgressive: !isHLS, expires: Date().addingTimeInterval(3600), file: nil)
        }
        return nil
    }

    private static func message(_ output: String, or fallback: String) -> String {
        let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? fallback : text
    }

    // MARK: Timeouts

    private func within<T: Sendable>(
        _ seconds: Double,
        _ work: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            defer { group.cancelAll() }
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw ResolverError.timedOut
            }
            return try await group.next()!
        }
    }
}
