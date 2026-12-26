import Foundation

/// Identifiers for transient remote tracks (`remote://<resolver>/<id>`).
/// Remote IDs never collide with file paths and are never persisted to the
/// local library snapshot, favorites, play counts or resume positions.
nonisolated enum RemoteTrackID {
    static let scheme = "remote://"

    private static let externalIDAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/#?"))

    static func make(resolverID: String, externalID: String) -> String {
        let encoded = externalID.addingPercentEncoding(withAllowedCharacters: externalIDAllowed) ?? externalID
        return "\(scheme)\(resolverID)/\(encoded)"
    }

    static func isRemote(_ id: String) -> Bool {
        id.hasPrefix(scheme)
    }

    static func parse(_ id: String) -> (resolverID: String, externalID: String)? {
        guard id.hasPrefix(scheme) else { return nil }
        let rest = id.dropFirst(scheme.count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let resolverID = String(rest[..<slash])
        let rawExternalID = String(rest[rest.index(after: slash)...])
        guard !resolverID.isEmpty, !rawExternalID.isEmpty else { return nil }
        let externalID = rawExternalID.removingPercentEncoding ?? rawExternalID
        return (resolverID, externalID)
    }
}

/// A recommended track to resolve against local files or external sources.
nonisolated struct TrackCandidate: Hashable, Sendable {
    let title: String
    let artist: String
    var album: String?
    var duration: TimeInterval?

    init(title: String, artist: String, album: String? = nil, duration: TimeInterval? = nil) {
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
    }
}

/// A search result returned by a `TrackResolver`.
nonisolated struct ResolverMatch: Hashable, Sendable {
    let externalID: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let artworkURL: URL?
    let artworkHeaders: [String: String]
    let externalPageURL: URL?
    let isPreview: Bool

    init(
        externalID: String,
        title: String,
        artist: String,
        album: String = "",
        duration: TimeInterval = 0,
        artworkURL: URL? = nil,
        artworkHeaders: [String: String] = [:],
        externalPageURL: URL? = nil,
        isPreview: Bool = false
    ) {
        self.externalID = externalID
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.artworkURL = artworkURL
        self.artworkHeaders = artworkHeaders
        self.externalPageURL = externalPageURL
        self.isPreview = isPreview
    }
}

/// A playable remote audio stream resolved on demand right before playback.
nonisolated struct ResolvedStream: Hashable, Sendable {
    let url: URL
    let headers: [String: String]
    let contentType: String?
    let expiresAt: Date?
    let isPreview: Bool

    init(
        url: URL,
        headers: [String: String] = [:],
        contentType: String? = nil,
        expiresAt: Date? = nil,
        isPreview: Bool = false
    ) {
        self.url = url
        self.headers = headers
        self.contentType = contentType
        self.expiresAt = expiresAt
        self.isPreview = isPreview
    }

    func isExpired(at date: Date = Date(), leeway: TimeInterval = 15) -> Bool {
        guard let expiresAt else { return false }
        return date.addingTimeInterval(leeway) >= expiresAt
    }
}

/// In-memory metadata for a remote track currently in a radio/preview session.
nonisolated struct RemoteTrackMeta: Identifiable, Hashable, Sendable {
    let id: String
    let resolverID: String
    let externalID: String
    let track: Track
    let artworkURL: URL?
    let artworkHeaders: [String: String]
    let externalPageURL: URL?
    let isPreview: Bool

    init(resolverID: String, match: ResolverMatch) {
        let id = RemoteTrackID.make(resolverID: resolverID, externalID: match.externalID)
        self.id = id
        self.resolverID = resolverID
        self.externalID = match.externalID
        self.track = Track(
            path: id,
            title: match.title,
            artist: match.artist,
            album: match.album,
            duration: match.duration,
            chapters: []
        )
        self.artworkURL = match.artworkURL
        self.artworkHeaders = match.artworkHeaders
        self.externalPageURL = match.externalPageURL
        self.isPreview = match.isPreview
    }
}

/// Minimal external track source contract. Resolvers search and yield
/// playable streams, and may optionally provide native seed-based recommendations.
nonisolated protocol TrackResolver: Sendable {
    var id: String { get }
    var displayName: String { get }
    func search(_ candidate: TrackCandidate) async throws -> [ResolverMatch]
    func resolveStream(externalID: String) async throws -> ResolvedStream
    func recommend(seeds: [TrackCandidate], count: Int) async throws -> [ResolverMatch]
}

extension TrackResolver {
    func recommend(seeds: [TrackCandidate], count: Int) async throws -> [ResolverMatch] {
        []
    }
}

nonisolated enum ResolverError: LocalizedError, Sendable {
    case unknownResolver(String)
    case trackNotFound
    case streamUnavailable(String)
    case invalidResponse
    case timedOut

    var errorDescription: String? {
        switch self {
        case .unknownResolver(let id): "Unknown music source: \(id)"
        case .trackNotFound: "Track unavailable"
        case .streamUnavailable(let reason): reason
        case .invalidResponse: "Invalid response from source"
        case .timedOut: "Source request timed out"
        }
    }
}

/// Network/resolution state exposed by `PlayerEngine` for remote playback.
nonisolated enum PlaybackLoadState: Equatable, Sendable {
    case idle
    case resolving
    case buffering
    case failed(String)

    var isLoading: Bool {
        switch self {
        case .resolving, .buffering: true
        case .idle, .failed: false
        }
    }

    var statusText: String? {
        switch self {
        case .idle: nil
        case .resolving: "Loading…"
        case .buffering: "Buffering…"
        case .failed(let message): message
        }
    }
}
