import AVFoundation
import AppKit
import MediaPlayer
import Observation

@Observable
final class PlayerEngine {
    private(set) var currentPath: String?
    private(set) var isPlaying = false
    private(set) var loadState: PlaybackLoadState = .idle
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    /// The play order — the source list, shuffled when shuffle is on.
    private(set) var queue: [String] = []
    /// Songs added with Play Next or Add to Queue. They play, in order, before
    /// the queue carries on.
    private(set) var upNext: [QueueEntry] = [] {
        didSet {
            UserDefaults.standard.set(
                upNext.map(\.path).filter { !RemoteTrackID.isRemote($0) },
                forKey: "upNext"
            )
        }
    }

    var volume: Double {
        didSet {
            player.volume = Float(volume)
            UserDefaults.standard.set(volume, forKey: "volume")
        }
    }
    var isMuted = false { didSet { player.isMuted = isMuted } }
    /// Playback speed, for every song. Pitch stays where it was.
    var rate: Float {
        didSet {
            UserDefaults.standard.set(rate, forKey: "playbackRate")
            player.defaultRate = rate
            if isPlaying { player.rate = rate }
            updateNowPlayingTime()
        }
    }
    static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]
    var shuffle: Bool {
        didSet {
            guard shuffle != oldValue else { return }
            UserDefaults.standard.set(shuffle, forKey: "shuffle")
            rebuildQueue()
            preloadNext()
        }
    }
    var repeatMode: RepeatMode {
        didSet {
            guard repeatMode != oldValue else { return }
            UserDefaults.standard.set(repeatMode.rawValue, forKey: "repeatMode")
            preloadNext()
        }
    }

    let library: LibraryStore
    let resolvers: ResolverRegistry

    @ObservationIgnored private let player = AVQueuePlayer()
    @ObservationIgnored private let proxy = StreamProxyServer()
    /// The item for `currentPath`. The player may already have moved past it
    /// by the time we hear it finished.
    @ObservationIgnored private var playingItem: AVPlayerItem? {
        didSet {
            guard playingItem !== oldValue else { return }
            statusObservation = playingItem.map { item in
                Self.observeStatus(item) { [weak self] id, failed in self?.itemStatusChanged(id, failed: failed) }
            }
        }
    }
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    /// Files in a row that couldn't be opened, so a queue of missing files
    /// stops rather than spins.
    @ObservationIgnored private var consecutiveFailures = 0
    private static let maxConsecutiveFailures = 20
    private static let maxRemoteConsecutiveFailures = 4
    /// Resolve the next remote track only once the current track is close to ending,
    /// so short-lived stream URLs don't expire before hand-off.
    private static let remotePreloadLeadTime: TimeInterval = 25
    /// The next track, queued behind the current one so it starts without a gap.
    @ObservationIgnored private var upcoming: (item: AVPlayerItem, path: String, fromUpNext: Bool)?
    /// The queue's place: the last song it played. Songs from Up Next don't move it.
    @ObservationIgnored private var queuePath: String?
    @ObservationIgnored private var sourceQueue: [String] = []
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var lastPositionSave = Date.distantPast
    /// Set when a track ends, so leaving it doesn't overwrite where its book carries on.
    @ObservationIgnored private var positionSettled = false
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var preloadTask: Task<Void, Never>?
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var preloadedRemoteForPath: String?
    @ObservationIgnored private var retriedStreamForCurrent = false
    /// Hooks for an active `RadioCoordinator` to refill, resume after exhaustion, or end its session.
    @ObservationIgnored var onQueueAdvanced: (() -> Void)?
    /// Called with whether the next track to arrive should start playing.
    @ObservationIgnored var onQueueExhausted: ((_ autoplay: Bool) -> Void)?
    @ObservationIgnored var onLocalPlayStarted: (() -> Void)?
    /// Whether radio is adding to the queue, so its end waits for more rather than wrapping round.
    @ObservationIgnored var waitsAtQueueEnd: (() -> Bool)?

    /// Tracks at least this long remember where you left off (audiobooks, podcasts, mixes).
    private static let resumableDuration: TimeInterval = 10 * 60

    init(library: LibraryStore, resolvers: ResolverRegistry = ResolverRegistry()) {
        self.library = library
        self.resolvers = resolvers
        let defaults = UserDefaults.standard
        volume = defaults.object(forKey: "volume") as? Double ?? 1
        shuffle = defaults.bool(forKey: "shuffle")
        repeatMode = RepeatMode(rawValue: defaults.string(forKey: "repeatMode") ?? "") ?? .off
        rate = defaults.object(forKey: "playbackRate") as? Float ?? 1
        player.volume = Float(volume)
        // play() starts at this rate.
        player.defaultRate = rate
        player.actionAtItemEnd = .advance
        upNext = (defaults.stringArray(forKey: "upNext") ?? [])
            .filter { !RemoteTrackID.isRemote($0) && FileManager.default.fileExists(atPath: ChapterID.file($0)) }
            .map { QueueEntry(path: $0) }

        timeControlObservation = Self.observeTimeControl(player) { [weak self] status in
            self?.timeControlStatusChanged(status)
        }
        observeTime()
        observeNotifications()
        configureRemoteCommands()
        restore()
    }

    var currentTrack: Track? { currentPath.map(library.track(for:)) }
    var isCurrentTrackRemote: Bool { currentPath.map(RemoteTrackID.isRemote) ?? false }
    var currentRemoteMeta: RemoteTrackMeta? { currentPath.flatMap(library.remoteMeta(for:)) }

    // MARK: Chapters

    /// Where the current track begins in its file: a chapter's start, else 0.
    private var fileOffset: TimeInterval { currentPath.flatMap(library.chapter)?.start ?? 0 }

    /// Whether `next` carries straight on from `current` in the same file.
    private static func follows(_ next: String, _ current: String) -> Bool {
        guard let next = ChapterID.parse(next), let current = ChapterID.parse(current) else { return false }
        return next.file == current.file && next.index == current.index + 1
    }

    /// Where a track's item stops: a chapter at its end, unless it's the book's last.
    private func endTime(_ path: String) -> CMTime {
        guard let chapter = library.chapter(path), let book = library.book(path),
              chapter.id + 1 < (book.chapters?.count ?? 0) else { return .invalid }
        return CMTime(seconds: chapter.end, preferredTimescale: 600)
    }

    /// What plays for a path: a book picks up in the chapter it was left in.
    private func startingPoint(_ path: String) -> (path: String, startAt: TimeInterval?) {
        guard ChapterID.parse(path) == nil, let book = library.book(path), let chapters = book.chapters else {
            return (path, resumePoint(for: path))
        }
        let position = library.position(path).flatMap { $0 > 5 && $0 < book.duration - 10 ? $0 : nil }
        let id = ChapterID.make(path, position.flatMap { Chapter.index(at: $0, in: chapters) } ?? 0)
        return (id, resumePoint(for: id))
    }

    /// The queue for a track played on its own: its whole book, if it's in one.
    private func ownQueue(_ path: String) -> [String] {
        library.book(path).map { library.chapterIDs($0.path) } ?? [path]
    }

    // MARK: Transport

    func play(_ path: String, in list: [String]) {
        onLocalPlayStarted?()
        let list = library.playable(list)
        let (path, startAt) = startingPoint(path)
        sourceQueue = list.contains(path) ? list : ownQueue(path)
        rebuildQueue(startingWith: path)
        queuePath = path
        load(path, autoplay: true, startAt: startAt)
        pruneRemoteStore()
    }

    /// Plays a transient queue of remote tracks without touching local library persistence.
    func playRemoteQueue(_ metas: [RemoteTrackMeta], startingAt index: Int = 0) {
        guard !metas.isEmpty else { return }
        let ids = metas.map(\.id)
        let startIndex = ids.indices.contains(index) ? index : 0
        playRadioQueue(Array(ids[startIndex...]) + Array(ids[..<startIndex]), remoteMetas: metas)
    }

    /// Plays a radio queue mixing local file paths and remote IDs in curated order.
    func playRadioQueue(_ ids: [String], remoteMetas: [RemoteTrackMeta] = []) {
        guard !ids.isEmpty else { return }
        library.remote.register(remoteMetas)
        sourceQueue = ids
        queue = ids
        queuePath = ids[0]
        consecutiveFailures = 0
        load(ids[0], autoplay: true)
        pruneRemoteStore()
    }

    /// Keeps the current song playing seamlessly and replaces the upcoming queue
    /// with the newly generated radio tracks.
    func setRadioQueueAfterCurrent(_ ids: [String], remoteMetas: [RemoteTrackMeta] = []) {
        guard let current = currentPath, playingItem != nil, !ids.isEmpty else {
            playRadioQueue(ids, remoteMetas: remoteMetas)
            return
        }
        library.remote.register(remoteMetas)
        let fresh = ids.filter { $0 != current }
        guard !fresh.isEmpty else { return }
        let combined = [current] + fresh
        sourceQueue = combined
        queue = combined
        queuePath = current
        preloadedRemoteForPath = nil
        preloadNext()
        pruneRemoteStore()
    }

    /// Snapshot of the current local (non-remote) queue, used to restore the playlist when leaving radio mode.
    var localQueueSnapshot: (list: [String], anchor: String?) {
        let localList = sourceQueue.filter { !RemoteTrackID.isRemote($0) }
        let localAnchor = queuePath.flatMap { RemoteTrackID.isRemote($0) ? nil : $0 }
        return (localList, localAnchor)
    }

    /// Replaces any remaining radio tracks in the queue with a local playlist and updates preloading.
    func exitRadioQueue(restoring list: [String], anchor: String?) {
        let localList = library.playable(list.filter { !RemoteTrackID.isRemote($0) })
        sourceQueue = localList
        let currentLocal = currentPath.flatMap { RemoteTrackID.isRemote($0) ? nil : $0 }
        // The current song may be radio's pick from elsewhere in the library.
        let start = currentLocal.flatMap { localList.contains($0) ? $0 : nil } ?? anchor
        rebuildQueue(startingWith: start)
        if let currentLocal, queue.contains(currentLocal) {
            queuePath = currentLocal
        } else if let anchor, let idx = queue.firstIndex(of: anchor), idx + 1 < queue.count {
            queuePath = anchor
        } else {
            queuePath = nil
        }
        preloadedRemoteForPath = nil
        preloadNext()
        pruneRemoteStore()
    }

    /// Appends newly resolved radio tracks to the end of the active queue.
    func appendToRadioQueue(_ ids: [String], remoteMetas: [RemoteTrackMeta] = []) {
        guard !ids.isEmpty else { return }
        library.remote.register(remoteMetas)
        let existing = Set(queue)
        let fresh = ids.filter { !existing.contains($0) }
        guard !fresh.isEmpty else { return }
        sourceQueue.append(contentsOf: fresh)
        queue.append(contentsOf: fresh)
        if playingItem != nil { preloadNext() }
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { resume() }
    }

    func resume() {
        guard let path = currentPath else {
            let list = library.playable(library.paths(for: library.selection))
            if let first = queue.first ?? list.first { play(first, in: list) }
            return
        }
        if RemoteTrackID.isRemote(path) {
            if loadState == .resolving {
                isPlaying = true
                updateNowPlayingTime()
                return
            }
            // A failed item never plays again, so it needs a new one.
            var needsReload = playingItem == nil || playingItem?.status == .failed
            if case .failed = loadState { needsReload = true }
            if needsReload {
                load(path, autoplay: true, startAt: currentTime)
                return
            }
        }
        player.play()
        isPlaying = true
        if isCurrentTrackRemote, player.timeControlStatus == .waitingToPlayAtSpecifiedRate {
            loadState = .buffering
        } else if case .failed = loadState {
            loadState = .idle
        }
        updateNowPlayingTime()
    }

    func pause() {
        player.pause()
        isPlaying = false
        if loadState.isLoading { loadState = .idle }
        savePosition(force: true)
        updateNowPlayingTime()
    }

    func next() { advance(by: 1, automatic: false) }

    func previous() {
        if currentTime > 3 { seek(to: 0) } else { advance(by: -1, automatic: false) }
    }

    func skip(by seconds: TimeInterval) {
        seek(to: min(max(0, currentTime + seconds), max(0, duration - 0.5)))
    }

    func seek(to time: TimeInterval) {
        guard player.currentItem != nil else { return }
        isSeeking = true
        currentTime = time
        player.seek(to: CMTime(seconds: fileOffset + time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.isSeeking = false
                self?.updateNowPlayingTime()
            }
        }
    }

    func adjustVolume(by delta: Double) {
        isMuted = false
        volume = min(1, max(0, volume + delta))
    }

    // MARK: Queue

    private func rebuildQueue(startingWith start: String? = nil) {
        let anchor = start ?? currentPath
        guard shuffle else {
            queue = sourceQueue
            return
        }
        var shuffled = sourceQueue.shuffled()
        if let anchor, let index = shuffled.firstIndex(of: anchor) {
            shuffled.swapAt(0, index)
        }
        queue = shuffled
    }

    /// The queue's songs after its place, wrapping round when repeating all.
    var queueAhead: [String] {
        guard let index = queuePath.flatMap(queue.firstIndex(of:)) else { return queue }
        var ahead = Array(queue[(index + 1)...])
        if repeatMode == .all, waitsAtQueueEnd?() != true { ahead += queue[...index] }
        return ahead
    }

    /// Tracks remaining after `queuePath`, ignoring repeat-all wraparound.
    var queueRemainingAfterCurrent: Int {
        guard let index = queuePath.flatMap(queue.firstIndex(of:)) else { return queue.count }
        return max(0, queue.count - index - 1)
    }

    /// The track that plays when the current one ends on its own, if any.
    private var nextUp: (path: String, fromUpNext: Bool)? {
        guard let current = currentPath else { return nil }
        if repeatMode == .one { return (current, false) }
        if let entry = upNext.first { return (entry.path, true) }
        return queueAhead.first.map { ($0, false) }
    }

    // MARK: Up Next

    func playNext(_ paths: [String]) { enqueue(paths, atFront: true) }

    func addToQueue(_ paths: [String]) { enqueue(paths, atFront: false) }

    private func enqueue(_ paths: [String], atFront: Bool) {
        var entries = library.playable(paths).map { QueueEntry(path: $0) }
        // With nothing loaded, the first one plays right away.
        let first = currentPath == nil && !entries.isEmpty ? entries.removeFirst() : nil
        upNext.insert(contentsOf: entries, at: atFront ? 0 : upNext.count)
        if let first {
            play(first.path, in: [first.path])
        } else {
            preloadNext()
        }
    }

    func removeFromUpNext(_ ids: Set<QueueEntry.ID>) {
        upNext.removeAll { ids.contains($0.id) }
        preloadNext()
    }

    func moveUpNext(from source: IndexSet, to destination: Int) {
        upNext.move(fromOffsets: source, toOffset: destination)
        preloadNext()
    }

    func clearUpNext() {
        upNext.removeAll()
        preloadNext()
    }

    /// Plays a song from Up Next, skipping the ones before it.
    func playFromUpNext(_ id: QueueEntry.ID) {
        guard let index = upNext.firstIndex(where: { $0.id == id }) else { return }
        let path = upNext[index].path
        upNext.removeFirst(index + 1)
        load(path, autoplay: true, startAt: resumePoint(for: path))
    }

    /// Jumps to a song further along the queue.
    func playFromQueue(_ path: String) {
        guard queue.contains(path) else { return }
        queuePath = path
        load(path, autoplay: true, startAt: resumePoint(for: path))
        onQueueAdvanced?()
    }

    /// Updates the next track without disturbing the current item's playback.
    private func preloadNext() {
        guard let playingItem, let current = currentPath,
              player.currentItem === playingItem else { return }
        let next = nextUp
        let continuesChapter = next.map { Self.follows($0.path, current) } ?? false
        let playbackEnd = continuesChapter ? CMTime.invalid : endTime(current)
        // Reassigning the playback boundary can interrupt audio. In particular,
        // don't briefly restore a chapter boundary before clearing it again.
        let existingEnd = playingItem.forwardPlaybackEndTime
        if !(existingEnd.isValid == false && playbackEnd.isValid == false),
           CMTimeCompare(existingEnd, playbackEnd) != 0 {
            playingItem.forwardPlaybackEndTime = playbackEnd
        }
        if let upcoming, let next, upcoming.path == next.path,
           (continuesChapter ? upcoming.item === playingItem :
                upcoming.item !== playingItem && player.items().contains(upcoming.item)) {
            self.upcoming = (upcoming.item, next.path, next.fromUpNext)
            return
        }
        preloadTask?.cancel()
        preloadTask = nil
        if let upcoming {
            if upcoming.item !== playingItem { player.remove(upcoming.item) }
            self.upcoming = nil
        }
        guard let (path, fromUpNext) = next else { return }
        if RemoteTrackID.isRemote(path) {
            // Defer remote stream resolution until the current track is close to ending.
            let remaining = duration > 0 ? duration - currentTime : 0
            guard duration > 0, remaining <= Self.remotePreloadLeadTime else { return }
            scheduleRemotePreload(path: path, fromUpNext: fromUpNext, after: playingItem)
            return
        }
        // The next chapter: keep playing the same item, and catch up as it crosses over.
        if continuesChapter {
            upcoming = (playingItem, path, fromUpNext)
            return
        }
        // Tracks that start mid-file load when they start instead.
        guard resumePoint(for: path) == nil, (library.chapter(path)?.start ?? 0) == 0 else { return }
        let item = Self.makeItem(path)
        item.forwardPlaybackEndTime = endTime(path)
        player.insert(item, after: playingItem)
        upcoming = (item, path, fromUpNext)
    }

    private func scheduleRemotePreload(path: String, fromUpNext: Bool, after currentItem: AVPlayerItem) {
        guard let meta = library.remoteMeta(for: path) else { return }
        let generation = loadGeneration
        let currentKey = currentPath
        preloadedRemoteForPath = currentKey
        preloadTask?.cancel()
        preloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await self.resolvers.resolveStream(for: meta)
                guard !Task.isCancelled, generation == self.loadGeneration, self.currentPath == currentKey else { return }
                let localURL = try await self.proxy.register(stream)
                guard !Task.isCancelled, generation == self.loadGeneration,
                      self.currentPath == currentKey, self.playingItem === currentItem,
                      self.nextUp?.path == path else { return }
                let item = Self.makeRemoteItem(localURL)
                if let existing = self.upcoming, existing.item !== currentItem {
                    self.player.remove(existing.item)
                }
                self.player.insert(item, after: currentItem)
                self.upcoming = (item, path, fromUpNext)
            } catch {
                // Preload is best-effort; if it fails, `advance` will resolve and handle errors normally.
            }
        }
    }

    private func advance(by step: Int, automatic: Bool) {
        guard let current = currentPath else { return }
        if step > 0, let entry = upNext.first {
            upNext.removeFirst()
            load(entry.path, autoplay: automatic || isPlaying, startAt: resumePoint(for: entry.path))
            return
        }
        guard !queue.isEmpty else { return }
        let index = queuePath.flatMap(queue.firstIndex(of:)) ?? -1
        // Back from a song out of Up Next returns to the queue's place.
        var target = step < 0 && current != queuePath && index >= 0 ? index : index + step
        if target >= queue.count {
            let waits = waitsAtQueueEnd?() ?? false
            if waits, !automatic, !isPlaying {
                onQueueExhausted?(false)
                return
            }
            guard !waits, repeatMode == .all || !automatic else {
                // End of the queue: rewind local tracks cheaply, or pause remote
                // tracks without re-resolving the skipped stream while waiting for refill.
                if waits, RemoteTrackID.isRemote(current) {
                    stopCurrentForRefill()
                } else {
                    load(current, autoplay: false)
                }
                onQueueExhausted?(true)
                return
            }
            target = 0
        } else if target < 0 {
            target = queue.count - 1
        }
        queuePath = queue[target]
        load(queue[target], autoplay: automatic || isPlaying, startAt: resumePoint(for: queue[target]))
        onQueueAdvanced?()
    }

    private func load(_ path: String, autoplay: Bool, startAt: TimeInterval? = nil) {
        loadTask?.cancel()
        loadTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        loadGeneration &+= 1
        isSeeking = false
        preloadedRemoteForPath = nil
        retriedStreamForCurrent = false

        savePosition(force: true, leaving: true)
        currentPath = path
        if !RemoteTrackID.isRemote(path) {
            library.lastTrackPath = path
        }
        player.removeAllItems()
        upcoming = nil
        currentTime = startAt ?? 0
        duration = library.track(for: path).duration

        if RemoteTrackID.isRemote(path) {
            playingItem = nil
            isPlaying = autoplay
            loadState = .resolving
            trackDidStart()
            let generation = loadGeneration
            loadTask = Task { [weak self] in
                await self?.loadRemote(path, generation: generation, startAt: startAt ?? 0, forceRefresh: false)
            }
            return
        }

        loadState = .idle
        let item = Self.makeItem(path)
        player.insert(item, after: nil)
        playingItem = item
        let begin = fileOffset + (startAt ?? 0)
        if begin > 0 { startCurrentItem(at: begin) }
        // The player keeps its rate when its queue runs out, and would start
        // a newly inserted item by itself.
        if autoplay { player.play() } else { player.pause() }
        isPlaying = autoplay
        preloadNext()
        trackDidStart()
    }

    private func loadRemote(_ path: String, generation: UInt64, startAt: TimeInterval, forceRefresh: Bool) async {
        guard let meta = library.remoteMeta(for: path) else {
            guard generation == loadGeneration, currentPath == path else { return }
            handlePlaybackFailure(reason: "Track unavailable", allowStreamRetry: false)
            return
        }
        do {
            let stream = try await resolvers.resolveStream(for: meta, forceRefresh: forceRefresh)
            guard !Task.isCancelled, generation == loadGeneration, currentPath == path else { return }
            let localURL = try await proxy.register(stream)
            guard !Task.isCancelled, generation == loadGeneration, currentPath == path else { return }

            let item = Self.makeRemoteItem(localURL)
            player.removeAllItems()
            upcoming = nil
            player.insert(item, after: nil)
            playingItem = item
            if startAt > 0 {
                currentTime = startAt
                startCurrentItem(at: startAt)
            }
            // Play or Pause may have been pressed while the stream was still resolving.
            if isPlaying {
                loadState = .buffering
                player.play()
            } else {
                loadState = .idle
                player.pause()
            }
            preloadNext()
            updateNowPlayingTime()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, generation == loadGeneration, currentPath == path else { return }
            handlePlaybackFailure(reason: error.localizedDescription, allowStreamRetry: false)
        }
    }

    /// Pauses and clears a finished/skipped remote item without re-resolving its URL.
    private func stopCurrentForRefill() {
        loadTask?.cancel()
        loadTask = nil
        preloadTask?.cancel()
        preloadTask = nil
        loadGeneration &+= 1
        isSeeking = false
        preloadedRemoteForPath = nil
        player.pause()
        player.removeAllItems()
        playingItem = nil
        upcoming = nil
        isPlaying = false
        loadState = .idle
        currentTime = 0
        updateNowPlayingTime()
    }

    /// Moves a just-inserted item to where it starts, guarding `tick()` against a transient 0:00 read.
    private func startCurrentItem(at seconds: TimeInterval) {
        let generation = loadGeneration
        isSeeking = true
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.loadGeneration == generation else { return }
                self.isSeeking = false
                self.updateNowPlayingTime()
            }
        }
    }

    private static func makeItem(_ path: String) -> AVPlayerItem {
        let item = AVPlayerItem(url: URL(fileURLWithPath: ChapterID.file(path)))
        // The best quality for music when the speed isn't 1×.
        item.audioTimePitchAlgorithm = .spectral
        return item
    }

    private static func makeRemoteItem(_ url: URL) -> AVPlayerItem {
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .spectral
        return item
    }

    private func pruneRemoteStore() {
        var active = Set(queue.filter(RemoteTrackID.isRemote))
        active.formUnion(upNext.map(\.path).filter(RemoteTrackID.isRemote))
        if let currentPath, RemoteTrackID.isRemote(currentPath) { active.insert(currentPath) }
        library.remote.prune(keeping: active)
    }

    /// The player moved on to the queued track by itself; catch up with it.
    private func adoptUpcoming() {
        guard let upcoming else { return }
        self.upcoming = nil
        preloadTask?.cancel()
        preloadTask = nil
        preloadedRemoteForPath = nil
        retriedStreamForCurrent = false
        if upcoming.fromUpNext {
            upNext.removeFirst()
        } else if upcoming.path != currentPath {
            queuePath = upcoming.path
        }
        currentPath = upcoming.path
        if !RemoteTrackID.isRemote(upcoming.path) {
            library.lastTrackPath = upcoming.path
        }
        playingItem = upcoming.item
        currentTime = 0
        duration = library.track(for: upcoming.path).duration
        if !RemoteTrackID.isRemote(upcoming.path) || player.timeControlStatus == .playing {
            loadState = .idle
        }
        preloadNext()
        trackDidStart()
        onQueueAdvanced?()
    }

    private func trackDidStart() {
        guard let path = currentPath else { return }
        positionSettled = false
        updateNowPlaying()
        // Ready the player backdrop's colors before anyone opens it.
        Task { _ = await ArtworkCache.shared.palette(path) }
        // And its lyrics, so the player shows them as it slides in. Chapters have none to look up.
        let track = library.track(for: path)
        if track.duration > 0, ChapterID.parse(path) == nil { Task { _ = await LyricsCache.shared.load(track) } }
    }

    private func resumePoint(for path: String) -> TimeInterval? {
        guard let position = library.position(path) else { return nil }
        // A chapter resumes only if its book was left inside it.
        if let chapter = library.chapter(path) {
            let offset = position - chapter.start
            return offset > 5 && position < chapter.end - 2 ? offset : nil
        }
        let track = library.track(for: path)
        guard track.duration >= Self.resumableDuration, position > 5, position < track.duration - 10 else { return nil }
        return position
    }

    /// Reopens the last track, paused, where it was left.
    private func restore() {
        guard let last = library.lastTrackPath, FileManager.default.fileExists(atPath: ChapterID.file(last)) else { return }
        // A book saved before its chapters played as tracks reopens in its chapter.
        let path = ChapterID.parse(last) == nil ? startingPoint(last).path : last
        let list = library.playable(library.paths(for: library.selection))
        sourceQueue = list.contains(path) ? list : ownQueue(path)
        rebuildQueue(startingWith: path)
        queuePath = path
        let start = library.chapter(path)?.start ?? 0
        let position = library.position(path).map { $0 - start }.flatMap { $0 >= 0 && $0 < library.track(for: path).duration ? $0 : nil }
        load(path, autoplay: false, startAt: position)
    }

    /// Positions are into the whole file, so a book resumes in the right chapter.
    /// Leaving a short song for another, its place is no use: only the last
    /// track reopens where it was, and short ones don't resume otherwise.
    private func savePosition(force: Bool = false, leaving: Bool = false) {
        guard let path = currentPath, !positionSettled else { return }
        if leaving, library.chapter(path) == nil, duration < Self.resumableDuration {
            library.setPosition(nil, for: path)
            return
        }
        guard force || Date().timeIntervalSince(lastPositionSave) > 5 else { return }
        lastPositionSave = Date()
        let position = fileOffset + currentTime
        library.setPosition(position > 1 ? position : nil, for: path)
    }

    // MARK: Observation

    private func observeTime() {
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
    }

    private func tick(_ seconds: TimeInterval) {
        // Between the player moving on and us hearing about it, times belong to the next track.
        // With no item yet (a stream still resolving), there's no time to report.
        guard let playingItem, player.currentItem === playingItem else { return }
        // A stream starting partway through reads as 0 until it's ready.
        if isCurrentTrackRemote, playingItem.status != .readyToPlay { return }
        // Played on into the next chapter.
        if let upcoming, upcoming.item === playingItem, !isSeeking, seconds.isFinite,
           let chapter = currentPath.flatMap(library.chapter), seconds >= chapter.end {
            adoptUpcoming()
        }
        if !isSeeking, seconds.isFinite { currentTime = max(0, seconds - fileOffset) }
        // A chapter's length comes from the book, not the item.
        if currentPath.flatMap(library.chapter) == nil, case let itemDuration = playingItem.duration.seconds, itemDuration.isFinite, itemDuration > 0,
           abs(itemDuration - duration) > 0.5 {
            duration = itemDuration
            updateNowPlaying()
        }
        if let path = currentPath, preloadedRemoteForPath != path,
           duration > 0, duration - currentTime <= Self.remotePreloadLeadTime,
           let next = nextUp, RemoteTrackID.isRemote(next.path), upcoming?.path != next.path {
            preloadNext()
        }
        if isPlaying { savePosition() }
    }

    private func observeNotifications() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, item === self.playingItem else { return }
                self.itemDidFinish()
            }
        })
        observers.append(center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: nil, queue: .main) { [weak self] note in
            let item = note.object as? AVPlayerItem
            let message = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "Playback failed"
            MainActor.assumeIsolated {
                guard let self, item === self.playingItem else { return }
                self.handlePlaybackFailure(reason: message, allowStreamRetry: true)
            }
        })
        observers.append(center.addObserver(forName: AVPlayer.rateDidChangeNotification, object: player, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Catches pauses we didn't ask for, like an audio route change.
                if self.player.rate == 0, self.player.timeControlStatus == .paused, self.isPlaying,
                   self.loadState != .resolving,
                   self.player.currentItem?.status == .readyToPlay, self.currentTime < self.duration - 1 {
                    self.isPlaying = false
                    self.updateNowPlayingTime()
                }
            }
        })
        observers.append(center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.proxy.stop()
                self?.savePosition(force: true)
                self?.library.saveNow()
            }
        })
    }

    private func timeControlStatusChanged(_ status: AVPlayer.TimeControlStatus) {
        guard isCurrentTrackRemote else { return }
        switch status {
        case .waitingToPlayAtSpecifiedRate:
            if isPlaying, loadState != .resolving { loadState = .buffering }
        case .playing:
            consecutiveFailures = 0
            if loadState != .resolving { loadState = .idle }
        case .paused:
            if loadState == .buffering { loadState = .idle }
        @unknown default:
            break
        }
    }

    private func itemStatusChanged(_ id: ObjectIdentifier, failed: Bool) {
        guard let playingItem, ObjectIdentifier(playingItem) == id else { return }
        guard failed else {
            consecutiveFailures = 0
            return
        }
        let reason = playingItem.error?.localizedDescription ?? "Stream failed to load"
        handlePlaybackFailure(reason: reason, allowStreamRetry: true)
    }

    private func handlePlaybackFailure(reason: String, allowStreamRetry: Bool) {
        if let path = currentPath, RemoteTrackID.isRemote(path), allowStreamRetry, !retriedStreamForCurrent {
            retriedStreamForCurrent = true
            loadState = .resolving
            let generation = loadGeneration
            // Carry on from where the stream broke off.
            let startAt = currentTime
            loadTask?.cancel()
            loadTask = Task { [weak self] in
                await self?.loadRemote(path, generation: generation, startAt: startAt, forceRefresh: true)
            }
            return
        }
        // The file or stream couldn't be opened. The player drops it without any
        // end notification and keeps its rate, so move on or stop after a run of them.
        consecutiveFailures += 1
        positionSettled = true
        let limit = isCurrentTrackRemote ? Self.maxRemoteConsecutiveFailures : Self.maxConsecutiveFailures
        guard isPlaying, consecutiveFailures < limit else {
            player.pause()
            isPlaying = false
            loadState = isCurrentTrackRemote ? .failed(reason) : .idle
            updateNowPlayingTime()
            return
        }
        advance(by: 1, automatic: true)
    }

    // Built outside the main actor: KVO calls back on whatever thread changed it.
    nonisolated private static func observeStatus(
        _ item: AVPlayerItem, _ action: @escaping @MainActor @Sendable (ObjectIdentifier, Bool) -> Void
    ) -> NSKeyValueObservation {
        let id = ObjectIdentifier(item)
        return item.observe(\.status, options: [.initial, .new]) { item, _ in
            let status = item.status
            guard status != .unknown else { return }
            Task { @MainActor in action(id, status == .failed) }
        }
    }

    nonisolated private static func observeTimeControl(
        _ player: AVQueuePlayer, _ action: @escaping @MainActor @Sendable (AVPlayer.TimeControlStatus) -> Void
    ) -> NSKeyValueObservation {
        player.observe(\.timeControlStatus, options: [.new]) { player, _ in
            let status = player.timeControlStatus
            Task { @MainActor in action(status) }
        }
    }

    private func itemDidFinish() {
        guard let path = currentPath else { return }
        // A book counts as played at the end of its last chapter; until then
        // it carries on from the next one.
        if let chapter = library.chapter(path), endTime(path).isValid {
            library.setPosition(chapter.end, for: path)
        } else {
            library.recordPlay(path)
            library.setPosition(nil, for: path)
        }
        positionSettled = true
        currentTime = 0
        // The queued track is already playing, unless it failed to load and was dropped.
        if let upcoming, upcoming.item !== playingItem, player.items().contains(upcoming.item) {
            adoptUpcoming()
        } else if repeatMode == .one {
            load(path, autoplay: true)
        } else {
            advance(by: 1, automatic: true)
        }
    }

    // MARK: Now Playing

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        Self.handle(center.playCommand) { [weak self] in self?.resume() }
        Self.handle(center.pauseCommand) { [weak self] in self?.pause() }
        Self.handle(center.togglePlayPauseCommand) { [weak self] in self?.togglePlayPause() }
        Self.handle(center.nextTrackCommand) { [weak self] in self?.next() }
        Self.handle(center.previousTrackCommand) { [weak self] in self?.previous() }
        Self.handleSeek(center.changePlaybackPositionCommand) { [weak self] time in self?.seek(to: time) }
        center.changePlaybackRateCommand.supportedPlaybackRates = Self.rates.map { NSNumber(value: $0) }
        Self.handleRate(center.changePlaybackRateCommand) { [weak self] rate in self?.rate = rate }
    }

    // Built outside the main actor so the handlers aren't main-actor isolated:
    // MediaPlayer may call them from any thread.
    nonisolated private static func handle(_ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable () -> Void) {
        command.addTarget { _ in
            Task { @MainActor in action() }
            return .success
        }
    }

    nonisolated private static func handleSeek(_ command: MPChangePlaybackPositionCommand, _ action: @escaping @MainActor @Sendable (TimeInterval) -> Void) {
        command.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let time = event.positionTime
            Task { @MainActor in action(time) }
            return .success
        }
    }

    nonisolated private static func handleRate(_ command: MPChangePlaybackRateCommand, _ action: @escaping @MainActor @Sendable (Float) -> Void) {
        command.addTarget { event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else { return .commandFailed }
            let rate = event.playbackRate
            Task { @MainActor in action(rate) }
            return .success
        }
    }

    nonisolated private static func artwork(_ image: SendableImage) -> MPMediaItemArtwork {
        let size = CGSize(width: image.cgImage.width, height: image.cgImage.height)
        return MPMediaItemArtwork(boundsSize: size) { _ in NSImage(cgImage: image.cgImage, size: size) }
    }

    private func updateNowPlaying() {
        guard let track = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(rate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate),
        ]
        if let existing = MPNowPlayingInfoCenter.default().nowPlayingInfo,
           existing[MPMediaItemPropertyTitle] as? String == track.title,
           let art = existing[MPMediaItemPropertyArtwork] {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = isPlaying ? .playing : .paused

        let path = track.path
        let remoteMeta = RemoteTrackID.isRemote(path) ? library.remoteMeta(for: path) : nil
        artworkTask?.cancel()
        artworkTask = Task {
            let image: SendableImage?
            if RemoteTrackID.isRemote(path) {
                guard let url = remoteMeta?.artworkURL else { return }
                image = await MetadataReader.artwork(url: url, headers: remoteMeta?.artworkHeaders ?? [:], maxPixel: 600)
            } else {
                image = await MetadataReader.artwork(path: path, maxPixel: 600)
            }
            guard let image, !Task.isCancelled, path == currentPath else { return }
            MPNowPlayingInfoCenter.default().nowPlayingInfo?[MPMediaItemPropertyArtwork] = Self.artwork(image)
        }
    }

    private func updateNowPlayingTime() {
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] = currentTime
        center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? Double(rate) : 0.0
        center.nowPlayingInfo?[MPNowPlayingInfoPropertyDefaultPlaybackRate] = Double(rate)
        center.playbackState = isPlaying ? .playing : .paused
    }
}
