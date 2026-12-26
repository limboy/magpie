import Foundation
import Network
import Observation
import Synchronization

/// Keeps audio files on disk so tracks play without a connection.
/// Files live in Application Support/Downloads/<recordID>.<ext>, excluded from iCloud backup.
///
/// Transfers run on a background URLSession, so a bulk download keeps going when the phone
/// locks or the app is suspended, and iOS relaunches the app to hand over finished files.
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

    @ObservationIgnored private var tasks: [String: URLSessionDownloadTask] = [:]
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
        for t in list where t.remote == nil && files[t.id] == nil && tasks[t.id] == nil {
            let ext = (t.song as NSString).pathExtension
            let task = session.downloadTask(with: t.audioURL)
            task.taskDescription = "\(t.id).\(ext.isEmpty ? "mp3" : ext)"
            tasks[t.id] = task
            tracks[t.id] = t
            states[t.id] = .queued
            task.resume()
        }
    }

    func cancel(_ track: Track) {
        tasks.removeValue(forKey: track.id)?.cancel()
        tracks[track.id] = nil
        if files[track.id] == nil { states[track.id] = nil }
    }

    func cancelAll() {
        for (id, task) in tasks {
            task.cancel()
            if files[id] == nil { states[id] = nil }
        }
        tasks.removeAll()
        tracks.removeAll()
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
            tasks.removeValue(forKey: id)?.cancel()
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
        for task in running {
            guard let name = task.taskDescription else { task.cancel(); continue }
            let id = (name as NSString).deletingPathExtension
            guard files[id] == nil, tasks[id] == nil else { continue }
            tasks[id] = task
            let expected = task.countOfBytesExpectedToReceive
            states[id] = expected > 0
                ? .downloading(Double(task.countOfBytesReceived) / Double(expected))
                : .queued
        }
    }

    /// Ignores events from a task that has since been cancelled or replaced.
    private func isCurrent(_ id: String, _ task: Int) -> Bool {
        tasks[id]?.taskIdentifier == task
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
        tasks[id] = nil
        let track = tracks.removeValue(forKey: id)
        guard let file else {
            states[id] = .failed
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

/// URLSession delegate for the background session. Runs off the main actor: the finished file
/// has to be moved before `didFinishDownloadingTo` returns, then results hop to `Downloads`.
nonisolated private final class SessionBridge: NSObject, URLSessionDownloadDelegate, Sendable {
    typealias ID = String
    private let directory: URL
    private let onProgress: @Sendable (ID, Int, Double) -> Void
    private let onFinish: @Sendable (ID, Int, URL?) -> Void
    private let onEventsDone: @Sendable () -> Void
    private let lastReported = Mutex<[Int: Double]>([:])

    init(directory: URL,
         onProgress: @escaping @Sendable (ID, Int, Double) -> Void,
         onFinish: @escaping @Sendable (ID, Int, URL?) -> Void,
         onEventsDone: @escaping @Sendable () -> Void) {
        self.directory = directory
        self.onProgress = onProgress
        self.onFinish = onFinish
        self.onEventsDone = onEventsDone
    }

    private static func id(of task: URLSessionTask) -> ID? {
        task.taskDescription.map { ($0 as NSString).deletingPathExtension }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let id = Self.id(of: downloadTask), totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        let report = lastReported.withLock { last in
            let key = downloadTask.taskIdentifier
            guard fraction - (last[key] ?? -1) >= 0.02 || fraction >= 1 else { return false }
            last[key] = fraction
            return true
        }
        if report { onProgress(id, downloadTask.taskIdentifier, fraction) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let name = downloadTask.taskDescription, let id = Self.id(of: downloadTask) else { return }
        _ = lastReported.withLock { $0.removeValue(forKey: downloadTask.taskIdentifier) }
        guard let http = downloadTask.response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            onFinish(id, downloadTask.taskIdentifier, nil)
            return
        }
        let dest = directory.appending(path: name)
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            onFinish(id, downloadTask.taskIdentifier, dest)
        } catch {
            onFinish(id, downloadTask.taskIdentifier, nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // Success was already reported from didFinishDownloadingTo.
        guard let error, let id = Self.id(of: task) else { return }
        _ = lastReported.withLock { $0.removeValue(forKey: task.taskIdentifier) }
        if (error as? URLError)?.code == .cancelled { return }
        onFinish(id, task.taskIdentifier, nil)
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
