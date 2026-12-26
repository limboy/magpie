import Foundation

/// Matches recommended `TrackCandidate`s against the user's local library first,
/// so songs already owned locally play natively with zero streaming overhead.
nonisolated struct LocalLibraryResolver: Sendable {
    private let byTitle: [String: [Track]]
    private let byArtist: [String: [Track]]

    init(tracks: [Track]) {
        var titleIndex: [String: [Track]] = [:]
        var artistIndex: [String: [Track]] = [:]
        for track in tracks where !track.isBook && !RemoteTrackID.isRemote(track.path) && ChapterID.parse(track.path) == nil {
            let normTitle = TrackMatcher.normalizeTitle(track.title)
            if !normTitle.isEmpty {
                titleIndex[normTitle, default: []].append(track)
            }
            for part in TrackMatcher.artistParts(track.artist) {
                artistIndex[part, default: []].append(track)
            }
        }
        self.byTitle = titleIndex
        self.byArtist = artistIndex
    }

    func match(_ candidate: TrackCandidate, minimumScore: Double = TrackMatcher.defaultLocalThreshold) -> Track? {
        var pool: [String: Track] = [:]
        let normTitle = TrackMatcher.normalizeTitle(candidate.title)
        if let hits = byTitle[normTitle] {
            for track in hits { pool[track.path] = track }
        }
        for part in TrackMatcher.artistParts(candidate.artist) {
            if let hits = byArtist[part] {
                for track in hits { pool[track.path] = track }
            }
        }
        guard !pool.isEmpty else { return nil }

        var best: (track: Track, score: Double)?
        for track in pool.values {
            let value = TrackMatcher.score(
                candidate: candidate,
                title: track.title,
                artist: track.artist,
                album: track.album,
                duration: track.duration,
                isPreview: false
            )
            guard value >= minimumScore else { continue }
            if best == nil || value > best!.score {
                best = (track, value)
            }
        }
        return best?.track
    }
}
