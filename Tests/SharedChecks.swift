import Foundation

/// Answers LRCLIB's requests from here, by path.
nonisolated final class FakeLRCLIB: URLProtocol, @unchecked Sendable {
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
        config.protocolClasses = [FakeLRCLIB.self]
        let session = URLSession(configuration: config)
        let any = LRCLIB(userAgent: "Checks", session: session)
        let synced = LRCLIB(userAgent: "Checks", syncedOnly: true, durationTolerance: 10, session: session)

        /// The lyrics found, "none" or "failed".
        func ask(_ client: LRCLIB, artist: String = "B", duration: TimeInterval? = 100) async -> String {
            FakeLRCLIB.asked = []
            return switch await client.find(title: "A", artist: artist, album: "", duration: duration) {
            case .found(let record): record.syncedLyrics ?? record.plainLyrics ?? ""
            case .notFound: "none"
            case .failed: "failed"
            }
        }

        FakeLRCLIB.answers = [
            "get": (200, #"{"plainLyrics":"plain","duration":100}"#),
            "search": (200, #"[{"plainLyrics":"p","duration":100},{"syncedLyrics":"far","duration":108},{"syncedLyrics":"near","duration":103}]"#),
        ]
        var answer = await ask(any)
        precondition(answer == "plain" && FakeLRCLIB.asked.count == 1)
        answer = await ask(synced)
        precondition(answer == "near", "Lyrics without times should send it on to search")

        // With no artist it goes by length alone, and not at all without one.
        answer = await ask(any, artist: "")
        precondition(answer == "near" && FakeLRCLIB.asked.map(\.lastPathComponent) == ["search"])
        answer = await ask(any, artist: "", duration: nil)
        precondition(answer == "none" && FakeLRCLIB.asked.isEmpty)

        FakeLRCLIB.answers = ["search": (200, #"[{"syncedLyrics":"far","duration":108}]"#)]
        answer = await ask(any)
        precondition(answer == "none")
        answer = await ask(synced)
        precondition(answer == "far")

        for status in [429, 503] {
            FakeLRCLIB.answers = ["get": (status, "")]
            answer = await ask(any)
            precondition(answer == "failed")
        }
        FakeLRCLIB.answers = [:]
        answer = await ask(any)
        precondition(answer == "none")
        print("LRCLIB checks passed")
    }
}
