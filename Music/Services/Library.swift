import Foundation
import Observation

/// The local copy of the PocketBase library, plus songs saved from Radio, which exist only on this
/// phone. Loads instantly from disk, then syncs.
@Observable
final class Library {
    enum SyncState: Equatable {
        case idle
        case syncing(done: Int, total: Int)
        case failed(String)
    }

    /// Everything, newest first.
    private(set) var tracks: [Track] = []
    private var synced: [Track] = [] { didSet { merge() } }
    private var saved: [Track] = [] { didSet { merge() } }
    private(set) var syncState: SyncState = .idle
    private(set) var lastSynced: Date?

    private let fileURL: URL
    private let savedURL: URL

    private struct Snapshot: Codable {
        var tracks: [Track]
        var syncedAt: Date
    }

    init() {
        let dir = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appending(path: "library.json")
        savedURL = dir.appending(path: "saved.json")
        if let data = try? Data(contentsOf: fileURL),
           let snap = try? JSONDecoder().decode(Snapshot.self, from: data) {
            synced = snap.tracks
            lastSynced = snap.syncedAt
        }
        if let data = try? Data(contentsOf: savedURL),
           let list = try? JSONDecoder().decode([Track].self, from: data) {
            saved = list
        }
        merge()   // observers don't run during init
    }

    private func merge() {
        tracks = (saved + synced).sorted { $0.created > $1.created }
    }

    // MARK: Songs from Radio

    func isSaved(_ track: Track) -> Bool { saved.contains { $0.id == track.id } }

    /// Whether the last sync found anything; an empty answer is no reason to clear downloads.
    var hasSyncedTracks: Bool { !synced.isEmpty }

    /// Adds a song from Radio to the library.
    func save(_ track: Track) {
        guard track.remote != nil, !isSaved(track) else { return }
        var track = track
        // Same format as PocketBase, so they sort together.
        track.created = Date.now.formatted(Date.ISO8601FormatStyle(dateTimeSeparator: .space, includingFractionalSeconds: true))
        saved.append(track)
        persistSaved()
    }

    func removeSaved(_ track: Track) {
        saved.removeAll { $0.id == track.id }
        persistSaved()
    }

    private func persistSaved() {
        if let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: savedURL, options: .atomic)
        }
    }

    // MARK: Sync

    func tracks(of kind: TrackKind) -> [Track] {
        tracks.filter { $0.type == kind }
    }

    func count(of kind: TrackKind) -> Int {
        tracks.reduce(0) { $0 + ($1.type == kind ? 1 : 0) }
    }

    var isSyncing: Bool {
        if case .syncing = syncState { return true }
        return false
    }

    func sync() async {
        guard !isSyncing else { return }
        syncState = .syncing(done: 0, total: max(synced.count, 1))
        do {
            var all: [Track] = []
            var page = 1
            var totalPages = 1
            repeat {
                let result = try await PocketBase.fetchPage(page)
                all += result.items
                totalPages = result.totalPages
                syncState = .syncing(done: all.count, total: max(result.totalItems, 1))
                page += 1
            } while page <= totalPages

            synced = all
            lastSynced = .now
            syncState = .idle
            persist()
        } catch is CancellationError {
            syncState = .idle
        } catch {
            syncState = .failed(error.localizedDescription)
        }
    }

    private func persist() {
        guard let lastSynced else { return }
        let snap = Snapshot(tracks: synced, syncedAt: lastSynced)
        if let data = try? JSONEncoder().encode(snap) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
