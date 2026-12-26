import Foundation

/// Central registry of track resolvers with short-lived stream URL caching.
actor ResolverRegistry {
    private var resolvers: [String: any TrackResolver] = [:]
    private var streamCache: [String: ResolvedStream] = [:]

    let previewResolver: ITunesPreviewResolver

    init(previewResolver: ITunesPreviewResolver = ITunesPreviewResolver()) {
        self.previewResolver = previewResolver
        self.resolvers[previewResolver.id] = previewResolver
    }

    func register(_ resolver: any TrackResolver) {
        resolvers[resolver.id] = resolver
    }

    func unregister(_ id: String) {
        resolvers.removeValue(forKey: id)
        streamCache = streamCache.filter { !$0.key.hasPrefix("\(id)|") }
    }

    func resolver(for id: String) -> (any TrackResolver)? {
        resolvers[id]
    }

    func allResolvers() -> [any TrackResolver] {
        Array(resolvers.values)
    }

    /// Resolvers in lookup priority order. When `preferredID` is set, that source
    /// is tried first; `allowPreviewFallback` controls whether the built-in 30s
    /// iTunes preview resolver is appended as a fallback.
    func orderedResolvers(
        preferredID: String? = nil,
        allowPreviewFallback: Bool = true
    ) -> [any TrackResolver] {
        if let preferredID {
            if preferredID == previewResolver.id {
                return [previewResolver]
            }
            var ordered: [any TrackResolver] = []
            if let preferred = resolvers[preferredID] {
                ordered.append(preferred)
            }
            if allowPreviewFallback {
                ordered.append(previewResolver)
            }
            return ordered
        }
        let external = resolvers.values
            .filter { $0.id != previewResolver.id }
            .sorted { $0.id < $1.id }
        return allowPreviewFallback ? external + [previewResolver] : external
    }

    /// Resolves a playable stream for `meta`, reusing cached URLs until near expiry
    /// unless `forceRefresh` is requested (e.g. after a 403 / expired link failure).
    func resolveStream(for meta: RemoteTrackMeta, forceRefresh: Bool = false) async throws -> ResolvedStream {
        let cacheKey = "\(meta.resolverID)|\(meta.externalID)"
        if !forceRefresh, let cached = streamCache[cacheKey], !cached.isExpired() {
            return cached
        }
        guard let resolver = resolvers[meta.resolverID] else {
            throw ResolverError.unknownResolver(meta.resolverID)
        }
        let resolved = try await resolver.resolveStream(externalID: meta.externalID)
        streamCache[cacheKey] = resolved
        return resolved
    }

    func invalidateStream(for meta: RemoteTrackMeta) {
        streamCache.removeValue(forKey: "\(meta.resolverID)|\(meta.externalID)")
    }
}
