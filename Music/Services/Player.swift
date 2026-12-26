import AVFoundation
import MediaPlayer
import Observation
import UIKit

/// What happens when the queue, or a song, comes to its end.
enum RepeatMode: String {
    case off, all, one

    var next: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

@Observable
final class Player {
    private(set) var queue: [Track] = []
    private(set) var index: Int = 0
    private(set) var isPlaying = false
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var isRadio = false
    private(set) var isShuffled = UserDefaults.standard.bool(forKey: Player.shuffleKey)
    private(set) var repeatMode = UserDefaults.standard.string(forKey: Player.repeatKey).flatMap(RepeatMode.init) ?? .all

    var current: Track? { queue.indices.contains(index) ? queue[index] : nil }
    var upNext: [Track] { queue.indices.contains(index + 1) ? Array(queue[(index + 1)...]) : [] }
    var isBuffering: Bool { isStalled || isResolving || isAwaitingRadio }
    var progress: Double { duration > 0 ? min(1, currentTime / duration) : 0 }

    /// The list as the user saw it, so shuffle can be turned off again.
    @ObservationIgnored private var order: [Track] = []
    private static let shuffleKey = "shuffleEnabled"
    private static let repeatKey = "repeatMode"

    private var isStalled = false
    /// Waiting for iCloud to download the file, or looking up where a radio song streams from.
    private var isResolving = false
    /// Radio's queue ran out; the next song plays as soon as it's found.
    private(set) var isAwaitingRadio = false

    /// The queue to go back to when radio ends, and the track it was at.
    @ObservationIgnored private var saved: (order: [Track], anchor: Track?) = ([], nil)
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    /// Tracks in a row that wouldn't play, and the one that was given a second try.
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var retriedID: String?

    // Hooks for `Radio`, which keeps the queue filled.
    @ObservationIgnored var onTrackChange: () -> Void = {}
    @ObservationIgnored var onQueueExhausted: () -> Void = {}
    @ObservationIgnored var onRadioInterrupted: () -> Void = {}

    @ObservationIgnored private let player = AVPlayer()
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var isSeeking = false
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private let library: Library
    @ObservationIgnored private let downloads: Downloads
    @ObservationIgnored private let connectivity: Connectivity

    /// Offline, only downloaded tracks can play.
    func isPlayable(_ track: Track) -> Bool {
        if track.isFile, !library.isReachable(track) { return false }
        return connectivity.isOnline || downloads.isDownloaded(track)
    }

    init(library: Library, downloads: Downloads, connectivity: Connectivity) {
        self.library = library
        self.downloads = downloads
        self.connectivity = connectivity
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
        player.automaticallyWaitsToMinimizeStalling = true

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 4), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking else { return }
                self.currentTime = time.seconds.isFinite ? time.seconds : 0
            }
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.trackEnded()
            }
        })

        observers.append(NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated {
                if type == .began { self?.pause() }
            }
        })

        statusObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let waiting = p.timeControlStatus == .waitingToPlayAtSpecifiedRate
            Task { @MainActor in self?.isStalled = waiting }
        }

        setupRemoteCommands()
        library.onTracksChange = { [weak self] in self?.update($0) }
    }

    /// Titles, covers and lengths become known as files are read.
    private func update(_ tracks: [String: Track]) {
        let old = current
        let fresh = queue.map { tracks[$0.id] ?? $0 }
        guard fresh != queue else { return }
        queue = fresh
        order = order.map { tracks[$0.id] ?? $0 }
        saved.order = saved.order.map { tracks[$0.id] ?? $0 }
        guard let track = current, track != old else { return }
        if duration == 0 { duration = track.seconds }
        updateNowPlayingInfo()
        if track.artwork != old?.artwork { loadArtwork(for: track) }
    }

    // MARK: Transport

    func play(_ track: Track, in list: [Track]) {
        guard isPlayable(track) else { return }
        if isRadio {
            isRadio = false
            onRadioInterrupted()
        }
        order = list.filter(isPlayable)
        buildQueue(around: track)
        load()
    }

    /// Plays a whole list, from the top or shuffled. Shuffle stays that way for what's played next.
    func playAll(_ list: [Track], shuffled: Bool) {
        setShuffled(shuffled)
        let playable = list.filter(isPlayable)
        guard let first = isShuffled ? playable.randomElement() : playable.first else { return }
        play(first, in: playable)
    }

    /// Shuffle is a mode: turning it on reshuffles what's left around the current track,
    /// turning it off returns to the list's original order without interrupting playback.
    /// Radio's queue keeps its own order, so there it only takes effect once radio ends.
    func toggleShuffle() {
        setShuffled(!isShuffled)
        guard let track = current, !isRadio else { return }
        buildQueue(around: track)
    }

    private func setShuffled(_ on: Bool) {
        isShuffled = on
        UserDefaults.standard.set(on, forKey: Self.shuffleKey)
    }

    func cycleRepeatMode() {
        repeatMode = repeatMode.next
        UserDefaults.standard.set(repeatMode.rawValue, forKey: Self.repeatKey)
    }

    private func buildQueue(around track: Track) {
        if isShuffled {
            queue = [track] + order.filter { $0.id != track.id }.shuffled()
            index = 0
        } else {
            queue = order
            index = order.firstIndex { $0.id == track.id } ?? 0
        }
    }

    func togglePlay() {
        isPlaying ? pause() : resume()
    }

    func resume() {
        guard current != nil else { return }
        // A track that couldn't be loaded: try it again.
        if player.currentItem == nil, !isResolving, !isAwaitingRadio { return load() }
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        isPlaying = true
        updateNowPlayingInfo()
    }

    func pause() {
        player.pause()
        isPlaying = false
        updateNowPlayingInfo()
    }

    func next() {
        failures = 0
        advance(by: 1)
    }

    func previous() {
        if currentTime > 3 { seek(to: 0) } else { advance(by: -1) }
    }

    func playFromQueue(_ track: Track) {
        guard let i = queue.firstIndex(where: { $0.id == track.id }) else { return }
        index = i
        load()
    }

    func seek(to time: TimeInterval) {
        let t = max(0, min(time, duration))
        currentTime = t
        isSeeking = true
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.isSeeking = false
                self?.updateNowPlayingInfo()
            }
        }
    }

    // MARK: Radio

    /// Turns the queue over to radio, starting from `seed`. If the seed is already current it carries on
    /// uninterrupted. `list` is where to go afterwards if nothing was playing before.
    func startRadio(from seed: Track, in list: [Track]) {
        if !isRadio {
            saved = queue.isEmpty ? (list.filter(isPlayable), seed) : (order, current)
        }
        isRadio = true
        isAwaitingRadio = false
        let isCurrent = current?.id == seed.id
        queue = [seed]
        index = 0
        if !isCurrent { load() } else if !isPlaying { resume() }
    }

    func appendRadio(_ tracks: [Track]) {
        guard isRadio, !tracks.isEmpty else { return }
        queue += tracks
        if isAwaitingRadio { continueAfterWaiting() } else { prepareNext() }
    }

    /// Goes back to the queue from before radio, letting the current song finish.
    func endRadio() {
        guard isRadio else { return }
        isRadio = false
        defer { saved = ([], nil) }
        guard let track = current else { return }
        order = saved.order
        if !order.contains(where: { $0.id == track.id }) {
            // One of radio's picks: follow it with what came after the track radio interrupted.
            let next = saved.anchor.flatMap { a in order.firstIndex { $0.id == a.id } }.map { $0 + 1 } ?? 0
            order = [track] + order[next...] + order[..<next]
        }
        buildQueue(around: track)
        if isAwaitingRadio { continueAfterWaiting() } else { prepareNext() }
    }

    private func continueAfterWaiting() {
        let wasPlaying = isPlaying
        isAwaitingRadio = false
        advance(by: 1)
        if !wasPlaying { pause() }
    }

    // MARK: Internals

    private func trackEnded() {
        failures = 0
        guard repeatMode == .one, !isRadio else { return advance(by: 1) }
        seek(to: 0)
        player.play()
    }

    private func advance(by delta: Int) {
        guard !queue.isEmpty else { return }
        // Radio goes on rather than round: nothing comes before its first song, and more will follow its last.
        let wrap = repeatMode != .off && !isRadio
        // Skip tracks that can't play right now (offline and not downloaded).
        var i = index
        for _ in 0..<queue.count {
            i += delta
            if wrap { i = (i + queue.count) % queue.count }
            guard queue.indices.contains(i) else { break }
            if isPlayable(queue[i]) {
                index = i
                load()
                return
            }
        }
        if delta < 0 {
            seek(to: 0)
        } else if isRadio {
            guard !isAwaitingRadio else { return }
            loadTask?.cancel()
            isResolving = false
            player.pause()
            isAwaitingRadio = true
            onQueueExhausted()
        } else {
            // The end: Play starts the last song over.
            seek(to: 0)
            pause()
        }
    }

    private func load(at start: TimeInterval = 0) {
        guard let track = current else { return }
        loadTask?.cancel()
        isResolving = false
        isAwaitingRadio = false
        try? AVAudioSession.sharedInstance().setActive(true)
        currentTime = start
        duration = track.seconds
        isPlaying = true
        if let file = library.file(for: track) {
            if library.isLocal(file), let url = library.url(for: file) {
                begin(AVPlayerItem(asset: AudioTags.precise(url)), for: track, at: start)
            } else {
                loadFromCloud(file, for: track, at: start)
            }
        } else if let videoID = track.videoID {
            loadStream(videoID, for: track, at: start)
        } else {
            player.replaceCurrentItem(with: nil)   // the file is gone
            pause()
        }
        updateNowPlayingInfo()
        loadArtwork(for: track)
        onTrackChange()
    }

    /// `needsEndTime` is for YouTube's m4a files, which claim to be twice as long as they are.
    private func begin(_ item: AVPlayerItem, for track: Track, at start: TimeInterval = 0, needsEndTime: Bool = false) {
        let needsEndTime = needsEndTime && track.seconds > 0
        if needsEndTime {
            // The track's length is rounded; leave room so the last note isn't cut.
            item.forwardPlaybackEndTime = CMTime(seconds: track.seconds + 0.5, preferredTimescale: 600)
        }
        itemObservation = item.observe(\.status) { [weak self] item, _ in
            Task { @MainActor in self?.statusChanged(item, track) }
        }
        player.replaceCurrentItem(with: item)
        if start > 0 { player.seek(to: CMTime(seconds: start, preferredTimescale: 600)) }
        if isPlaying { player.play() }

        guard !needsEndTime else { return }
        // The listed length may be missing or rounded.
        Task { [weak self] in
            if let d = try? await item.asset.load(.duration), d.seconds.isFinite, d.seconds > 0 {
                guard let self, self.current?.id == track.id else { return }
                self.duration = d.seconds
                self.updateNowPlayingInfo()
            }
        }
    }

    private func loadFromCloud(_ file: Track, for track: Track, at start: TimeInterval) {
        load { [downloads] in
            AVPlayerItem(asset: AudioTags.precise(try await downloads.fetch(file)))
        } then: { [weak self] item in
            self?.begin(item, for: track, at: start)
        }
    }

    private func loadStream(_ videoID: String, for track: Track, at start: TimeInterval) {
        load {
            try await YouTubeMusic.shared.stream(for: videoID)
        } then: { [weak self] stream in
            self?.begin(AVPlayerItem(url: stream.url), for: track, at: start, needsEndTime: stream.isProgressive)
        }
    }

    private func load<Source>(_ find: @escaping () async throws -> Source, then play: @escaping (Source) -> Void) {
        player.replaceCurrentItem(with: nil)
        isResolving = true
        // Between songs nothing is playing, so without this iOS could suspend the app when it's in the background.
        let background = BackgroundTime()
        loadTask = Task { [weak self] in
            defer { background.end() }
            let source = try? await find()
            guard let self, !Task.isCancelled else { return }
            self.isResolving = false
            if let source { play(source) } else { self.skipFailed() }
        }
    }

    private func statusChanged(_ item: AVPlayerItem, _ track: Track) {
        guard item === player.currentItem else { return }
        if item.status == .readyToPlay {
            prepareNext()
        } else if item.status == .failed {
            // A stream's address may have expired or belong to another network: get a new one and pick up where it stopped.
            let position = currentTime
            Task {
                if let videoID = track.videoID { await YouTubeMusic.shared.forgetStream(for: videoID) }
                guard item === player.currentItem else { return }
                guard library.file(for: track) == nil, retriedID != track.id else { return skipFailed() }
                retriedID = track.id
                let wasPlaying = isPlaying
                load(at: position)
                if !wasPlaying { pause() }
            }
        }
    }

    /// Moves past a track that won't play, but gives up if several in a row fail.
    private func skipFailed() {
        retriedID = nil
        failures += 1
        if failures < 4 {
            advance(by: 1)
        } else {
            failures = 0
            player.replaceCurrentItem(with: nil)
            pause()
        }
    }

    /// Gets the next track ready early, so it starts right away, even in the background.
    private func prepareNext() {
        guard let next = upNext.first, !downloads.isDownloaded(next) else { return }
        if let file = library.file(for: next) {
            downloads.prepare(file)
        } else if let videoID = next.videoID {
            Task { _ = try? await YouTubeMusic.shared.stream(for: videoID) }
        }
    }

    // MARK: Lock screen / Control Center

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resume() }; return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }; return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlay() }; return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }; return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previous() }; return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in self?.seek(to: t) }
            return .success
        }
    }

    @ObservationIgnored private var artwork: MPMediaItemArtwork?

    private func updateNowPlayingInfo() {
        guard let track = current else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyAlbumTitle: track.album,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func loadArtwork(for track: Track) {
        artwork = nil
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            guard let image = await ImageCache.shared.image(for: track.cover(600)) else { return }
            guard let self, !Task.isCancelled, self.current?.id == track.id else { return }
            self.artwork = Self.makeArtwork(image)
            self.updateNowPlayingInfo()
        }
    }

    /// Built outside the main actor: MediaPlayer calls the handler on a background queue.
    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
}
