import Foundation

/// Answers requests from here, by the last part of their path.
nonisolated final class FakeServer: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var answers: [String: (status: Int, body: String)] = [:]
    nonisolated(unsafe) static var asked: [URL] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.asked.append(url)
        let answer = Self.answers[url.lastPathComponent] ?? (404, "")
        let response = HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(answer.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main struct SharedChecks {
    static func main() async {
        checkSongs()
        checkLRC()
        await checkLRCLIB()
        await checkYouTube()
    }

    static func checkSongs() {
        precondition(SongMatcher.title("Yesterday - Remastered 2009") == "yesterday")
        precondition(SongMatcher.title("Fix You (feat. Someone)") == "fix you")
        precondition(SongMatcher.title("那些花兒") == SongMatcher.title("那些花儿"))
        precondition(SongMatcher.artistParts("A & B, C feat. D") == ["a", "b", "c", "d"])
        precondition(SongMatcher.artistParts("Alexandra") == ["alexandra"])
        precondition(SongMatcher.sameArtist("Pu Shu", 0, "朴树", 0))
        precondition(SongMatcher.sameArtist("Eason Chan", 240, "陳奕迅", 243))
        precondition(!SongMatcher.sameArtist("Eason Chan", 240, "陳奕迅", 260))
        precondition(!SongMatcher.sameArtist("Coldplay", 240, "Radiohead", 240))
        print("SongMatcher checks passed")
    }

    static func checkLRC() {
        let text = "[ar:朴树]\n[00:10.50][01:00]那些花儿\n[00:05]\n[00:20:25]她们都老了吧\n没有时间"
        let lines = LRC.parse(text)
        precondition(lines.map(\.time) == [5, 10.5, 20.25, 60])
        precondition(lines.map(\.text) == ["", "那些花儿", "她们都老了吧", "那些花儿"])
        precondition(lines.map(\.id) == [0, 1, 2, 3])
        precondition(lines.activeIndex(at: 4) == nil && lines.activeIndex(at: 10.5) == 1 && lines.activeIndex(at: 99) == 3)
        precondition(LRC.plainText("[ar:朴树]\n[00:10]那些花儿\n没有时间") == "那些花儿\n没有时间")

        let gbk = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        for encoding in [String.Encoding.utf8, .utf16, gbk] {
            precondition(LRC.decode(text.data(using: encoding)!) == text, "Couldn't read \(encoding)")
        }
        print("LRC checks passed")
    }

    static func checkLRCLIB() async {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeServer.self]
        let session = URLSession(configuration: config)
        let any = LRCLIB(userAgent: "Checks", session: session)
        let synced = LRCLIB(userAgent: "Checks", syncedOnly: true, durationTolerance: 10, session: session)

        /// The lyrics found, "none" or "failed".
        func ask(_ client: LRCLIB, artist: String = "B", duration: TimeInterval? = 100) async -> String {
            FakeServer.asked = []
            return switch await client.find(title: "A", artist: artist, album: "", duration: duration) {
            case .found(let record): record.syncedLyrics ?? record.plainLyrics ?? ""
            case .notFound: "none"
            case .failed: "failed"
            }
        }

        FakeServer.answers = [
            "get": (200, #"{"plainLyrics":"plain","duration":100}"#),
            "search": (200, #"[{"plainLyrics":"p","duration":100},{"syncedLyrics":"far","duration":108},{"syncedLyrics":"near","duration":103}]"#),
        ]
        var answer = await ask(any)
        precondition(answer == "plain" && FakeServer.asked.count == 1)
        answer = await ask(synced)
        precondition(answer == "near", "Lyrics without times should send it on to search")

        // With no artist it goes by length alone, and not at all without one.
        answer = await ask(any, artist: "")
        precondition(answer == "near" && FakeServer.asked.map(\.lastPathComponent) == ["search"])
        answer = await ask(any, artist: "", duration: nil)
        precondition(answer == "none" && FakeServer.asked.isEmpty)

        FakeServer.answers = ["search": (200, #"[{"syncedLyrics":"far","duration":108}]"#)]
        answer = await ask(any)
        precondition(answer == "none")
        answer = await ask(synced)
        precondition(answer == "far")

        for status in [429, 503] {
            FakeServer.answers = ["get": (status, "")]
            answer = await ask(any)
            precondition(answer == "failed")
        }
        FakeServer.answers = [:]
        answer = await ask(any)
        precondition(answer == "none")
        print("LRCLIB checks passed")
    }

    static func checkYouTube() async {
        // A cover shares the title, but the top hit shows whose song it is.
        func song(_ title: String, _ artist: String) -> YouTubeSong {
            YouTubeSong(videoID: "\(title)/\(artist)", title: title, artist: artist, album: "", duration: 0, artwork: nil)
        }
        func best(_ songs: [YouTubeSong], _ title: String, _ artist: String) -> String? {
            YouTubeMusic.bestMatch(in: songs, title: title, artist: artist)?.videoID
        }
        let covered = [song("Automatic (2024 Mix)", "Hikaru Utada"), song("Automatic", "Music Box")]
        precondition(best(covered, "Automatic", "宇多田ヒカル") == "Automatic (2024 Mix)/Hikaru Utada")
        precondition(best(covered, "Automatic", "") == "Automatic/Music Box")
        let other = [song("KICK BACK", "Kenshi Yonezu"), song("Lemon", "Kenshi Yonezu")]
        precondition(best(other, "Lemon", "米津玄師") == "Lemon/Kenshi Yonezu")
        precondition(best([song("Hello", "KES"), song("Hello", "Adele")], "Hello", "Adele") == "Hello/Adele")
        precondition(best([], "Hello", "Adele") == nil)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeServer.self]
        let youTube = YouTubeMusic(configuration: config)
        let artist = #"{"text":"A","navigationEndpoint":{"browseEndpoint":{"browseEndpointContextSupportedConfigs":{"browseEndpointContextMusicConfig":{"pageType":"MUSIC_PAGE_TYPE_ARTIST"}}}}}"#
        func panel(_ id: String, _ type: String, _ byline: String) -> String {
            #"{"playlistPanelVideoRenderer":{"videoId":"\#(id)","title":{"runs":[{"text":"Song \#(id)"}]},"longBylineText":{"runs":[\#(byline)]},"lengthText":{"runs":[{"text":"3:07"}]},"navigationEndpoint":{"watchEndpoint":{"watchEndpointMusicSupportedConfigs":{"watchEndpointMusicConfig":{"musicVideoType":"\#(type)"}}}}}}"#
        }
        let album = artist + #",{"text":" • "},{"text":"Album"},{"text":" • "},{"text":"2017"}"#
        let panels = [
            panel("seed", "MUSIC_VIDEO_TYPE_ATV", album), panel("one", "MUSIC_VIDEO_TYPE_ATV", album),
            panel("clip", "MUSIC_VIDEO_TYPE_OMV", album), panel("one", "MUSIC_VIDEO_TYPE_ATV", album),
        ].joined(separator: ",")
        FakeServer.answers = ["next": (200, #"{"responseContext":{"visitorData":"v"},"contents":[\#(panels)]}"#)]
        let station = try? await youTube.stations(for: [.init(title: "Seed", artist: "A", videoID: "seed")])
        precondition(station == [YouTubeSong(videoID: "one", title: "Song one", artist: "A", album: "Album", duration: 187, artwork: nil)])

        // Of a dubbed video's languages, the original.
        FakeServer.answers["player"] = (200, #"{"playabilityStatus":{"status":"OK"},"streamingData":{"adaptiveFormats":[{"itag":140,"url":"https://a.test/dub","contentLength":"20000000","audioTrack":{"audioIsDefault":false}},{"itag":140,"url":"https://a.test/original","contentLength":"20000000","audioTrack":{"audioIsDefault":true}}]}}"#)
        let stream = try? await youTube.stream(for: "one")
        precondition(stream?.url.lastPathComponent == "original" && stream?.isProgressive == true && stream?.file?.parts.count == 3)

        let backup = YouTubeMusic.Stream(url: URL(string: "https://a.test/backup")!, isProgressive: true, expires: .now, file: nil)
        for (status, reason, asked) in [("ERROR", "Gone", 1), ("LOGIN_REQUIRED", "Sign in to confirm you’re not a bot", 2)] {
            FakeServer.answers["player"] = (200, #"{"playabilityStatus":{"status":"\#(status)","reason":"\#(reason)"}}"#)
            FakeServer.asked = []
            let found = try? await youTube.freshStream(for: "one") { backup }
            precondition(found?.url == backup.url)
            precondition(FakeServer.asked.count { $0.lastPathComponent == "player" } == asked)
        }
        FakeServer.answers["player"] = (200, #"{"playabilityStatus":{"status":"ERROR","reason":"Gone"}}"#)
        do {
            _ = try await youTube.freshStream(for: "one") { nil }
            preconditionFailure("Expected YouTube's reason")
        } catch { precondition(error.localizedDescription == "Gone") }
        print("YouTubeMusic checks passed")
    }
}
