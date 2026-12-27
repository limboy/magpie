import AVFoundation
import CryptoKit
import Foundation
import Observation

struct Lyrics: Codable, Hashable, Sendable {
    enum Source: String, Codable, Sendable { case library, lrclib }
    let lines: [LyricLine]
    let source: Source
}

nonisolated extension [LyricLine] {
    private static let creditMarkers = ["lyrics by", "composed by", "arranged by", "produced by",
                                        "作词", "作曲", "编曲", "制作人", "詞：", "曲：", "词：", "作詞", "編曲"]

    /// Only the lines that are sung: no pauses, and without the "Title - Artist" and credits most LRC
    /// files open with.
    var sung: [LyricLine] {
        filter { !$0.text.isEmpty }.enumerated().filter { index, line in
            guard line.time < 30 else { return true }
            let lower = line.text.lowercased()
            if Self.creditMarkers.contains(where: { lower.contains($0) }) { return false }
            if index == 0 && line.time < 1 && line.text.contains(" - ") { return false }
            return true
        }.enumerated().map { LyricLine(id: $0.offset, time: $0.element.element.time, text: $0.element.element.text) }
    }
}

// MARK: - Service

/// Lyrics come from an .lrc file next to the song or the song's own tags first, then LRCLIB, whose answers
/// (including misses) are cached on disk.
@Observable
final class LyricsService {
    enum State: Equatable {
        case loading
        case loaded(Lyrics)
        case unavailable
    }

    private(set) var states: [String: State] = [:]
    private var inFlight: Set<String> = []
    @ObservationIgnored private let library: Library
    private static let lrclib = LRCLIB(userAgent: "Music/1.0 (iOS)", syncedOnly: true, durationTolerance: 10)

    private let cacheDir: URL = {
        let caches = URL.cachesDirectory
        try? FileManager.default.removeItem(at: caches.appending(path: "lyrics"))   // old BetterLyrics cache
        let dir = caches.appending(path: "lyrics-lrclib", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    init(library: Library) {
        self.library = library
    }

    private struct CacheEntry: Codable {
        let lyrics: Lyrics?
        let fetchedAt: Date
    }

    func state(for track: Track) -> State {
        states[track.id] ?? .loading
    }

    func load(_ track: Track) async {
        if let s = states[track.id], s != .loading { return }
        guard !inFlight.contains(track.id) else { return }
        inFlight.insert(track.id)
        defer { inFlight.remove(track.id) }

        // The song is still on its way from iCloud. This is called again once its title is certain.
        guard library.hasRead(track) else { return }

        // 1. The user's own
        if let file = library.file(for: track), let url = library.url(for: file),
           let lines = await Self.ownLyrics(url, isLocal: library.isLocal(file)) {
            states[track.id] = .loaded(Lyrics(lines: lines, source: .library))
            return
        }

        // 2. Disk cache (misses are re-tried after a week)
        let file = cacheDir.appending(path: Self.cacheName(track))
        if let data = try? Data(contentsOf: file),
           let entry = try? JSONDecoder().decode(CacheEntry.self, from: data),
           entry.lyrics != nil || entry.fetchedAt.timeIntervalSinceNow > -7 * 86_400 {
            states[track.id] = entry.lyrics.map(State.loaded) ?? .unavailable
            return
        }

        // 3. LRCLIB
        states[track.id] = .loading
        let answer = await Self.lrclib.find(title: track.title, artist: track.artist, album: track.album,
                                            duration: track.seconds > 0 ? track.seconds : nil)
        if case .failed = answer {
            states[track.id] = .unavailable   // not cached; will retry next time
            return
        }
        var lyrics: Lyrics?
        if case .found(let record) = answer {
            let lines = LRC.parse(record.syncedLyrics ?? "").sung
            if !lines.isEmpty { lyrics = Lyrics(lines: lines, source: .lrclib) }
        }
        states[track.id] = lyrics.map(State.loaded) ?? .unavailable
        save(CacheEntry(lyrics: lyrics, fetchedAt: .now), to: file)
    }

    /// Only lyrics with times count; plain text can't be followed along.
    @concurrent private static func ownLyrics(_ song: URL, isLocal: Bool) async -> [LyricLine]? {
        let sidecar = song.deletingPathExtension().appendingPathExtension("lrc")
        if FileManager.default.fileExists(atPath: sidecar.path), (try? await CloudFile.fetch(sidecar)) != nil,
           let data = try? Data(contentsOf: sidecar), let text = LRC.decode(data) {
            let lines = LRC.parse(text).sung
            if !lines.isEmpty { return lines }
        }
        guard isLocal, let text = try? await AVURLAsset(url: song).load(.lyrics) else { return nil }
        let lines = LRC.parse(text).sung
        return lines.isEmpty ? nil : lines
    }

    /// Track IDs are paths, which can't be file names.
    private static func cacheName(_ track: Track) -> String {
        SHA256.hash(data: Data(track.id.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    private func save(_ entry: CacheEntry, to file: URL) {
        if let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: file, options: .atomic)
        }
    }
}
