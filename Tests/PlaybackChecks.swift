import AVFoundation
import Foundation
import Network
import os

/// Serves one audio file with Range support. Paths starting with `/broken` are
/// refused while `isDown`.
nonisolated private final class AudioServer: @unchecked Sendable {
    private let payload: Data
    private let queue = DispatchQueue(label: "audio-server")
    private let listener: NWListener
    let isDown = OSAllocatedUnfairLock(initialState: true)

    init(payload: Data) throws {
        self.payload = payload
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
    }

    func start() async throws -> UInt16 {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.receive(connection, Data())
        }
        listener.start(queue: queue)
        for _ in 0..<100 {
            if let port = listener.port?.rawValue, port != 0 { return port }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw URLError(.cannotConnectToHost)
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, done, error in
            guard let self, let data, error == nil else { return connection.cancel() }
            let buffer = buffer + data
            guard buffer.range(of: Data("\r\n\r\n".utf8)) != nil else {
                return done ? connection.cancel() : self.receive(connection, buffer)
            }
            self.respond(connection, String(decoding: buffer, as: UTF8.self))
        }
    }

    private func respond(_ connection: NWConnection, _ request: String) {
        let path = request.split(separator: " ").dropFirst().first ?? "/"
        var lower = 0, upper = payload.count - 1
        if let match = request.firstMatch(of: /(?i)range: bytes=(\d+)-(\d*)/) {
            lower = Int(match.1) ?? 0
            upper = min(upper, Int(match.2) ?? upper)
        }
        guard !(path.hasPrefix("/broken") && isDown.withLock { $0 }) else {
            let refusal = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            return connection.send(content: Data(refusal.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
        let head = """
        HTTP/1.1 206 Partial Content\r
        Content-Type: audio/wav\r
        Accept-Ranges: bytes\r
        Content-Range: bytes \(lower)-\(upper)/\(payload.count)\r
        Content-Length: \(upper - lower + 1)\r
        Connection: close\r
        \r

        """
        let body = payload[lower...upper]
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// Finds every song under its title. One called "broken" gets a `/broken` stream.
private actor FakeResolver: TrackResolver {
    let id = "fake"
    let displayName = "Fake"
    let port: UInt16

    init(port: UInt16) { self.port = port }

    func search(_ candidate: TrackCandidate) async throws -> [ResolverMatch] {
        // The first is found right away and the rest take a while.
        if !candidate.title.hasSuffix(" 0") { try await Task.sleep(for: .milliseconds(400)) }
        return [ResolverMatch(externalID: candidate.title, title: candidate.title, artist: candidate.artist)]
    }

    func resolveStream(externalID: String) async throws -> ResolvedStream {
        try await Task.sleep(for: .milliseconds(300))
        let kind = externalID == "broken" ? "broken" : "whole"
        return ResolvedStream(
            url: URL(string: "http://127.0.0.1:\(port)/\(kind)/\(UUID().uuidString).wav")!,
            headers: [:], contentType: "audio/wav", expiresAt: Date().addingTimeInterval(600)
        )
    }
}

/// Hands out the given batches in order, then fails.
private actor FakeRecommender: RadioRecommender {
    private var batches: [(delay: Duration, titles: [String])]

    init(_ batches: [(delay: Duration, titles: [String])]) { self.batches = batches }

    func recommend(seeds: [Track], excludingKeys: Set<String>, count: Int) async throws -> RadioBatch {
        guard !batches.isEmpty else { throw URLError(.notConnectedToInternet) }
        let batch = batches.removeFirst()
        try await Task.sleep(for: batch.delay)
        guard !batch.titles.isEmpty else { throw URLError(.notConnectedToInternet) }
        return RadioBatch(
            profile: SeedProfile(seedTitles: [], seedArtists: [], genres: [], era: nil, summary: ""),
            candidates: batch.titles.map { TrackCandidate(title: $0, artist: "Artist") }
        )
    }
}

/// Drives the real player and radio. `check-playback.sh` gives it a home folder
/// and bundle ID of its own, so it never opens the user's library.
@main struct PlaybackChecks {
    static var failures = 0

    static func check(_ passed: Bool, _ name: String) {
        print(passed ? "ok    \(name)" : "FAIL  \(name)")
        if !passed { failures += 1 }
    }

    static func wait(_ seconds: Double = 6, until condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return true
    }

    static func meta(_ title: String) -> RemoteTrackMeta {
        RemoteTrackMeta(resolverID: "fake", match: ResolverMatch(externalID: title, title: title, artist: "Artist"))
    }

    static func id(_ title: String) -> String { meta(title).id }

    static func main() async throws {
        precondition(Storage.directory.path.contains("com.limboy.magpie.checks"), "Refusing to use the real library")
        let folder = URL(fileURLWithPath: CommandLine.arguments[1])
        let server = try AudioServer(payload: Data(contentsOf: folder.appendingPathComponent("long.wav")))
        let resolver = FakeResolver(port: try await server.start())
        let library = LibraryStore()
        let album = (0..<20).map { folder.appendingPathComponent("album/\($0).wav").path }

        func makePlayer() async -> PlayerEngine {
            let player = PlayerEngine(library: library)
            await player.resolvers.register(resolver)
            player.isMuted = true
            player.shuffle = false
            player.repeatMode = .off
            return player
        }
        func makeRadio(_ player: PlayerEngine, _ batches: [(delay: Duration, titles: [String])]) -> RadioCoordinator {
            RadioCoordinator(library: library, player: player, recommender: FakeRecommender(batches))
        }
        let seed = Track(path: album[0], title: "Seed", artist: "Someone", album: "", duration: 0)

        // MARK: Player

        do {
            let player = await makePlayer()
            player.playRadioQueue([id("a"), id("b")], remoteMetas: [meta("a"), meta("b")])
            _ = await wait { player.currentTime > 0.2 }
            player.pause()
            player.next()
            player.resume()
            check(await wait { player.currentPath == id("b") && player.currentTime > 0.3 }, "Play pressed while a stream loads starts it")
            player.next()
            player.pause()
            try await Task.sleep(for: .seconds(1))
            check(!player.isPlaying && player.currentTime == 0, "Pause pressed while a stream loads holds it")
        }
        do {
            let player = await makePlayer()
            player.playRadioQueue([id("broken")], remoteMetas: [meta("broken")])
            let failed = await wait(10) { if case .failed = player.loadState { true } else { false } }
            server.isDown.withLock { $0 = false }
            player.resume()
            let recovered = await wait { player.currentTime > 0.3 }
            check(failed && recovered, "Play reloads a stream that failed")
            player.pause()
        }
        do {
            let player = await makePlayer()
            player.playRadioQueue([id("long")], remoteMetas: [meta("long")])
            _ = await wait { player.currentTime > 0.2 }
            // Seeking tells us the item, so it can be reported as broken off.
            var item: AVPlayerItem?
            let observer = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: nil, queue: .main) { note in
                let jumped = note.object as? AVPlayerItem
                MainActor.assumeIsolated { item = jumped }
            }
            player.seek(to: 10)
            _ = await wait { player.currentTime > 10.3 && item != nil }
            NotificationCenter.default.removeObserver(observer)
            NotificationCenter.default.post(name: AVPlayerItem.failedToPlayToEndTimeNotification, object: item)
            let retried = await wait { player.loadState == .resolving }
            var lowest = Double.infinity
            let resumed = await wait {
                lowest = min(lowest, player.currentTime)
                return player.loadState == .idle && player.currentTime > 11
            }
            check(retried && resumed && lowest > 10, "A stream that breaks off carries on from there")
            player.pause()
        }

        // MARK: Radio

        do {
            let player = await makePlayer()
            let radio = makeRadio(player, [(.zero, (0..<8).map { "early \($0)" })])
            radio.start(from: [seed])
            _ = await wait { player.currentPath == id("early 0") }
            player.next()
            _ = await wait(3) { player.queue.count == 8 }
            check(player.queue.count == 8, "Skipping early keeps the rest of the batch (\(player.queue.count) of 8)")
            radio.stop()
            player.pause()
        }
        do {
            let player = await makePlayer()
            let radio = makeRadio(player, [(.zero, ["first 0"]), (.seconds(1), ["more 0", "more 1", "more 2", "more 3"])])
            radio.start(from: [seed])
            _ = await wait { player.currentTime > 0.2 }
            player.repeatMode = .all
            player.next()
            check(await wait { player.currentPath == id("more 0") && player.currentTime > 0.2 }, "Next on radio's last song waits for more")
            radio.stop()
            player.pause()
        }
        do {
            let player = await makePlayer()
            let radio = makeRadio(player, [(.zero, ["alone 0"]), (.zero, []), (.zero, []), (.zero, []), (.zero, ["back 0", "back 1"])])
            radio.start(from: [seed])
            _ = await wait { player.currentTime > 0.2 }
            for _ in 0..<6 {
                player.resume()
                player.next()
                try await Task.sleep(for: .milliseconds(500))
            }
            check(player.queue.contains(id("back 0")), "Radio tries again after failed refills")
            radio.stop()
            player.pause()
        }
        do {
            let player = await makePlayer()
            player.play(album[0], in: [album[0]])
            let radio = makeRadio(player, [(.seconds(3), ["late 0", "late 1", "late 2", "late 3"])])
            radio.start(from: [seed], keepCurrentPlaying: true)
            check(await wait(8) { player.currentPath == id("late 0") && player.currentTime > 0.2 }, "Radio starts if the song ends while it's analyzing")
            radio.stop()
            player.pause()
        }

        // MARK: Restoring the queue

        do {
            let player = await makePlayer()
            player.play(album[2], in: album)
            let radio = makeRadio(player, [(.zero, ["one 0", "one 1", "one 2", "one 3"]), (.zero, []), (.zero, ["two 0", "two 1", "two 2", "two 3"])])
            radio.start(from: [seed])
            _ = await wait { radio.phase == .active }
            radio.start(from: [seed])
            _ = await wait { if case .failed = radio.phase { true } else { false } }
            radio.start(from: [seed])
            _ = await wait { radio.phase == .active }
            radio.stop()
            check(player.queue == album && player.queueAhead == Array(album[3...]), "Stopping radio restores the album after a failed restart")
            player.pause()
        }
        do {
            let player = await makePlayer()
            player.shuffle = true
            let pick = folder.appendingPathComponent("elsewhere.wav").path
            var fewest = Int.max
            for _ in 0..<10 {
                player.play(album[2], in: album)
                let saved = player.localQueueSnapshot
                player.playRadioQueue([pick])
                player.exitRadioQueue(restoring: saved.list, anchor: saved.anchor)
                fewest = min(fewest, player.queueAhead.count)
            }
            check(fewest == 19, "A shuffled album is restored with all its songs ahead (\(fewest) of 19)")
            player.shuffle = false
            player.pause()
        }

        print(failures == 0 ? "Playback checks passed" : "\(failures) playback checks failed")
        exit(failures == 0 ? 0 : 1)
    }
}
