import Foundation

/// Analyzed traits shared across the selected seed tracks.
nonisolated struct SeedProfile: Hashable, Sendable {
    let seedTitles: [String]
    let seedArtists: [String]
    let genres: [String]
    let era: String?
    let summary: String
}

/// Output of one recommendation round: the analyzed seed profile plus candidate tracks.
nonisolated struct RadioBatch: Sendable {
    let profile: SeedProfile
    let candidates: [TrackCandidate]
}

/// Lifecycle state of the active radio session.
nonisolated enum RadioPhase: Equatable, Sendable {
    case inactive
    case analyzing(seedCount: Int)
    case active
    case refilling
    case failed(String)

    var isRunning: Bool {
        switch self {
        case .analyzing, .active, .refilling: true
        case .inactive, .failed: false
        }
    }
}

/// Recommendation engine contract, decoupled from where audio streams come from.
/// Future recommenders (e.g. LLM, Last.fm, local acoustic embeddings) implement this.
nonisolated protocol RadioRecommender: Sendable {
    func recommend(
        seeds: [Track],
        excludingKeys: Set<String>,
        count: Int
    ) async throws -> RadioBatch
}

nonisolated enum RadioError: LocalizedError, Sendable {
    case noValidSeeds
    case noRecommendations

    var errorDescription: String? {
        switch self {
        case .noValidSeeds: "Select at least one song with a title or artist"
        case .noRecommendations: "Couldn't find related tracks for this selection"
        }
    }
}
