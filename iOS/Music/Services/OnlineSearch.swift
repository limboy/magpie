import Foundation
import Observation

/// Searches YouTube Music when a local library search yields no matches.
@Observable
final class OnlineSearch {
    enum Phase: Equatable {
        case idle
        case searching
        case results([Track])
        case empty
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    private(set) var query = ""

    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    func search(_ rawQuery: String, folder: Location?) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset()
            return
        }
        task?.cancel()
        generation &+= 1
        let current = generation
        query = trimmed
        phase = .searching

        task = Task { [weak self] in
            guard let self else { return }
            do {
                let songs = try await YouTubeMusic.shared.search(trimmed)
                guard !Task.isCancelled, self.generation == current else { return }
                var seen = Set<String>()
                let tracks = songs.compactMap { song -> Track? in
                    guard seen.insert(song.videoID).inserted else { return nil }
                    return Track(song, folder: folder)
                }
                self.phase = tracks.isEmpty ? .empty : .results(tracks)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.generation == current else { return }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    /// Updates the destination folder on existing search results when the user picks another folder.
    func updateFolder(_ folder: Location?) {
        guard case .results(let tracks) = phase else { return }
        phase = .results(tracks.map { track in
            var copy = track
            copy.folder = folder
            return copy
        })
    }

    func reset() {
        task?.cancel()
        task = nil
        generation &+= 1
        query = ""
        phase = .idle
    }
}
