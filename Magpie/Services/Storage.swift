import Foundation

nonisolated enum Storage {
    static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // Named by bundle ID, so a dev copy keeps its own data, and so it
        // never meets the Electron Magpie's "magpie" folder (names here
        // ignore case).
        let url = base.appendingPathComponent(bundleID, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let bundleID = Bundle.main.bundleIdentifier ?? "com.limboy.magpie"

    /// The app was called Wren. On first launch as Magpie, copy its library
    /// and settings over; the originals stay where they were.
    static func migrateFromWren() {
        let defaults = UserDefaults.standard
        let flag = "migratedFromWren"
        guard !defaults.bool(forKey: flag) else { return }
        defaults.set(true, forKey: flag)

        let isDev = bundleID.hasSuffix(".dev")
        let oldID = isDev ? "com.limboy.wren.dev" : "com.limboy.wren"
        if let old = UserDefaults(suiteName: oldID)?.persistentDomain(forName: oldID) {
            for (key, value) in old where defaults.object(forKey: key) == nil {
                defaults.set(value, forKey: key)
            }
        }

        let fileManager = FileManager.default
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let oldDirectory = base.appendingPathComponent(isDev ? oldID : "Wren", isDirectory: true)
        let newDirectory = base.appendingPathComponent(bundleID, isDirectory: true)
        guard fileManager.fileExists(atPath: oldDirectory.path),
              !fileManager.fileExists(atPath: newDirectory.appendingPathComponent("library.json").path)
        else { return }
        try? fileManager.removeItem(at: newDirectory)
        try? fileManager.copyItem(at: oldDirectory, to: newDirectory)
    }

    static func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Reads a saved file. One that exists but can't be decoded is moved
    /// aside first, so the next save can't overwrite the user's data with an
    /// empty library.
    static func read<T: Decodable>(_ type: T.Type, from name: String) -> T? {
        guard let data = try? Data(contentsOf: url(name)) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            NSLog("Magpie: couldn't read \(name), keeping a copy: \(error)")
            let stamp = Int(Date().timeIntervalSince1970)
            try? FileManager.default.moveItem(at: url(name), to: url("\(name).unreadable-\(stamp)"))
            return nil
        }
    }

    /// Saves run one at a time, in order, so an older snapshot can never
    /// land on top of a newer one.
    private static let queue = DispatchQueue(label: "com.limboy.magpie.storage", qos: .utility)

    /// Encodes and writes off the main thread.
    static func save(_ value: any Encodable & Sendable, to name: String) {
        queue.async { write(value, to: name) }
    }

    /// Builds the value off the main thread too, then saves it.
    static func save(to name: String, _ make: @escaping @Sendable () -> any Encodable) {
        queue.async { write(make(), to: name) }
    }

    /// Encodes and writes before returning, after any saves already queued;
    /// used when the app is about to quit.
    static func saveNow(_ value: any Encodable & Sendable, to name: String) {
        queue.sync { write(value, to: name) }
    }

    private static func write(_ value: any Encodable, to name: String) {
        do {
            try JSONEncoder().encode(value).write(to: url(name), options: .atomic)
        } catch {
            NSLog("Magpie: couldn't save \(name): \(error)")
        }
    }
}
