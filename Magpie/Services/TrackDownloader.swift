import Foundation
import Observation
import os

nonisolated enum TrackDownloadState: Equatable, Sendable {
    case idle
    case downloading
    case downloaded(URL)
    case failed(String)
}

nonisolated enum TrackDownloadError: LocalizedError, Sendable {
    case noTargetFolder
    case previewNotDownloadable
    case commandMissing(String)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .noTargetFolder: "Open a folder or collection to download tracks into."
        case .previewNotDownloadable: "Preview clips cannot be downloaded."
        case .commandMissing(let cmd): "Requires \(cmd) to download from this source."
        case .downloadFailed(let msg): msg
        }
    }
}

/// Downloads remote radio tracks into the user's current library folder with
/// clean filenames, embedded metadata tags, and cover artwork.
@Observable
final class TrackDownloader {
    private(set) var states: [String: TrackDownloadState] = [:]

    private static let maxConcurrentDownloads = 2

    private struct PendingDownload {
        let meta: RemoteTrackMeta
        let folder: URL
        let resolvers: ResolverRegistry
        let cookiesFromBrowser: String
        let onSaved: (URL) async -> Void
    }

    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingQueue: [PendingDownload] = []
    @ObservationIgnored private var activeCount = 0

    func state(for id: String) -> TrackDownloadState {
        states[id] ?? .idle
    }

    func canDownload(_ meta: RemoteTrackMeta) -> Bool {
        !meta.isPreview && meta.resolverID != ITunesPreviewResolver.resolverID
    }

    func download(
        meta: RemoteTrackMeta,
        to folder: URL,
        resolvers: ResolverRegistry,
        sources: ResolverPluginManager?,
        onSaved: @escaping (URL) async -> Void
    ) {
        if case .downloading = state(for: meta.id) { return }
        if case .downloaded = state(for: meta.id) { return }
        guard canDownload(meta) else {
            states[meta.id] = .failed(TrackDownloadError.previewNotDownloadable.localizedDescription)
            return
        }

        let cookiesFromBrowser = sources?.settingValue("cookiesFromBrowser", for: "youtube-music") ?? ""
        states[meta.id] = .downloading
        pendingQueue.append(PendingDownload(
            meta: meta,
            folder: folder,
            resolvers: resolvers,
            cookiesFromBrowser: cookiesFromBrowser,
            onSaved: onSaved
        ))
        pumpQueue()
    }

    private func pumpQueue() {
        while activeCount < Self.maxConcurrentDownloads, !pendingQueue.isEmpty {
            let job = pendingQueue.removeFirst()
            let trackID = job.meta.id
            activeCount += 1
            tasks[trackID] = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.tasks.removeValue(forKey: trackID)
                    self.activeCount = max(0, self.activeCount - 1)
                    self.pumpQueue()
                }
                do {
                    let savedURL = try await Self.performDownload(
                        meta: job.meta,
                        destinationFolder: job.folder,
                        resolvers: job.resolvers,
                        cookiesFromBrowser: job.cookiesFromBrowser
                    )
                    self.states[trackID] = .downloaded(savedURL)
                    await job.onSaved(savedURL)
                } catch is CancellationError {
                    self.states.removeValue(forKey: trackID)
                } catch {
                    self.states[trackID] = .failed(error.localizedDescription)
                }
            }
        }
    }

    func reset() {
        pendingQueue.removeAll()
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        activeCount = 0
        states.removeAll()
    }

    // MARK: Download Implementation

    @concurrent static func performDownload(
        meta: RemoteTrackMeta,
        destinationFolder: URL,
        resolvers: ResolverRegistry,
        cookiesFromBrowser: String = ""
    ) async throws -> URL {
        guard !meta.isPreview, meta.resolverID != ITunesPreviewResolver.resolverID else {
            throw TrackDownloadError.previewNotDownloadable
        }

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("magpie-dl-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let downloadedFile: URL
        if meta.resolverID == "youtube-music" {
            downloadedFile = try await downloadYouTubeMusic(
                videoID: meta.externalID,
                tempDir: tempDir,
                cookiesFromBrowser: cookiesFromBrowser
            )
        } else {
            let stream = try await resolvers.resolveStream(for: meta)
            guard !stream.isPreview else {
                throw TrackDownloadError.previewNotDownloadable
            }
            downloadedFile = try await downloadStream(stream, tempDir: tempDir)
        }

        // Embed clean title/artist/album + cover artwork via ffmpeg lossless remux when available.
        let artworkFile = await downloadArtwork(meta: meta, tempDir: tempDir)
        let finalSource = await remuxWithMetadata(
            input: downloadedFile,
            artwork: artworkFile,
            track: meta.track,
            tempDir: tempDir
        ) ?? downloadedFile

        let ext = finalSource.pathExtension.isEmpty ? "m4a" : finalSource.pathExtension.lowercased()
        let baseName = sanitizedBaseName(for: meta.track)
        let destination = uniqueDestinationURL(in: destinationFolder, baseName: baseName, ext: ext)
        try fm.moveItem(at: finalSource, to: destination)
        return destination
    }

    nonisolated private static func downloadYouTubeMusic(
        videoID: String,
        tempDir: URL,
        cookiesFromBrowser: String
    ) async throws -> URL {
        guard let ytdlp = findExecutable("yt-dlp") else {
            throw TrackDownloadError.commandMissing("yt-dlp")
        }
        let hasFFmpeg = findExecutable("ffmpeg") != nil
        let outputTemplate = tempDir.appendingPathComponent("audio.%(ext)s").path

        var args = [
            "--no-playlist",
            "--no-warnings",
            "-N", "8",
            "-o", outputTemplate,
        ]
        if hasFFmpeg {
            args += ["-f", "234/140/bestaudio[ext=m4a]/bestaudio", "-x", "--audio-format", "m4a"]
        } else {
            args += ["-f", "140/bestaudio[ext=m4a]/bestaudio[acodec^=mp4a]/bestaudio"]
        }
        let browser = cookiesFromBrowser.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !browser.isEmpty && browser != "arc" {
            args += ["--cookies-from-browser", browser]
        }
        args.append("https://music.youtube.com/watch?v=\(videoID)")

        let (status, _, stderr) = try await runProcess(executable: ytdlp, arguments: args, timeout: 180)
        guard status == 0 else {
            let msg = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw TrackDownloadError.downloadFailed(msg.isEmpty ? "YouTube Music download failed." : msg)
        }

        let files = (try? FileManager.default.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil)) ?? []
        if let audio = files.first(where: { AudioFiles.extensions.contains($0.pathExtension.lowercased()) }) {
            return audio
        }
        throw TrackDownloadError.downloadFailed("Downloaded audio file was not found.")
    }

    nonisolated private static func downloadStream(_ stream: ResolvedStream, tempDir: URL) async throws -> URL {
        let isHLS = stream.contentType?.lowercased().contains("mpegurl") == true
            || stream.url.pathExtension.lowercased() == "m3u8"
            || stream.url.absoluteString.contains("hls_playlist")

        if isHLS {
            guard let ffmpeg = findExecutable("ffmpeg") else {
                throw TrackDownloadError.commandMissing("ffmpeg")
            }
            let outURL = tempDir.appendingPathComponent("audio.m4a")
            var args = ["-nostdin", "-y", "-v", "error"]
            if !stream.headers.isEmpty {
                let headerStr = stream.headers.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n") + "\r\n"
                args += ["-headers", headerStr]
            }
            args += ["-i", stream.url.absoluteString, "-vn", "-c:a", "copy", "-bsf:a", "aac_adtstoasc", outURL.path]
            let (status, _, stderr) = try await runProcess(executable: ffmpeg, arguments: args, timeout: 180)
            guard status == 0, FileManager.default.fileExists(atPath: outURL.path) else {
                throw TrackDownloadError.downloadFailed(stderr.isEmpty ? "Stream download failed." : stderr)
            }
            return outURL
        }

        var request = URLRequest(url: stream.url)
        request.timeoutInterval = 120
        for (key, value) in stream.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (tempFile, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempFile)
            throw TrackDownloadError.downloadFailed("Source returned an error while downloading.")
        }

        let ext = inferredExtension(stream: stream, response: http)
        let destination = tempDir.appendingPathComponent("audio.\(ext)")
        try FileManager.default.moveItem(at: tempFile, to: destination)
        return destination
    }

    nonisolated private static func downloadArtwork(meta: RemoteTrackMeta, tempDir: URL) async -> URL? {
        guard let url = meta.artworkURL else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for (key, value) in meta.artworkHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count > 128 else {
            return nil
        }
        let mime = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        let ext = mime.contains("png") ? "png" : "jpg"
        let file = tempDir.appendingPathComponent("cover.\(ext)")
        do {
            try data.write(to: file)
            return file
        } catch {
            return nil
        }
    }

    /// Losslessly remuxes audio (`-c:a copy`) with clean tags (title, artist, album)
    /// and cover art (transcoded to JPEG for universal MP4/ID3/FLAC compatibility).
    nonisolated private static func remuxWithMetadata(
        input: URL,
        artwork: URL?,
        track: Track,
        tempDir: URL
    ) async -> URL? {
        guard let ffmpeg = findExecutable("ffmpeg") else { return nil }
        let ext = input.pathExtension.lowercased()
        guard ["m4a", "mp3", "flac", "mp4"].contains(ext) else { return nil }

        func runRemux(includeArtwork: Bool) async -> URL? {
            let output = tempDir.appendingPathComponent("tagged-\(includeArtwork ? "art" : "meta").\(ext)")
            var args = ["-nostdin", "-y", "-v", "error", "-i", input.path]
            if includeArtwork, let artwork, ["m4a", "mp3", "flac"].contains(ext) {
                args += [
                    "-i", artwork.path,
                    "-map", "0:a:0",
                    "-map", "1:v:0",
                    "-c:a", "copy",
                    "-c:v", "mjpeg",
                    "-disposition:v:0", "attached_pic",
                ]
            } else {
                args += ["-map", "0:a:0", "-c:a", "copy"]
            }
            if !track.title.isEmpty { args += ["-metadata", "title=\(track.title)"] }
            if !track.artist.isEmpty { args += ["-metadata", "artist=\(track.artist)"] }
            if !track.album.isEmpty { args += ["-metadata", "album=\(track.album)"] }
            if ext == "m4a" || ext == "mp4" {
                args += ["-movflags", "+faststart"]
            }
            args.append(output.path)

            guard let (status, _, _) = try? await runProcess(executable: ffmpeg, arguments: args, timeout: 45),
                  status == 0,
                  FileManager.default.fileExists(atPath: output.path) else {
                return nil
            }
            return output
        }

        if artwork != nil, let withArt = await runRemux(includeArtwork: true) {
            return withArt
        }
        return await runRemux(includeArtwork: false)
    }

    // MARK: Helpers

    nonisolated static func sanitizedBaseName(for track: Track) -> String {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw: String
        if !artist.isEmpty && !title.isEmpty {
            raw = "\(artist) - \(title)"
        } else if !title.isEmpty {
            raw = title
        } else {
            raw = "Untitled"
        }
        let illegal = CharacterSet(charactersIn: "/:\\\0\n\r\t")
        let cleaned = raw.unicodeScalars.map { illegal.contains($0) ? Character(" ") : Character($0) }
        var normalized = String(cleaned)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        if normalized.isEmpty { normalized = "Untitled" }
        if normalized.count > 160 {
            normalized = String(normalized.prefix(160)).trimmingCharacters(in: .whitespaces)
        }
        return normalized
    }

    nonisolated private static func uniqueDestinationURL(in folder: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        let first = folder.appendingPathComponent("\(baseName).\(ext)")
        if !fm.fileExists(atPath: first.path) { return first }
        for index in 2...999 {
            let candidate = folder.appendingPathComponent("\(baseName) (\(index)).\(ext)")
            if !fm.fileExists(atPath: candidate.path) { return candidate }
        }
        return folder.appendingPathComponent("\(baseName)-\(UUID().uuidString.prefix(6)).\(ext)")
    }

    nonisolated private static func inferredExtension(stream: ResolvedStream, response: HTTPURLResponse) -> String {
        let urlExt = stream.url.pathExtension.lowercased()
        if AudioFiles.extensions.contains(urlExt) { return urlExt }
        let mime = (stream.contentType ?? response.value(forHTTPHeaderField: "Content-Type") ?? "")
            .lowercased()
            .split(separator: ";")
            .first
            .map(String.init) ?? ""
        switch mime {
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/aac", "audio/aacp": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        default: return "m4a"
        }
    }

    nonisolated private static func findExecutable(_ name: String) -> URL? {
        let home = NSHomeDirectory()
        let dirs = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.deno/bin", "/usr/bin", "/bin"]
        let fm = FileManager.default
        for dir in dirs {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// Executes an external process off the Swift Concurrency cooperative thread pool.
    nonisolated private static func runProcess(
        executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> (Int32, String, String) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = executable
                process.arguments = arguments

                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                var pathEntries = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.deno/bin", "/usr/bin", "/bin"]
                let nvmDir = "\(home)/.nvm/versions/node"
                if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) {
                    for ver in versions.sorted().reversed().prefix(2) {
                        pathEntries.append("\(nvmDir)/\(ver)/bin")
                    }
                }
                if let existing = env["PATH"], !existing.isEmpty {
                    pathEntries.append(contentsOf: existing.split(separator: ":").map(String.init))
                }
                var deduped: [String] = []
                var seen = Set<String>()
                for entry in pathEntries where !entry.isEmpty && seen.insert(entry).inserted {
                    deduped.append(entry)
                }
                env["PATH"] = deduped.joined(separator: ":")
                process.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = outPipe
                process.standardError = errPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: error)
                    return
                }

                let killer = DispatchWorkItem {
                    if process.isRunning { process.terminate() }
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
                let errBox = OSAllocatedUnfairLock<Data>(initialState: Data())
                let errGroup = DispatchGroup()
                errGroup.enter()
                DispatchQueue.global().async {
                    let captured = errPipe.fileHandleForReading.readDataToEndOfFile()
                    errBox.withLock { $0 = captured }
                    errGroup.leave()
                }
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                errGroup.wait()
                process.waitUntilExit()
                killer.cancel()

                continuation.resume(returning: (
                    process.terminationStatus,
                    String(data: outData, encoding: .utf8) ?? "",
                    String(data: errBox.withLock { $0 }, encoding: .utf8) ?? ""
                ))
            }
        }
    }
}
