import Foundation
import Observation

nonisolated enum OnlineSearchPhase: Equatable, Sendable {
    case idle
    case searching
    case results([RemoteTrackMeta])
    case empty
    case failed(String)
}

/// Searches external music sources when a local library search yields no matches.
@Observable
final class OnlineSearchStore {
    private(set) var phase: OnlineSearchPhase = .idle
    private(set) var searchedQuery = ""
    private(set) var activeSourceID = ""

    private var explicitSourceID: String? = UserDefaults.standard.string(forKey: OnlineSearchStore.savedSourceKey)
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    private static let savedSourceKey = "onlineSearchSource"

    /// Downloadable sources (full tracks); falls back to all sources if none are downloadable.
    func availableSources(from sources: ResolverPluginManager) -> [MusicSource] {
        let downloadable = sources.downloadableSources
        return downloadable.isEmpty ? sources.availableSources : downloadable
    }

    /// Picks the source to search:
    /// 1. User's explicit online-search choice (if still installed)
    /// 2. Currently selected Radio source (if downloadable)
    /// 3. First downloadable source (YouTube Music)
    func resolvedSourceID(from sources: ResolverPluginManager) -> String {
        let candidates = availableSources(from: sources)
        let validIDs = Set(candidates.map(\.id))
        if let explicitSourceID, validIDs.contains(explicitSourceID) {
            return explicitSourceID
        }
        if validIDs.contains(sources.selectedSourceID) {
            return sources.selectedSourceID
        }
        return candidates.first?.id ?? sources.selectedSourceID
    }

    func selectedSource(from sources: ResolverPluginManager) -> MusicSource {
        let id = resolvedSourceID(from: sources)
        return sources.availableSources.first(where: { $0.id == id }) ?? sources.selectedSource
    }

    func selectSource(_ sourceID: String, query: String, artistOnly: Bool = false, sources: ResolverPluginManager) {
        explicitSourceID = sourceID
        UserDefaults.standard.set(sourceID, forKey: Self.savedSourceKey)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, phase != .idle {
            search(query: trimmed, artistOnly: artistOnly, sourceID: sourceID, sources: sources)
        } else {
            activeSourceID = sourceID
        }
    }

    func search(
        query: String,
        artistOnly: Bool = false,
        sourceID: String? = nil,
        sources: ResolverPluginManager
    ) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            reset()
            return
        }
        let targetSourceID = sourceID ?? resolvedSourceID(from: sources)
        activeSourceID = targetSourceID

        searchTask?.cancel()
        generation &+= 1
        let currentGen = generation
        searchedQuery = trimmed
        phase = .searching

        let candidate = artistOnly
            ? TrackCandidate(title: "", artist: trimmed)
            : TrackCandidate(title: trimmed, artist: "")

        searchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let resolver = try await sources.resolver(for: targetSourceID)
                guard !Task.isCancelled, self.generation == currentGen else { return }
                let matches = try await resolver.search(candidate)
                guard !Task.isCancelled, self.generation == currentGen else { return }

                var seen = Set<String>()
                let metas = matches.compactMap { match -> RemoteTrackMeta? in
                    let meta = RemoteTrackMeta(resolverID: resolver.id, match: match)
                    return seen.insert(meta.id).inserted ? meta : nil
                }
                self.phase = metas.isEmpty ? .empty : .results(metas)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.generation == currentGen else { return }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func reset() {
        searchTask?.cancel()
        searchTask = nil
        generation &+= 1
        searchedQuery = ""
        phase = .idle
    }
}
