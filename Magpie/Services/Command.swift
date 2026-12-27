import Foundation
import os

/// Runs the optional command-line tools, yt-dlp and ffmpeg.
nonisolated enum Command {
    private static let directories: [String] = {
        let home = NSHomeDirectory()
        return ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/.local/bin", "\(home)/.deno/bin", "/usr/bin", "/bin"]
    }()

    static func find(_ name: String) -> URL? {
        directories.lazy
            .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Stops the command after `timeout`, or when the task is cancelled. Runs off the
    /// Swift Concurrency cooperative thread pool.
    static func run(
        _ executable: URL,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> (status: Int32, output: String, error: String) {
        struct Running { var process: Process?; var isCancelled = false }
        let running = OSAllocatedUnfairLock(uncheckedState: Running())

        let result: (Int32, String, String) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let process = Process()
                    process.executableURL = executable
                    process.arguments = arguments
                    process.environment = environment()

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
                    running.withLockUnchecked {
                        $0.process = process
                        if $0.isCancelled { process.terminate() }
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
        } onCancel: {
            running.withLockUnchecked {
                $0.isCancelled = true
                $0.process?.terminate()
            }
        }
        try Task.checkCancellation()
        return result
    }

    private static func environment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        var path = directories
        // Include any nvm node bin if present so yt-dlp JS challenges work from GUI launches.
        let nvmDir = "\(NSHomeDirectory())/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) {
            path += versions.sorted().reversed().prefix(2).map { "\(nvmDir)/\($0)/bin" }
        }
        path += (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        env["PATH"] = path.filter { !$0.isEmpty && seen.insert($0).inserted }.joined(separator: ":")
        return env
    }
}
