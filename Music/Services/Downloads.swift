import Foundation
import Network
import Observation
import Synchronization
import UIKit

/// Brings tracks to the phone so they play without a connection.
///
/// Library files are iCloud's to download and store; this asks for them and watches them arrive.
///
/// Songs from Radio are downloaded from YouTube and then put into the user's folder, from where iCloud
/// takes them to other devices. Those transfers run on a background URLSession, so they keep going when the
/// phone locks or the app is suspended. Their address needs looking up first, and long ones arrive in parts.
@Observable
final class Downloads {
    enum State: Equatable {
        case none
        case queued
        case downloading(Double?)   // iCloud doesn't say how far it is
        case done
        case failed
    }

    /// A song from Radio on its way to the library.
    struct Save: Codable, Identifiable {
        let track: Track
        /// The section to use if the track doesn't come with a folder.
        var section: String?
        var id: String { track.id }
    }

    private(set) var saves: [Save] = []
    private var states: [String: State] = [:]

    /// iOS hands this over when it relaunches the app for finished background transfers.
    static var backgroundCompletion: (() -> Void)?
    static let sessionID = "me.limboy.music.downloads"

    /// Files asked of iCloud that haven't arrived.
    @ObservationIgnored private var awaited: [String: Track] = [:]
    @ObservationIgnored private var watchTask: Task<Void, Never>?

    @ObservationIgnored private var tasks: [String: [URLSessionDownloadTask]] = [:]
    /// Radio songs whose address is being looked up, one at a time.
    @ObservationIgnored private var lookups: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastLookup: Task<Void, Never>?
    /// Downloaded, but not in the user's folder yet.
    @ObservationIgnored private var staged: [String: URL] = [:]
    @ObservationIgnored private var adding: Set<String> = []
    @ObservationIgnored private var hasRestored = false
    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private let library: Library

    private let directory: URL = {
        var dir = URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()
    private let savesURL = URL.applicationSupportDirectory.appending(path: "saves.json")

    init(library: Library) {
        self.library = library
        saves = (try? JSONDecoder().decode([Save].self, from: Data(contentsOf: savesURL))) ?? []
        saves += Legacy.takeSaves().filter { old in !saves.contains { $0.id == old.id } }
        persistSaves()
        Legacy.forgetSaves(ifKeptIn: savesURL)
        for save in saves {
            let file = directory.appending(path: "\(save.id).m4a")
            if FileManager.default.fileExists(atPath: file.path) { staged[save.id] = file }
        }

        let bridge = SessionBridge(
            directory: directory,
            onProgress: { [weak self] id, task, fraction in
                Task { @MainActor in self?.progressed(id, task: task, fraction: fraction) }
            },
            onFinish: { [weak self] id, task, file in
                Task { @MainActor in self?.finished(id, task: task, file: file) }
            },
            onEventsDone: {
                Task { @MainActor in
                    Downloads.backgroundCompletion?()
                    Downloads.backgroundCompletion = nil
                }
            }
        )
        let config = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        config.isDiscretionary = false
        config.sessionSendsLaunchEvents = true
        config.httpMaximumConnectionsPerHost = 4
        session = URLSession(configuration: config, delegate: bridge, delegateQueue: nil)

        // Reattach to transfers that kept running while the app was suspended or terminated.
        session.getAllTasks { [weak self] all in
            let downloads = all.compactMap { $0 as? URLSessionDownloadTask }
            Task { @MainActor in self?.restore(downloads) }
        }
    }

    // MARK: Queries

    func state(for track: Track) -> State {
        if let state = states[track.id] { return state }
        guard let file = library.file(for: track) else { return .none }
        if let state = states[file.id] { return state }
        return switch library.cloudState(file) {
        case .downloaded: .done
        case .notInCloud: track.isFile ? .none : .done   // always on the phone, so nothing to point out
        case .remote, nil: .none
        }
    }

    /// Whether the track is on the phone, either way.
    func isDownloaded(_ track: Track) -> Bool {
        library.file(for: track).map(library.isLocal) ?? false
    }

    func canDownload(_ track: Track) -> Bool {
        switch state(for: track) {
        case .none, .failed: !isDownloaded(track)
        case .queued, .downloading, .done: false
        }
    }

    /// Whether the phone's copy can go because iCloud has another.
    func canRemove(_ track: Track) -> Bool {
        guard case .downloaded = library.cloudState(track) else { return false }
        return true
    }

    func isInProgress(_ track: Track) -> Bool {
        switch state(for: track) {
        case .queued, .downloading: true
        case .none, .done, .failed: false
        }
    }

    var isBusy: Bool { states.values.contains { $0 != .failed } }

    // MARK: Actions

    func download(_ list: [Track]) {
        var files: [Track] = []
        for track in list where canDownload(track) {
            if let file = library.file(for: track) {
                files.append(file)
            } else if !track.isFile {
                save(track)
            }
        }
        request(files)
    }

    func cancel(_ list: [Track]) {
        var files: [Track] = []
        for track in list where isInProgress(track) {
            states[track.id] = nil
            if track.isFile {
                awaited[track.id] = nil
                files.append(track)
            } else {
                discard(track)
            }
        }
        // There's no taking back a request, but this makes iCloud drop what it hasn't finished.
        let urls = files.compactMap(library.url)
        Task { for url in urls { try? await CloudFile.evict(url) } }
    }

    /// Gives up on saving a song, also when that failed.
    func discard(_ track: Track) {
        stop(track.id)
        states[track.id] = nil
        forget(track.id)
    }

    func cancelAll() {
        cancel(saves.map(\.track) + Array(awaited.values))
    }

    /// Frees the space on the phone; the files stay in iCloud.
    func remove(_ list: [Track]) {
        var files = list.filter(canRemove).compactMap { track in library.url(for: track).map { (track, $0) } }.makeIterator()
        Task {
            await withTaskGroup(of: Track?.self) { group in
                func removeNext() {
                    guard let (track, url) = files.next() else { return }
                    group.addTask { (try? await CloudFile.evict(url)) == nil ? nil : track }
                }
                for _ in 0..<6 { removeNext() }
                for await track in group {
                    if let track { library.left(track) }
                    removeNext()
                }
            }
            library.persist()
        }
    }

    // MARK: From iCloud

    private func request(_ files: [Track]) {
        guard !files.isEmpty else { return }
        for file in files {
            states[file.id] = .queued
            awaited[file.id] = file
        }
        Task {
            await library.open()
            let requests = files.compactMap { file in library.url(for: file).map { (file.id, $0) } }
            let failed = await Task.detached {
                requests.filter { (try? CloudFile.request($0.1)) == nil }.map(\.0)
            }.value
            for id in failed where awaited.removeValue(forKey: id) != nil { states[id] = .failed }
            watch()
        }
    }

    /// Picks up requests from before the app was closed.
    func followRequests() {
        for track in library.tracks where awaited[track.id] == nil {
            guard case .remote(requested: true) = library.cloudState(track) else { continue }
            awaited[track.id] = track
            states[track.id] = .queued
        }
        watch()
    }

    private func watch() {
        guard watchTask == nil, !awaited.isEmpty else { return }
        watchTask = Task {
            while !awaited.isEmpty {
                for (id, track) in awaited where library.cloudState(track) == nil {   // deleted meanwhile
                    awaited[id] = nil
                    states[id] = nil
                }
                let files = awaited.values.compactMap { track in library.url(for: track).map { (track, $0) } }
                let arrived = await Task.detached {
                    files.filter { FolderScanner.cloudState(of: $0.1).isLocal }.map(\.0)
                }.value
                for track in arrived where awaited.removeValue(forKey: track.id) != nil {
                    await library.arrived(track)
                    states[track.id] = nil
                }
                try? await Task.sleep(for: .seconds(1))
            }
            watchTask = nil
        }
    }

    /// The track's file, once it's on the phone and has been read.
    func fetch(_ track: Track) async throws -> URL {
        await library.open()
        guard let url = library.url(for: track) else { throw Library.FolderError.noFolder }
        states[track.id] = .downloading(nil)
        awaited[track.id] = track
        watch()
        do {
            try await CloudFile.fetch(url)
        } catch {
            // If only the wait was cancelled, iCloud carries on and `watch` sees the file arrive.
            if !Task.isCancelled {
                awaited[track.id] = nil
                states[track.id] = nil
            }
            throw error
        }
        await library.arrived(track)
        awaited[track.id] = nil
        states[track.id] = nil
        return url
    }

    /// Gets a file before it's needed.
    func prepare(_ track: Track) {
        guard !library.isLocal(track), awaited[track.id] == nil, let url = library.url(for: track) else { return }
        Task {
            guard await Task.detached(operation: { (try? CloudFile.request(url)) != nil }).value else { return }
            awaited[track.id] = track
            watch()
        }
    }

    // MARK: From YouTube

    private func save(_ track: Track) {
        if !saves.contains(where: { $0.id == track.id }) {
            saves.append(Save(track: track))
            persistSaves()
        }
        if staged[track.id] != nil { addToLibrary(track.id) } else { lookUp(track) }
    }

    private func forget(_ id: String) {
        saves.removeAll { $0.id == id }
        persistSaves()
        if let file = staged.removeValue(forKey: id) { try? FileManager.default.removeItem(at: file) }
    }

    private func persistSaves() {
        if let data = try? JSONEncoder().encode(saves) { try? data.write(to: savesURL, options: .atomic) }
    }

    /// Goes on with songs that were being saved when the app was closed.
    func resumeSaves() {
        guard hasRestored, !library.roots.isEmpty else { return }
        for save in saves where states[save.id] == nil {
            if staged[save.id] != nil { addToLibrary(save.id) } else { lookUp(save.track) }
        }
    }

    private func lookUp(_ track: Track) {
        guard let videoID = track.videoID, tasks[track.id] == nil, lookups[track.id] == nil else { return }
        let id = track.id
        states[id] = .queued
        let previous = lastLookup
        let background = BackgroundTime()
        let task = Task { [weak self] in
            defer { background.end() }
            await previous?.value
            guard !Task.isCancelled else { return }
            let file = await Self.findFile(videoID)
            guard let self, !Task.isCancelled else { return }
            self.lookups[id] = nil
            guard let file else {
                self.states[id] = .failed
                return
            }
            let parts = file.parts
            self.start(id, parts.enumerated().map { i, url in
                (url, Transfer(file: "\(id).m4a", part: i, parts: parts.count, size: file.size))
            })
        }
        lookups[id] = task
        lastLookup = task
    }

    /// Nobody is waiting to hear this, so be patient when YouTube turns requests away.
    private static func findFile(_ videoID: String) async -> YouTubeMusic.File? {
        for pause in [5, 10, 20, 0] {
            do {
                return try await YouTubeMusic.shared.stream(for: videoID).file
            } catch YouTubeMusic.Failure.botCheck {
                try? await Task.sleep(for: .seconds(pause))
                if Task.isCancelled { return nil }
            } catch {
                return nil
            }
        }
        return nil
    }

    private func start(_ id: String, _ transfers: [(URL, Transfer)]) {
        removeParts(id)
        tasks[id] = transfers.map { url, transfer in
            let task = session.downloadTask(with: url)
            task.taskDescription = transfer.description
            return task
        }
        tasks[id]?.forEach { $0.resume() }
    }

    private func stop(_ id: String) {
        lookups.removeValue(forKey: id)?.cancel()
        if let running = tasks.removeValue(forKey: id) {
            running.forEach { $0.cancel() }
            removeParts(id)
        }
    }

    private func removeParts(_ id: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(".\(id).") {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    /// Makes a finished download into a proper file in the user's folder.
    private func addToLibrary(_ id: String) {
        guard let save = saves.first(where: { $0.id == id }), let source = staged[id], adding.insert(id).inserted else { return }
        states[id] = .downloading(1)
        let background = BackgroundTime()
        Task {
            defer {
                adding.remove(id)
                background.end()
            }
            do {
                var cover: Data?
                if let url = save.track.cover(Covers.size)?.url { cover = try? await URLSession.shared.data(from: url).0 }
                let file = try await RadioFile.make(from: source, for: save.track, cover: cover)
                defer { try? FileManager.default.removeItem(at: file) }
                guard saves.contains(where: { $0.id == id }) else { return }   // cancelled meanwhile
                try await library.add(file, for: save.track, preferred: save.section)
                forget(id)
                states[id] = nil
            } catch {
                states[id] = .failed   // the download is kept, so trying again only repeats this part
            }
        }
    }

    // MARK: Session events

    private func restore(_ running: [URLSessionDownloadTask]) {
        let known = Set(tasks.keys)
        for task in running {
            guard let id = Transfer(task)?.id else { task.cancel(); continue }
            guard saves.contains(where: { $0.id == id }), staged[id] == nil else { task.cancel(); continue }
            guard !known.contains(id) else { continue }
            tasks[id, default: []].append(task)
            // A song in parts shows its progress with the next bytes that arrive.
            let expected = task.countOfBytesExpectedToReceive
            states[id] = expected > 0 && tasks[id]?.count == 1
                ? .downloading(Double(task.countOfBytesReceived) / Double(expected))
                : .queued
        }
        hasRestored = true
        resumeSaves()
    }

    /// Ignores events from a task that has since been cancelled or replaced.
    private func isCurrent(_ id: String, _ task: Int) -> Bool {
        tasks[id]?.contains { $0.taskIdentifier == task } ?? false
    }

    private func progressed(_ id: String, task: Int, fraction: Double) {
        guard isCurrent(id, task) else { return }
        if case .downloading(let old?) = states[id], fraction - old < 0.02, fraction < 1 { return }
        states[id] = .downloading(fraction)
    }

    private func finished(_ id: String, task: Int, file: URL?) {
        let save = saves.first { $0.id == id }
        if isCurrent(id, task) {
            stop(id)   // if one part failed, the others are no use
            if file == nil {
                states[id] = .failed
                // The address may be what's wrong; get a new one next time.
                if let videoID = save?.track.videoID {
                    Task { await YouTubeMusic.shared.forgetStream(for: videoID) }
                }
            }
        }
        // A finished file from a task we no longer track (e.g. after relaunch) is still good.
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        guard save != nil else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        staged[id] = file
        addToLibrary(id)
    }
}

/// Deals with what earlier versions, which got their library from a server, left on the phone.
nonisolated enum Legacy {
    private struct SavedSong: Decodable {
        struct Remote: Decodable {
            let videoID: String
            let artwork: URL?
        }
        let name: String
        let singer: String
        let album: String
        let type: String
        let duration: String
        let remote: Remote
    }

    private static let saves = URL.applicationSupportDirectory.appending(path: "saved.json")

    /// Songs saved from Radio existed only on the phone. They go into the folder that matches their old category.
    static func takeSaves() -> [Downloads.Save] {
        guard let data = try? Data(contentsOf: saves),
              let songs = try? JSONDecoder().decode([SavedSong].self, from: data) else { return [] }
        return songs.map { song in
            let time = song.duration.split(separator: ":").compactMap { Double($0) }
            let found = YouTubeSong(videoID: song.remote.videoID, title: song.name, artist: song.singer, album: song.album,
                                    duration: time.count == 2 ? time[0] * 60 + time[1] : 0, artwork: song.remote.artwork)
            let section = ["song": "Songs", "jazz": "Jazz", "piano": "Piano"][song.type]
            return Downloads.Save(track: Track(found, folder: nil), section: section)
        }
    }

    static func forgetSaves(ifKeptIn file: URL) {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try? FileManager.default.removeItem(at: saves)
    }

    /// Downloads and covers of the server's songs, which nothing would play or remove any more.
    @concurrent static func removeServerFiles() async {
        let files = FileManager.default
        let support = URL.applicationSupportDirectory
        guard files.fileExists(atPath: support.appending(path: "library.json").path) else { return }
        let downloads = support.appending(path: "Downloads")
        for name in (try? files.contentsOfDirectory(atPath: downloads.path)) ?? [] where !name.hasPrefix("yt-") && !name.hasPrefix(".") {
            try? files.removeItem(at: downloads.appending(path: name))
        }
        try? files.removeItem(at: support.appending(path: "Artwork"))
        try? files.removeItem(at: support.appending(path: "library.json"))
    }
}

/// What a download task is for, kept in its `taskDescription` so it survives a relaunch.
nonisolated private struct Transfer {
    let file: String   // <track ID>.m4a
    var part = 0
    var parts = 1
    /// Of all parts together.
    var size: Int64 = 0

    var id: String { (file as NSString).deletingPathExtension }

    init(file: String, part: Int = 0, parts: Int = 1, size: Int64 = 0) {
        self.file = file
        self.part = part
        self.parts = parts
        self.size = size
    }

    init?(_ task: URLSessionTask) {
        guard let fields = task.taskDescription?.split(separator: "|"), let name = fields.first else { return nil }
        file = String(name)
        if fields.count == 4, let part = Int(fields[1]), let parts = Int(fields[2]), let size = Int64(fields[3]) {
            self.part = part
            self.parts = parts
            self.size = size
        }
    }

    var description: String { parts == 1 ? file : "\(file)|\(part)|\(parts)|\(size)" }

    /// Hidden, so an unfinished download is never taken for a finished one.
    func partURL(_ index: Int, in directory: URL) -> URL { directory.appending(path: ".\(file).\(index)") }
}

/// URLSession delegate for the background session. Runs off the main actor: the finished file
/// has to be moved before `didFinishDownloadingTo` returns, then results hop to `Downloads`.
nonisolated private final class SessionBridge: NSObject, URLSessionDownloadDelegate, Sendable {
    typealias ID = String
    private let directory: URL
    private let onProgress: @Sendable (ID, Int, Double) -> Void
    private let onFinish: @Sendable (ID, Int, URL?) -> Void
    private let onEventsDone: @Sendable () -> Void

    private struct Progress {
        var received: [Int: Int64] = [:]   // by part
        var reported = -1.0
    }
    private let progress = Mutex<[ID: Progress]>([:])

    init(directory: URL,
         onProgress: @escaping @Sendable (ID, Int, Double) -> Void,
         onFinish: @escaping @Sendable (ID, Int, URL?) -> Void,
         onEventsDone: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.onProgress = onProgress
        self.onFinish = onFinish
        self.onEventsDone = onEventsDone
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let transfer = Transfer(downloadTask) else { return }
        let total = transfer.parts > 1 ? transfer.size : totalBytesExpectedToWrite
        guard total > 0 else { return }
        let fraction = progress.withLock { all -> Double? in
            var p = all[transfer.id] ?? Progress()
            defer { all[transfer.id] = p }
            p.received[transfer.part] = totalBytesWritten
            let fraction = min(1, Double(p.received.values.reduce(0, +)) / Double(total))
            guard fraction - p.reported >= 0.02 || fraction >= 1 else { return nil }
            p.reported = fraction
            return fraction
        }
        if let fraction { onProgress(transfer.id, downloadTask.taskIdentifier, fraction) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let transfer = Transfer(downloadTask) else { return }
        do {
            guard let http = downloadTask.response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let dest = directory.appending(path: transfer.file)
            if transfer.parts == 1 {
                try move(location, to: dest)
            } else {
                try move(location, to: transfer.partURL(transfer.part, in: directory))
                guard try join(transfer, into: dest) else { return }   // more to come
            }
            forgetProgress(transfer.id)
            onFinish(transfer.id, downloadTask.taskIdentifier, dest)
        } catch {
            forgetProgress(transfer.id)
            onFinish(transfer.id, downloadTask.taskIdentifier, nil)
        }
    }

    private func move(_ file: URL, to dest: URL) throws {
        try? FileManager.default.removeItem(at: dest)
        try FileManager.default.moveItem(at: file, to: dest)
    }

    /// Puts the parts together once they're all here; false until then.
    private func join(_ transfer: Transfer, into dest: URL) throws -> Bool {
        let parts = (0..<transfer.parts).map { transfer.partURL($0, in: directory) }
        guard parts.allSatisfy({ FileManager.default.fileExists(atPath: $0.path) }) else { return false }
        let whole = transfer.partURL(transfer.parts, in: directory)
        try Data().write(to: whole)
        let handle = try FileHandle(forWritingTo: whole)
        defer { try? handle.close() }
        for part in parts { try handle.write(contentsOf: Data(contentsOf: part, options: .mappedIfSafe)) }
        guard try handle.offset() == UInt64(transfer.size) else { throw URLError(.cannotDecodeContentData) }
        try move(whole, to: dest)
        for part in parts { try? FileManager.default.removeItem(at: part) }
        return true
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Success was already reported from didFinishDownloadingTo.
        guard let error, let transfer = Transfer(task) else { return }
        forgetProgress(transfer.id)
        if (error as? URLError)?.code == .cancelled { return }
        onFinish(transfer.id, task.taskIdentifier, nil)
    }

    private func forgetProgress(_ id: ID) {
        _ = progress.withLock { $0.removeValue(forKey: id) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        onEventsDone()
    }
}

/// Watches network reachability.
@Observable
final class Connectivity {
    private(set) var isOnline = true
    @ObservationIgnored private let monitor = NWPathMonitor()

    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor in self?.isOnline = online }
        }
        monitor.start(queue: DispatchQueue(label: "connectivity"))
    }
}

/// Keeps the app running for a moment after it goes to the background, until `end()` or iOS says stop.
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask { [weak self] in self?.end() }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
