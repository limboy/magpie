import Foundation
import Observation

/// Orchestrates radio sessions: analyzes 1..N seed tracks, prefers native
/// recommendations from the selected music source (e.g. YouTube Music / NetEase)
/// when available, falls back to `GraphRadioRecommender` + cross-source matching,
/// prefers local library files when enabled, and refills automatically.
@Observable
final class RadioCoordinator {
    private(set) var phase: RadioPhase = .inactive
    private(set) var profile: SeedProfile?
    private(set) var localHitCount = 0
    private(set) var externalHitCount = 0

    let downloader = TrackDownloader()

    var isActive: Bool { phase.isRunning }
    var primarySeedPath: String? { seeds.first?.path }

    var currentDownloadFolderName: String? {
        library.currentDownloadTarget(fallbackSeedPath: primarySeedPath)?.folder.lastPathComponent
    }

    func downloadToCurrentFolder(_ remoteID: String) {
        guard let meta = library.remoteMeta(for: remoteID) else { return }
        downloadToCurrentFolder(meta)
    }

    func downloadToCurrentFolder(_ meta: RemoteTrackMeta) {
        guard let target = library.currentDownloadTarget(fallbackSeedPath: primarySeedPath) else { return }
        download(meta, to: target.folder, collectionID: target.collectionID)
    }

    func download(_ meta: RemoteTrackMeta, to folder: URL, collectionID: UUID?) {
        let library = self.library
        downloader.download(
            meta: meta,
            to: folder,
            resolvers: player.resolvers,
            sources: sources
        ) { savedURL in
            if let collectionID {
                await library.add([savedURL], to: collectionID)
            } else {
                await library.refresh()
            }
        }
    }

    func canDownloadToCurrentFolder(_ remoteID: String) -> Bool {
        guard let meta = library.remoteMeta(for: remoteID) else { return false }
        return canDownloadToCurrentFolder(meta)
    }

    func canDownloadToCurrentFolder(_ meta: RemoteTrackMeta) -> Bool {
        guard downloader.canDownload(meta) else { return false }
        return library.currentDownloadTarget(fallbackSeedPath: primarySeedPath) != nil
    }

    private let library: LibraryStore
    private let player: PlayerEngine
    private let sources: ResolverPluginManager?
    private let recommender: any RadioRecommender

    @ObservationIgnored private var seeds: [Track] = []
    @ObservationIgnored private var playedHistory: [Track] = []
    @ObservationIgnored private var seenKeys: Set<String> = []
    @ObservationIgnored private var savedLocalQueue: (list: [String], anchor: String?)?
    @ObservationIgnored private var sessionID: UInt64 = 0
    @ObservationIgnored private var activeTask: Task<Void, Never>?
    @ObservationIgnored private var consecutiveEmptyRefills = 0
    @ObservationIgnored private var awaitingRefillAutoplay = false
    /// Whether the player's queue is radio's, rather than the one to go back to.
    @ObservationIgnored private var radioOwnsQueue = false
    @ObservationIgnored private var localIndex: (revision: Int, resolver: LocalLibraryResolver)?

    private static let initialBatchSize = 14
    private static let refillBatchSize = 10
    private static let refillThreshold = 3
    private static let maxEmptyRefills = 2
    nonisolated private static let maxConcurrentLookups = 4

    init(
        library: LibraryStore,
        player: PlayerEngine,
        sources: ResolverPluginManager? = nil,
        recommender: any RadioRecommender = GraphRadioRecommender()
    ) {
        self.library = library
        self.player = player
        self.sources = sources
        self.recommender = recommender

        player.onQueueAdvanced = { [weak self] in
            guard let self else { return }
            if case .failed = self.phase {
                self.phase = .inactive
            }
            self.awaitingRefillAutoplay = false
            self.recordCurrentInHistory()
            self.refillIfNeeded()
        }
        player.onQueueExhausted = { [weak self] autoplay in
            self?.handleQueueExhausted(autoplay: autoplay)
        }
        player.waitsAtQueueEnd = { [weak self] in
            self?.phase == .active || self?.phase == .refilling
        }
        player.onLocalPlayStarted = { [weak self] in
            self?.stop(restoreLocalQueue: false)
        }
    }

    /// Whether the player bar's Radio button can start a radio session right now.
    var canStartFromCurrentContext: Bool {
        if isActive { return true }
        return !resolveCurrentBarSeeds().isEmpty
    }

    /// Toggles Radio mode from the Now Playing bar: starts radio from the current song
    /// (keeping it playing if already playing, or starting playback if paused), or stops it if active.
    func toggleFromNowPlaying() {
        if isActive {
            stop()
            return
        }
        let barSeeds = resolveCurrentBarSeeds()
        guard !barSeeds.isEmpty else { return }
        let keepCurrent = player.isPlaying && player.currentPath != nil
        start(from: barSeeds, keepCurrentPlaying: keepCurrent)
    }

    private func resolveCurrentBarSeeds() -> [Track] {
        if let current = player.currentTrack {
            guard !current.isBook, ChapterID.parse(current.path) == nil else { return [] }
            let hasMeta = !current.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !current.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasMeta ? [current] : []
        }
        let listPaths = library.playable(library.paths(for: library.listSelection))
        return listPaths
            .filter { ChapterID.parse($0) == nil }
            .prefix(3)
            .map(library.track(for:))
            .filter { !$0.isBook }
    }

    func start(from selectedTracks: [Track], keepCurrentPlaying: Bool = false) {
        let validSeeds = selectedTracks.filter {
            !$0.isBook && ChapterID.parse($0.path) == nil &&
            (!$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
             !$0.artist.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        guard !validSeeds.isEmpty else {
            phase = .failed(RadioError.noValidSeeds.localizedDescription)
            return
        }

        // Restarting after a failure or a source change keeps the queue saved the first time.
        if !radioOwnsQueue {
            let snapshot = player.localQueueSnapshot
            savedLocalQueue = snapshot.list.isEmpty ? nil : snapshot
        }

        activeTask?.cancel()
        sessionID &+= 1
        let currentSession = sessionID
        seeds = validSeeds
        playedHistory = []
        seenKeys = Set(validSeeds.map(TrackMatcher.dedupeKey))
        consecutiveEmptyRefills = 0
        awaitingRefillAutoplay = false
        localHitCount = 0
        externalHitCount = 0
        profile = nil
        phase = .analyzing(seedCount: validSeeds.count)

        let recommender = self.recommender
        let registry = player.resolvers

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let sources = self.sources {
                    await sources.waitForActiveSourceReady()
                }
                let localResolver = await self.localResolver()
                guard !Task.isCancelled, self.sessionID == currentSession else { return }

                // 1. Try native recommendations directly from the selected music source first
                // (e.g. YouTube Music RDAMVM radio / NetEase simiSong). This preserves native
                // full-length tracks and avoids cross-language metadata mismatches.
                let nativeStarted = await self.tryNativeSourceRecommendations(
                    seedTracks: validSeeds,
                    batchSize: Self.initialBatchSize,
                    session: currentSession,
                    localResolver: localResolver,
                    registry: registry,
                    startPlayback: true,
                    keepCurrentPlaying: keepCurrentPlaying
                )
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                if nativeStarted {
                    self.phase = .active
                    return
                }

                // 2. Fall back to graph-based recommender + cross-source search.
                let batch = try await recommender.recommend(
                    seeds: validSeeds,
                    excludingKeys: self.seenKeys,
                    count: Self.initialBatchSize
                )
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                self.profile = batch.profile
                for candidate in batch.candidates {
                    self.seenKeys.insert(TrackMatcher.dedupeKey(candidate))
                }

                let started = await self.resolveAndEnqueue(
                    batch.candidates,
                    session: currentSession,
                    localResolver: localResolver,
                    registry: registry,
                    startPlayback: true,
                    keepCurrentPlaying: keepCurrentPlaying
                )
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                if started {
                    self.phase = .active
                    // Songs may have been skipped while the batch was still loading.
                    self.refillIfNeeded()
                } else {
                    self.phase = .failed("No playable matches found")
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                self.phase = .failed(error.localizedDescription)
            }
        }
    }

    func refillIfNeeded() {
        guard phase == .active,
              consecutiveEmptyRefills < Self.maxEmptyRefills,
              player.queueRemainingAfterCurrent < Self.refillThreshold,
              !seeds.isEmpty else {
            return
        }

        let currentSession = sessionID
        phase = .refilling
        let seedsSnapshot = seeds
        let refillSeeds = Array((playedHistory.suffix(2).reversed() + seedsSnapshot).prefix(3))
        let recommender = self.recommender
        let registry = player.resolvers

        activeTask?.cancel()
        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                if let sources = self.sources {
                    await sources.waitForActiveSourceReady()
                }
                let localResolver = await self.localResolver()
                guard !Task.isCancelled, self.sessionID == currentSession else { return }

                let nativeAdded = await self.tryNativeSourceRecommendations(
                    seedTracks: refillSeeds,
                    batchSize: Self.refillBatchSize,
                    session: currentSession,
                    localResolver: localResolver,
                    registry: registry,
                    startPlayback: false
                )
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                if nativeAdded {
                    self.consecutiveEmptyRefills = 0
                    self.phase = .active
                    return
                }

                let batch = try await recommender.recommend(
                    seeds: seedsSnapshot,
                    excludingKeys: self.seenKeys,
                    count: Self.refillBatchSize
                )
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                for candidate in batch.candidates {
                    self.seenKeys.insert(TrackMatcher.dedupeKey(candidate))
                }
                let addedAny = await self.resolveAndEnqueue(
                    batch.candidates,
                    session: currentSession,
                    localResolver: localResolver,
                    registry: registry,
                    startPlayback: false
                )
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                if addedAny {
                    self.consecutiveEmptyRefills = 0
                } else {
                    self.consecutiveEmptyRefills += 1
                }
                self.phase = .active
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.sessionID == currentSession else { return }
                self.consecutiveEmptyRefills += 1
                self.phase = .active
            }
        }
    }

    /// Switches the active music source. If a radio session is running (or failed),
    /// immediately restarts it from the same seed songs using the newly selected source.
    func switchSource(_ id: String) {
        sources?.selectSource(id)
        if phase != .inactive, !seeds.isEmpty {
            start(from: seeds)
        }
    }

    func stop(restoreLocalQueue: Bool = true) {
        let wasRunning = phase != .inactive
        let saved = savedLocalQueue
        savedLocalQueue = nil
        activeTask?.cancel()
        activeTask = nil
        sessionID &+= 1
        phase = .inactive
        profile = nil
        seeds.removeAll()
        playedHistory.removeAll()
        seenKeys.removeAll()
        localHitCount = 0
        externalHitCount = 0
        consecutiveEmptyRefills = 0
        awaitingRefillAutoplay = false
        radioOwnsQueue = false

        if restoreLocalQueue && wasRunning {
            let fallbackList = library.playable(library.paths(for: library.listSelection))
            let targetList = (saved?.list.isEmpty == false) ? saved!.list : fallbackList
            player.exitRadioQueue(restoring: targetList, anchor: saved?.anchor)
        }
    }

    private func handleQueueExhausted(autoplay: Bool) {
        guard isActive else { return }
        if autoplay { awaitingRefillAutoplay = true }
        // Nothing is left to play, so try again even if earlier refills failed.
        consecutiveEmptyRefills = 0
        if phase == .active {
            refillIfNeeded()
        }
    }

    /// Hands radio's first tracks to the player, after the current song if that's kept.
    private func startRadioQueue(_ ids: [String], remoteMetas: [RemoteTrackMeta], keepCurrentPlaying: Bool) {
        radioOwnsQueue = true
        if keepCurrentPlaying {
            player.setRadioQueueAfterCurrent(ids, remoteMetas: remoteMetas)
        } else {
            player.playRadioQueue(ids, remoteMetas: remoteMetas)
        }
        playAwaitedTrack(in: ids)
    }

    private func appendToRadioQueue(_ ids: [String], remoteMetas: [RemoteTrackMeta]) {
        player.appendToRadioQueue(ids, remoteMetas: remoteMetas)
        playAwaitedTrack(in: ids)
    }

    /// Carries on with the first new track if the queue ran out while waiting for it.
    private func playAwaitedTrack(in ids: [String]) {
        guard awaitingRefillAutoplay, let next = ids.first(where: { $0 != player.currentPath }) else { return }
        awaitingRefillAutoplay = false
        // Play may have been pressed on the finished song in the meantime.
        if !player.isPlaying { player.playFromQueue(next) }
    }

    // MARK: Local Library Matching

    /// The library's index, rebuilt off the main actor when its tracks change.
    private func localResolver() async -> LocalLibraryResolver {
        let revision = library.tracksRevision
        if let localIndex, localIndex.revision == revision { return localIndex.resolver }
        let resolver = await Self.buildLocalResolver(library.tracks)
        localIndex = (revision, resolver)
        return resolver
    }

    @concurrent private static func buildLocalResolver(_ tracks: [String: Track]) async -> LocalLibraryResolver {
        LocalLibraryResolver(tracks: Array(tracks.values))
    }

    /// The library file for each match, where there is one.
    @concurrent private static func localPaths(
        for matches: [ResolverMatch],
        in resolver: LocalLibraryResolver
    ) async -> [String?] {
        matches.map { match in
            let candidate = TrackCandidate(
                title: match.title,
                artist: match.artist,
                album: match.album,
                duration: match.duration
            )
            guard let path = resolver.match(candidate)?.path,
                  FileManager.default.fileExists(atPath: ChapterID.file(path)) else { return nil }
            return path
        }
    }

    // MARK: Native Source Recommendations

    private func tryNativeSourceRecommendations(
        seedTracks: [Track],
        batchSize: Int,
        session: UInt64,
        localResolver: LocalLibraryResolver,
        registry: ResolverRegistry,
        startPlayback: Bool,
        keepCurrentPlaying: Bool = false
    ) async -> Bool {
        guard let preferredID = sources?.selectedSourceID,
              preferredID != ITunesPreviewResolver.resolverID,
              let resolver = await registry.resolver(for: preferredID) else {
            return false
        }

        let seedCandidates = seedTracks.prefix(3).map {
            TrackCandidate(title: $0.title, artist: $0.artist, album: $0.album, duration: $0.duration)
        }
        guard let rawMatches = try? await resolver.recommend(seeds: seedCandidates, count: batchSize * 2),
              !rawMatches.isEmpty else {
            return false
        }
        guard !Task.isCancelled, sessionID == session else { return false }

        if profile == nil {
            profile = await Self.buildLocalProfile(for: seeds)
        }

        let diversified = Self.diversifyNativeMatches(rawMatches, excludingKeys: seenKeys, limit: batchSize)
        guard !diversified.isEmpty else { return false }

        let preferLocal = sources?.preferLocalLibrary ?? true
        let localPaths = preferLocal ? await Self.localPaths(for: diversified, in: localResolver) : []
        guard !Task.isCancelled, sessionID == session else { return false }

        var existingQueueIDs: Set<String> = startPlayback ? [] : Set(player.queue)
        var idsToEnqueue: [String] = []
        var remoteMetas: [RemoteTrackMeta] = []

        for (index, match) in diversified.enumerated() {
            let key = SongMatcher.key(title: match.title, artist: match.artist)
            seenKeys.insert(key)

            if preferLocal, let path = localPaths[index], existingQueueIDs.insert(path).inserted {
                localHitCount += 1
                idsToEnqueue.append(path)
            } else {
                let meta = RemoteTrackMeta(resolverID: resolver.id, match: match)
                if existingQueueIDs.insert(meta.id).inserted {
                    externalHitCount += 1
                    remoteMetas.append(meta)
                    idsToEnqueue.append(meta.id)
                }
            }
        }

        guard !idsToEnqueue.isEmpty else { return false }
        if startPlayback {
            startRadioQueue(idsToEnqueue, remoteMetas: remoteMetas, keepCurrentPlaying: keepCurrentPlaying)
        } else {
            appendToRadioQueue(idsToEnqueue, remoteMetas: remoteMetas)
        }
        return true
    }

    private static func diversifyNativeMatches(
        _ matches: [ResolverMatch],
        excludingKeys: Set<String>,
        limit: Int
    ) -> [ResolverMatch] {
        var unique: [ResolverMatch] = []
        var seen = excludingKeys
        for match in matches {
            let key = SongMatcher.key(title: match.title, artist: match.artist)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            unique.append(match)
        }

        var remaining = unique
        var picked: [ResolverMatch] = []
        var artistCounts: [String: Int] = [:]
        var recentArtists: [String] = []
        let maxPerArtist = 2

        while picked.count < limit, !remaining.isEmpty {
            let index = remaining.firstIndex { item in
                let artist = SongMatcher.artist(item.artist)
                return artistCounts[artist, default: 0] < maxPerArtist
                    && !recentArtists.suffix(2).contains(artist)
            } ?? remaining.firstIndex { item in
                let artist = SongMatcher.artist(item.artist)
                return artistCounts[artist, default: 0] < maxPerArtist
            } ?? 0

            let chosen = remaining.remove(at: index)
            let artist = SongMatcher.artist(chosen.artist)
            picked.append(chosen)
            artistCounts[artist, default: 0] += 1
            recentArtists.append(artist)
        }
        return picked
    }

    @concurrent private static func buildLocalProfile(for seeds: [Track]) async -> SeedProfile {
        var genreCounts: [String: Int] = [:]
        var years: [Int] = []
        for seed in seeds.prefix(4) where !RemoteTrackID.isRemote(seed.path) {
            let details = await TrackDetails.read(path: seed.path)
            if let g = details.genre?.trimmingCharacters(in: .whitespacesAndNewlines), !g.isEmpty {
                genreCounts[g, default: 0] += 1
            }
            if let y = details.year.flatMap(Int.init), (1900...2100).contains(y) {
                years.append(y)
            }
        }
        var seenArtists = Set<String>()
        let artists = seeds.map(\.artist).filter { !$0.isEmpty && seenArtists.insert($0.lowercased()).inserted }
        var seenTitles = Set<String>()
        let titles = seeds.map(\.title).filter { !$0.isEmpty && seenTitles.insert($0.lowercased()).inserted }
        let genres = genreCounts.sorted { $0.value > $1.value }.prefix(2).map(\.key)
        let era: String? = {
            let decades = Set(years.map { ($0 / 10) * 10 }).sorted()
            guard let first = decades.first, let last = decades.last else { return nil }
            return first == last ? "\(first)s" : "\(first)s–\(last)s"
        }()

        var parts: [String] = []
        if !artists.isEmpty {
            let shown = artists.prefix(2).joined(separator: ", ")
            parts.append(artists.count > 2 ? "\(shown) +\(artists.count - 2)" : shown)
        } else if let title = titles.first {
            parts.append(title)
        }
        if let genre = genres.first { parts.append(genre) }
        if let era { parts.append(era) }
        return SeedProfile(
            seedTitles: titles,
            seedArtists: artists,
            genres: genres,
            era: era,
            summary: parts.joined(separator: " · ")
        )
    }

    private func recordCurrentInHistory() {
        guard isActive, let track = player.currentTrack else { return }
        if playedHistory.last?.path != track.path {
            playedHistory.append(track)
            if playedHistory.count > 12 {
                playedHistory.removeFirst(playedHistory.count - 12)
            }
        }
    }

    // MARK: Cross-Source Candidate Resolution (Fallback)

    private enum ResolvedEntry: Sendable {
        case local(String)
        case remote(RemoteTrackMeta)
    }

    private func resolveAndEnqueue(
        _ candidates: [TrackCandidate],
        session: UInt64,
        localResolver: LocalLibraryResolver,
        registry: ResolverRegistry,
        startPlayback: Bool,
        keepCurrentPlaying: Bool = false
    ) async -> Bool {
        if let sources {
            await sources.waitForActiveSourceReady()
        }
        let preferLocal = sources?.preferLocalLibrary ?? true
        let preferredID = sources?.selectedSourceID
        let allowFallback = sources?.allowPreviewFallback ?? false
        let externalResolvers = await registry.orderedResolvers(
            preferredID: preferredID,
            allowPreviewFallback: allowFallback
        )
        var hasStarted = !startPlayback
        var addedAny = false
        var seenResolvedIDs: Set<String> = startPlayback ? [] : Set(player.queue)

        await withTaskGroup(of: ResolvedEntry?.self) { group in
            var iterator = candidates.makeIterator()
            var inflight = 0

            func enqueueNext() {
                while inflight < Self.maxConcurrentLookups, let candidate = iterator.next() {
                    inflight += 1
                    group.addTask {
                        await Self.resolveOne(
                            candidate,
                            localResolver: localResolver,
                            preferLocal: preferLocal,
                            externalResolvers: externalResolvers
                        )
                    }
                }
            }

            enqueueNext()
            while let result = await group.next() {
                inflight -= 1
                if Task.isCancelled || sessionID != session {
                    group.cancelAll()
                    return
                }
                if let entry = result {
                    let (id, metas): (String, [RemoteTrackMeta]) = switch entry {
                    case .local(let path): (path, [])
                    case .remote(let meta): (meta.id, [meta])
                    }
                    if seenResolvedIDs.insert(id).inserted {
                        if metas.isEmpty { localHitCount += 1 } else { externalHitCount += 1 }
                        addedAny = true
                        if hasStarted {
                            appendToRadioQueue([id], remoteMetas: metas)
                        } else {
                            hasStarted = true
                            startRadioQueue([id], remoteMetas: metas, keepCurrentPlaying: keepCurrentPlaying)
                            // Not active until the whole batch is in: a refill would cancel the rest.
                            phase = .refilling
                        }
                    }
                }
                enqueueNext()
            }
        }
        return addedAny
    }

    @concurrent private static func resolveOne(
        _ candidate: TrackCandidate,
        localResolver: LocalLibraryResolver,
        preferLocal: Bool,
        externalResolvers: [any TrackResolver]
    ) async -> ResolvedEntry? {
        // 1. Prefer the user's own local file if enabled and already in the library.
        if preferLocal,
           let local = localResolver.match(candidate),
           FileManager.default.fileExists(atPath: ChapterID.file(local.path)) {
            return .local(local.path)
        }
        // 2. Otherwise search external resolvers in priority order and score via TrackMatcher.
        for resolver in externalResolvers {
            guard !Task.isCancelled else { return nil }
            guard let results = try? await resolver.search(candidate), !results.isEmpty else { continue }
            if let best = TrackMatcher.bestMatch(for: candidate, in: results) {
                return .remote(RemoteTrackMeta(resolverID: resolver.id, match: best))
            }
        }
        return nil
    }
}
