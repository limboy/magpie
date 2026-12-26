import Foundation
import Network
import Observation
import Synchronization
import UIKit

/// Keeps audio files on disk so tracks play without a connection.
/// Files live in Application Support/Downloads/<recordID>.<ext>, excluded from iCloud backup.
///
/// Transfers run on a background URLSession, so a bulk download keeps going when the phone
/// locks or the app is suspended, and iOS relaunches the app to hand over finished files.
/// Songs from Radio first need their address looked up, and long ones arrive in parts.
@Observable
final class Downloads {
    enum State: Equatable {
        case none
        case queued
        case downloading(Double)
        case done
        case failed
    }

    private(set) var states: [String: State] = [:]
    private(set) var totalBytes: Int64 = 0
    private var files: [String: URL] = [:]

    /// iOS hands this over when it relaunches the app for finished background transfers.
    static var backgroundCompletion: (() -> Void)?
    static let sessionID = "me.limboy.music.downloads"

    @ObservationIgnored private var tasks: [String: [URLSessionDownloadTask]] = [:]
    /// Radio songs whose address is being looked up, one at a time.
    @ObservationIgnored private var lookups: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastLookup: Task<Void, Never>?
    @ObservationIgnored private var tracks: [String: Track] = [:]
    @ObservationIgnored private var session: URLSession!

    private let directory: URL = {
        var dir = URL.applicationSupportDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()

    init() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for url in urls where !url.lastPathComponent.hasPrefix(".") {
            let id = url.deletingPathExtension().lastPathComponent
            files[id] = url
            states[id] = .done
        }
        recomputeSize()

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

    func state(for track: Track) -> State { states[track.id] ?? .none }

    func isDownloaded(_ track: Track) -> Bool { files[track.id] != nil }

    func localURL(for track: Track) -> URL? { files[track.id] }

    func downloadedCount(in tracks: [Track]) -> Int { tracks.reduce(0) { $0 + (files[$1.id] != nil ? 1 : 0) } }

    var downloadedCount: Int { files.count }

    var inProgress: [String] {
        states.compactMap { id, s in
            switch s { case .queued, .downloading: id; default: nil }
        }
    }

    var isBusy: Bool { !inProgress.isEmpty }

    // MARK: Actions

    func download(_ list: [Track]) {
        for t in list where files[t.id] == nil && tasks[t.id] == nil && lookups[t.id] == nil {
            tracks[t.id] = t
            states[t.id] = .queued
            if let remote = t.remote {
                lookUp(t.id, remote)
            } else {
                let ext = (t.song as NSString).pathExtension
                start(t.id, [(t.audioURL, Transfer(file: "\(t.id).\(ext.isEmpty ? "mp3" : ext)"))])
            }
        }
    }

    private func lookUp(_ id: String, _ remote: Track.Remote) {
        let previous = lastLookup
        let background = BackgroundTime()
        let task = Task { [weak self] in
            defer { background.end() }
            await previous?.value
            guard !Task.isCancelled else { return }
            let file = await Self.findFile(remote.videoID)
            guard let self, !Task.isCancelled else { return }
            self.lookups[id] = nil
            guard let file else {
                self.tracks[id] = nil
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

    func cancel(_ track: Track) {
        stop(track.id)
        if files[track.id] == nil { states[track.id] = nil }
    }

    func cancelAll() {
        for id in Set(tasks.keys).union(lookups.keys) {
            stop(id)
            if files[id] == nil { states[id] = nil }
        }
    }

    private func stop(_ id: String) {
        lookups.removeValue(forKey: id)?.cancel()
        if let running = tasks.removeValue(forKey: id) {
            running.forEach { $0.cancel() }
            removeParts(id)
        }
        tracks[id] = nil
    }

    private func removeParts(_ id: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(".\(id).") {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }

    func remove(_ list: [Track]) {
        for t in list {
            cancel(t)
            if let url = files.removeValue(forKey: t.id) {
                try? FileManager.default.removeItem(at: url)
            }
            states[t.id] = nil
        }
        recomputeSize()
    }

    func removeAll() {
        cancelAll()
        for url in files.values { try? FileManager.default.removeItem(at: url) }
        files.removeAll()
        states.removeAll()
        recomputeSize()
    }

    /// Drop files for tracks that were deleted from PocketBase.
    func prune(keeping ids: Set<String>) {
        for id in tasks.keys where !ids.contains(id) {
            stop(id)
            states[id] = nil
        }
        let stale = files.keys.filter { !ids.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale {
            if let url = files.removeValue(forKey: id) { try? FileManager.default.removeItem(at: url) }
            states[id] = nil
        }
        recomputeSize()
    }

    // MARK: Session events

    private func restore(_ running: [URLSessionDownloadTask]) {
        let known = Set(tasks.keys)
        for task in running {
            guard let id = Transfer(task)?.id else { task.cancel(); continue }
            guard files[id] == nil, !known.contains(id) else { continue }
            tasks[id, default: []].append(task)
            // A song in parts shows its progress with the next bytes that arrive.
            let expected = task.countOfBytesExpectedToReceive
            states[id] = expected > 0 && tasks[id]?.count == 1
                ? .downloading(Double(task.countOfBytesReceived) / Double(expected))
                : .queued
        }
    }

    /// Ignores events from a task that has since been cancelled or replaced.
    private func isCurrent(_ id: String, _ task: Int) -> Bool {
        tasks[id]?.contains { $0.taskIdentifier == task } ?? false
    }

    private func progressed(_ id: String, task: Int, fraction: Double) {
        guard isCurrent(id, task) else { return }
        if case .downloading(let old) = states[id], fraction - old < 0.02, fraction < 1 { return }
        states[id] = .downloading(fraction)
    }

    private func finished(_ id: String, task: Int, file: URL?) {
        guard isCurrent(id, task) else {
            // A finished file from a task we no longer track (e.g. after relaunch) is still good.
            if let file, files[id] == nil, FileManager.default.fileExists(atPath: file.path) {
                files[id] = file
                states[id] = .done
                recomputeSize()
            }
            return
        }
        let track = tracks[id]
        stop(id)   // if one part failed, the others are no use
        guard let file else {
            states[id] = .failed
            // The address may be what's wrong; get a new one next time.
            if let remote = track?.remote {
                Task { await YouTubeMusic.shared.forgetStream(for: remote.videoID) }
            }
            return
        }
        files[id] = file
        states[id] = .done
        totalBytes += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        // Keep artwork warm for offline use.
        if let track {
            Task { await ImageCache.shared.prefetch(track.artworkURLs) }
        }
    }

    private func recomputeSize() {
        totalBytes = files.values.reduce(Int64(0)) { sum, url in
            sum + Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }
}

/// What a download task is for, kept in its `taskDescription` so it survives a relaunch.
nonisolated private struct Transfer {
    let file: String   // <recordID>.<ext>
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
