import Observation

/// In-memory registry of transient remote tracks for the active session.
/// Nothing stored here is written to disk.
@Observable
final class EphemeralTrackStore {
    private(set) var items: [String: RemoteTrackMeta] = [:]

    func register(_ meta: RemoteTrackMeta) {
        items[meta.id] = meta
    }

    func register(_ metas: [RemoteTrackMeta]) {
        for meta in metas { items[meta.id] = meta }
    }

    func meta(for id: String) -> RemoteTrackMeta? {
        items[id]
    }

    func track(for id: String) -> Track? {
        items[id]?.track
    }

    func remove(_ id: String) {
        items.removeValue(forKey: id)
    }

    /// Drops entries not referenced by `ids`, keeping memory bounded across sessions.
    func prune(keeping ids: Set<String>) {
        guard !items.isEmpty else { return }
        items = items.filter { ids.contains($0.key) }
    }

    func clear() {
        items.removeAll()
    }
}
