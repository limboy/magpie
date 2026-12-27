import CryptoKit
import Foundation

nonisolated enum Lyrics: Equatable, Sendable {
    case synced([LyricLine])
    case plain(String)
    case none
}

/// Finds lyrics for a track: a sidecar `.lrc` next to the file first, then
/// LRCLIB (https://lrclib.net). Results — including "not found" — are cached
/// on disk, keyed by the metadata used to look them up.
nonisolated enum LyricsService {
    private static let lrclib = LRCLIB(userAgent: "Magpie (https://github.com/limboy/magpie)")

    private static let cacheDirectory: URL = {
        let url = Storage.directory.appendingPathComponent("lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    @concurrent static func lyrics(for track: Track, ignoreDuration: Bool = false) async -> Lyrics {
        // An audiobook chapter has no song to look up, and a book's .lrc is
        // timed against the whole file rather than the chapter.
        guard ChapterID.parse(track.path) == nil else { return .none }
        let isRemote = RemoteTrackID.isRemote(track.path)
        if !isRemote {
            let sidecar = track.url.deletingPathExtension().appendingPathExtension("lrc")
            if let data = try? Data(contentsOf: sidecar), let text = LRC.decode(data) {
                // Timed lines play in sync; an .lrc without timestamps shows as plain text.
                return parse(LRCLIB.Record(syncedLyrics: text, plainLyrics: LRC.plainText(text)))
            }
        }

        let cacheURL = cacheDirectory.appendingPathComponent(signature(track, ignoreDuration: ignoreDuration) + ".json")
        if let data = try? Data(contentsOf: cacheURL),
           let record = try? JSONDecoder().decode(LRCLIB.Record.self, from: data) {
            return parse(record)
        }

        let duration = !ignoreDuration && track.duration > 0 ? track.duration : nil
        let record: LRCLIB.Record
        switch await lrclib.find(title: track.title, artist: track.artist, album: track.album, duration: duration) {
        case .found(let found): record = found
        case .notFound: record = LRCLIB.Record()
        case .failed: return .none   // not cached, so it retries
        }
        if let data = try? JSONEncoder().encode(record) {
            try? data.write(to: cacheURL, options: .atomic)
        }
        return parse(record)
    }

    private static func signature(_ track: Track, ignoreDuration: Bool) -> String {
        let prefix = RemoteTrackID.isRemote(track.path) ? "remote" : track.path
        let length = ignoreDuration ? 0 : Int(track.duration.rounded())
        let key = "\(prefix)|\(track.title)|\(track.artist)|\(track.album)|\(length)"
        return Insecure.SHA1.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func parse(_ record: LRCLIB.Record) -> Lyrics {
        if let synced = record.syncedLyrics {
            let lines = LRC.parse(synced)
            if !lines.isEmpty { return .synced(lines) }
        }
        if let plain = record.plainLyrics?.trimmingCharacters(in: .whitespacesAndNewlines), !plain.isEmpty {
            return .plain(plain)
        }
        return .none
    }
}

/// Lyrics already loaded this session, so a lyrics view can show them the
/// moment it appears (e.g. as the player slides in) instead of loading.
final class LyricsCache {
    static let shared = LyricsCache()
    private var values: [String: Lyrics] = [:]
    var isPreview: ((String) -> Bool)?

    static func key(_ track: Track) -> String {
        "\(track.path)|\(track.title)|\(track.artist)|\(Int(track.duration))"
    }

    func cached(_ track: Track) -> Lyrics? { values[Self.key(track)] }

    func load(_ track: Track) async -> Lyrics {
        if let value = cached(track) { return value }
        let ignoreDuration = isPreview?(track.path) ?? false
        let value = await LyricsService.lyrics(for: track, ignoreDuration: ignoreDuration)
        values[Self.key(track)] = value
        return value
    }
}
