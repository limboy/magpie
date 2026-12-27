import Foundation
import Observation

/// Plays an endless station built around one track.
///
/// YouTube Music recommends the songs. Ones that are in the library play from there; the rest are
/// streamed. The queue is topped up as it runs low, following what has been playing lately.
@Observable
final class Radio {
    private enum Phase { case inactive, loading, active, refilling }

    private var phase = Phase.inactive
    /// The track the station started from.
    private(set) var seed: Track?
    /// Why radio stopped, to show to the user.
    var errorMessage: String?

    var isActive: Bool { phase != .inactive }
    var isLoading: Bool { phase == .loading || phase == .refilling }

    @ObservationIgnored private let player: Player
    @ObservationIgnored private let library: Library
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var recent: [Track] = []
    /// Songs the station already had, by `SongMatcher.key`.
    @ObservationIgnored private var heard: Set<String> = []

    private static let firstBatch = 20
    private static let nextBatch = 12
    private static let refillThreshold = 3

    init(player: Player, library: Library) {
        self.player = player
        self.library = library
        player.onTrackChange = { [weak self] in self?.trackChanged() }
        player.onQueueExhausted = { [weak self] in self?.refill() }
        player.onRadioInterrupted = { [weak self] in self?.reset() }
    }

    func toggle() {
        if isActive {
            stop()
        } else if let track = player.current {
            start(from: track)
        }
    }

    /// Plays `track`, or lets it carry on if it's already playing, and follows it with similar songs.
    func start(from track: Track, in list: [Track] = []) {
        reset()
        seed = track
        phase = .loading
        errorMessage = nil
        heard = [SongMatcher.key(title: track.title, artist: track.artist)]
        player.startRadio(from: track, in: list)
        recent = [track]
        load(from: [track], count: Self.firstBatch)
    }

    /// Goes back to the queue from before. The current song plays to its end.
    func stop() {
        guard isActive else { return }
        reset()
        player.endRadio()
    }

    private func reset() {
        task?.cancel()
        phase = .inactive
        seed = nil
        recent = []
        heard = []
    }

    // MARK: Queue

    private func trackChanged() {
        guard isActive, let track = player.current else { return }
        if recent.last?.id != track.id { recent = recent.suffix(5) + [track] }
        if player.upNext.count < Self.refillThreshold { refill() }
    }

    private func refill() {
        guard phase == .active, let seed else { return }
        phase = .refilling
        // Mostly what's playing now, with the first track to keep the station from drifting off.
        var seeds: [Track] = []
        for track in recent.suffix(2).reversed() + [seed] where !seeds.contains(where: { $0.id == track.id }) {
            seeds.append(track)
        }
        load(from: seeds, count: Self.nextBatch)
    }

    private func load(from seeds: [Track], count: Int) {
        let folder = seed?.folder
        let isFirst = phase == .loading
        task = Task { [weak self, library] in
            var tracks: [Track] = []
            var message = "Couldn’t find songs similar to this one."
            do {
                let songs = try await Self.recommend(from: seeds)
                guard let self, !Task.isCancelled else { return }
                let picked = Self.pick(count, from: songs, heard: self.heard)
                tracks = await Self.preferLibrary(picked, library.tracks, folder: folder)
            } catch {
                message = "Couldn’t reach YouTube Music. \(error.localizedDescription)"
            }
            guard let self, !Task.isCancelled else { return }

            var queued = Set(self.player.queue.map(\.id))
            tracks = tracks.filter { queued.insert($0.id).inserted }
            for track in tracks { self.heard.insert(SongMatcher.key(title: track.title, artist: track.artist)) }

            // With songs still to play, a failed refill can wait for the next track change.
            if tracks.isEmpty, isFirst || self.player.isAwaitingRadio {
                self.errorMessage = message
                self.stop()
            } else {
                self.phase = .active
                self.player.appendRadio(tracks)
            }
        }
    }

    // MARK: Recommendations

    /// Stations for each seed, interleaved. Fails only if none of them could be loaded.
    @concurrent private static func recommend(from seeds: [Track]) async throws -> [YouTubeSong] {
        let results = await withTaskGroup(of: (Int, Result<[YouTubeSong], Error>).self) { group in
            for (i, track) in seeds.enumerated() {
                group.addTask {
                    do { return (i, .success(try await station(for: track))) } catch { return (i, .failure(error)) }
                }
            }
            return await group.reduce(into: [Int: Result<[YouTubeSong], Error>]()) { $0[$1.0] = $1.1 }
        }
        let ordered = seeds.indices.compactMap { results[$0] }
        let stations = ordered.compactMap { try? $0.get() }
        if stations.isEmpty, let first = ordered.first { return try first.get() }
        let longest = stations.map(\.count).max() ?? 0
        return (0..<longest).flatMap { i in stations.compactMap { $0.indices.contains(i) ? $0[i] : nil } }
    }

    @concurrent private static func station(for track: Track) async throws -> [YouTubeSong] {
        let youtube = YouTubeMusic.shared
        let chinese = YouTubeMusic.hasCJK(track.title + track.artist)
        if let videoID = track.videoID {
            return try await youtube.station(for: videoID, chinese: chinese)
        }
        guard let song = try await youtube.find(title: track.title, artist: track.artist) else { return [] }
        return try await youtube.station(for: song.videoID, chinese: chinese)
    }

    /// New songs only, at most two per artist and apart from each other where possible.
    nonisolated private static func pick(_ count: Int, from songs: [YouTubeSong], heard: Set<String>) -> [YouTubeSong] {
        var seen = heard
        var remaining = songs.filter { seen.insert(SongMatcher.key(title: $0.title, artist: $0.artist)).inserted }
            .map { (song: $0, artist: SongMatcher.artist($0.artist)) }
        var picked: [(song: YouTubeSong, artist: String)] = []
        while picked.count < count, !remaining.isEmpty {
            let allowed = { (artist: String) in picked.count { $0.artist == artist } < 2 }
            let last = picked.suffix(2).map(\.artist)
            let next = remaining.firstIndex { allowed($0.artist) && !last.contains($0.artist) }
                ?? remaining.firstIndex { allowed($0.artist) }
                ?? 0
            picked.append(remaining.remove(at: next))
        }
        return picked.map(\.song)
    }

    /// Swaps in the library's own track wherever it has the song.
    @concurrent private static func preferLibrary(_ songs: [YouTubeSong], _ library: [Track], folder: Location?) async -> [Track] {
        let byTitle = Dictionary(grouping: library) { SongMatcher.title($0.title) }
        return songs.map { song in
            library.first { $0.videoID == song.videoID }
                ?? byTitle[SongMatcher.title(song.title)]?.first {
                    SongMatcher.sameArtist($0.artist, $0.seconds, song.artist, song.duration)
                }
                ?? Track(song, folder: folder)
        }
    }
}
