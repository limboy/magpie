import Foundation

/// Asks iCloud to bring a file to the phone, or to take it off again. iCloud does the work itself, so
/// a download it was asked for goes on while the app is suspended.
nonisolated enum CloudFile {
    static func request(_ url: URL) throws {
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }

    /// Returns once the file is on the phone. Cancelling only stops the wait.
    @concurrent static func fetch(_ url: URL) async throws {
        try? request(url)   // files from other providers aren't iCloud's, but the read below gets those too
        // Documented as safe to cancel from any thread.
        nonisolated(unsafe) let coordinator = NSFileCoordinator()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                coordinator.coordinate(with: [.readingIntent(with: url)], queue: OperationQueue()) { error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                }
            }
        } onCancel: {
            coordinator.cancel()
        }
        guard FolderScanner.cloudState(of: url).isLocal else { throw CocoaError(.fileNoSuchFile) }
    }

    /// Frees the space the file takes up here. It stays in iCloud.
    @concurrent static func evict(_ url: URL) async throws {
        try FileManager.default.evictUbiquitousItem(at: url)
    }
}
