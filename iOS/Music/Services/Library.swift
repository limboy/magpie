import Foundation
import Observation

/// The audio files in the folders the user chose, usually in iCloud Drive.
///
/// What was found is kept on this phone, so the library opens instantly, also when a file has since been
/// evicted by iCloud. Folders are looked through again on launch, when the app comes back, and on request.
@Observable
final class Library {
    /// A folder the user chose. The bookmark is what gives the app access to it after a relaunch.
    struct Root: Codable, Identifiable {
        let id: UUID
        var name: String
        var bookmark: Data
    }

    private struct Entry: Codable {
        let folder: Location
        let name: String
        var size: Int
        var modified: Date
        var added: Date
        var cloud: FolderScanner.Cloud
        /// Nil until the file has been on the phone to be read.
        var tags: AudioTags?

        var id: String { ([folder.root.uuidString] + folder.folders + [name]).joined(separator: "/") }
    }

    private struct Snapshot: Codable {
        var roots: [Root]
        var entries: [Entry]
        var refreshedAt: Date?
    }

    private(set) var roots: [Root] = []
    /// Chosen folders that can't be opened right now. Their tracks stay listed.
    private(set) var unavailable: Set<UUID> = []
    /// Everything, newest first.
    private(set) var tracks: [Track] = []
    private(set) var sections: [LibrarySection] = []
    /// How the songs in each section are sorted.
    var order = TrackOrder.saved {
        didSet {
            guard order != oldValue else { return }
            order.save()
            rebuild()
        }
    }
    private(set) var isRefreshing = false
    /// Files being read for their title, artist and cover.
    private(set) var reading: (done: Int, total: Int)?
    private(set) var lastRefreshed: Date?

    private var entries: [String: Entry] = [:]
    @ObservationIgnored private var byID: [String: Track] = [:]
    @ObservationIgnored private var byVideoID: [String: Track] = [:]
    /// Where the chosen folders are, once opened.
    private var urls: [UUID: URL] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var wantsRefresh = false
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var readTask: Task<Void, Never>?
    /// Added while folders were being looked through, so possibly missing from the result.
    @ObservationIgnored private var justAdded: Set<String> = []

    /// Lets the player show a track's title and cover as soon as they've been read.
    @ObservationIgnored var onTracksChange: ([String: Track]) -> Void = { _ in }

    private let fileURL: URL

    init() {
        let dir = URL.applicationSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appending(path: "folders.json")
        if let data = try? Data(contentsOf: fileURL),
           let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) {
            roots = snapshot.roots
            entries = Dictionary(snapshot.entries.map { ($0.id, $0) }) { a, _ in a }
            lastRefreshed = snapshot.refreshedAt
        }
        rebuild()
    }

    func persist() {
        let snapshot = Snapshot(roots: roots, entries: Array(entries.values), refreshedAt: lastRefreshed)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    // MARK: Tracks

    /// The library's own version of a track: itself, or the file a song from Radio was saved as.
    func file(for track: Track) -> Track? {
        track.isFile ? byID[track.id] : track.videoID.flatMap { byVideoID[$0] }
    }

    func cloudState(_ track: Track) -> FolderScanner.Cloud? { entries[track.id]?.cloud }

    func isLocal(_ track: Track) -> Bool { cloudState(track)?.isLocal ?? false }

    /// Whether the folder the track is in can be opened.
    func isReachable(_ track: Track) -> Bool {
        guard let root = track.folder?.root else { return false }
        return !unavailable.contains(root)
    }

    /// Whether title and length are the file's own rather than a guess from its name.
    func hasRead(_ track: Track) -> Bool { !track.isFile || entries[track.id]?.tags != nil }

    func size(of track: Track) -> Int { entries[track.id]?.size ?? 0 }

    func url(for track: Track) -> URL? {
        guard let folder = track.folder, let name = track.fileName else { return nil }
        return url(folder)?.appending(path: name, directoryHint: .notDirectory)
    }

    private func url(_ folder: Location) -> URL? {
        urls[folder.root].map { folder.folders.reduce($0) { $0.appending(path: $1, directoryHint: .isDirectory) } }
    }

    func section(for track: Track) -> LibrarySection? {
        track.folder.flatMap { folder in sections.first { $0.id == Self.sectionID(folder) } }
    }

    /// A reachable folder where newly downloaded songs can be saved.
    struct SaveTarget: Identifiable, Hashable {
        let id: String
        let title: String
        let folder: Location
    }

    var saveTargets: [SaveTarget] {
        let sectionTargets = sections.compactMap { section -> SaveTarget? in
            guard let loc = section.tracks.first?.folder, !unavailable.contains(loc.root) else { return nil }
            return SaveTarget(
                id: section.id,
                title: section.title,
                folder: Location(root: loc.root, folders: Array(loc.folders.prefix(1)))
            )
        }
        if !sectionTargets.isEmpty { return sectionTargets }
        return roots.compactMap { root in
            guard !unavailable.contains(root.id) else { return nil }
            return SaveTarget(id: root.id.uuidString, title: root.name, folder: Location(root: root.id, folders: []))
        }
    }

    func saveTarget(preferredSectionID: String) -> SaveTarget? {
        let targets = saveTargets
        return targets.first { $0.id == preferredSectionID } ?? targets.first
    }

    private static func sectionID(_ folder: Location) -> String {
        ([folder.root.uuidString] + folder.folders.prefix(1)).joined(separator: "/")
    }

    private func rebuild() {
        let names = FileNames(entries.values.map { ($0.folder, $0.name) })
        let sorted = entries.map { (id: $0.key, entry: $0.value) }
            .sorted { ($0.entry.added, $1.id) > ($1.entry.added, $0.id) }
        var all: [Track] = []
        var folders: [Location: [Track]] = [:]
        for (id, entry) in sorted {
            let guess = names.credit(entry.name, in: entry.folder)
            let tags = entry.tags ?? AudioTags()
            let track = Track(
                id: id,
                title: tags.title.isEmpty ? guess.title : tags.title,
                artist: tags.artist.isEmpty ? guess.artist : tags.artist,
                album: tags.album,
                seconds: tags.seconds,
                artwork: tags.cover.map(Covers.url),
                folder: entry.folder,
                fileName: entry.name,
                videoID: tags.videoID
            )
            all.append(track)
            folders[entry.folder, default: []].append(track)
        }
        tracks = all
        byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        byVideoID = Dictionary(all.compactMap { t in t.videoID.map { ($0, t) } }) { a, _ in a }
        sections = makeSections(folders)
        onTracksChange(byID)
    }

    private func makeSections(_ folders: [Location: [Track]]) -> [LibrarySection] {
        let sections = roots.flatMap { root in
            let inRoot = folders.filter { $0.key.root == root.id }
            return Dictionary(grouping: inRoot) { $0.key.folders.first ?? "" }
                .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
                .map { name, content in
                    let groups = order.key != .standard ? [sorted(content.flatMap(\.value))] : content.map { folder, tracks in
                        // Something in a deeper folder is usually an album or a course, which has an order of its own.
                        let deeper = folder.folders.dropFirst()
                        return LibrarySection.Group(heading: deeper.joined(separator: " / "), tracks: deeper.isEmpty ? tracks : tracks.sorted {
                            ($0.fileName ?? "").localizedStandardCompare($1.fileName ?? "") == .orderedAscending
                        })
                    }.sorted { $0.heading.localizedStandardCompare($1.heading) == .orderedAscending }
                    let section = LibrarySection(id: Self.sectionID(content[0].key), title: name.isEmpty ? root.name : name, groups: groups)
                    return (section, root.name)
                }
        }
        // Two chosen folders may both have a "Songs".
        let counts = Dictionary(grouping: sections) { $0.0.title }.mapValues(\.count)
        return sections.map { section, root in
            guard counts[section.title] ?? 0 > 1, section.title != root else { return section }
            return LibrarySection(id: section.id, title: "\(section.title) · \(root)", groups: section.groups)
        }
    }

    /// One list across all folders of a section: an order chosen for the songs wouldn't show if each folder had its own.
    private func sorted(_ tracks: [Track]) -> LibrarySection.Group {
        LibrarySection.Group(heading: "", tracks: order.sorted(tracks) { entries[$0.id]?.added ?? .distantPast })
    }

    // MARK: Chosen folders

    enum FolderError: LocalizedError {
        case alreadyIncluded(String)
        case noFolder

        var errorDescription: String? {
            switch self {
            case .alreadyIncluded(let name): "This folder is already part of “\(name)”."
            case .noFolder: "None of your music folders can be opened."
            }
        }
    }

    func addFolder(_ url: URL) throws {
        let isScoped = url.startAccessingSecurityScopedResource()
        do {
            let path = Self.comparablePath(url)
            if let root = roots.first(where: { urls[$0.id].map { path.hasPrefix(Self.comparablePath($0)) } ?? false }) {
                throw FolderError.alreadyIncluded(root.name)
            }
            let bookmark = try url.bookmarkData()
            // A folder around ones chosen earlier takes their place, or their songs would be listed twice.
            for root in roots where urls[root.id].map({ Self.comparablePath($0).hasPrefix(path) }) ?? false {
                forget(root.id)
            }
            let root = Root(id: UUID(), name: url.lastPathComponent, bookmark: bookmark)
            roots.append(root)
            urls[root.id] = url
        } catch {
            if isScoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        rebuild()
        persist()
    }

    /// Takes the folder out of the library. The files stay where they are.
    func removeFolder(_ id: UUID) {
        forget(id)
        rebuild()
        persist()
    }

    private func forget(_ id: UUID) {
        roots.removeAll { $0.id == id }
        entries = entries.filter { $0.value.folder.root != id }
        unavailable.remove(id)
        urls.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
    }

    private static func comparablePath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().path(percentEncoded: false).trimmingSuffix("/") + "/"
    }

    /// Gets access to the chosen folders. Access is kept for as long as the app runs.
    func open() async {
        if let openTask { return await openTask.value }
        let task = Task {
            for root in roots where urls[root.id] == nil {
                let resolved = await Self.resolve(root.bookmark)
                guard let index = roots.firstIndex(where: { $0.id == root.id }) else { continue }
                guard let resolved else { unavailable.insert(root.id); continue }
                urls[root.id] = resolved.url
                roots[index].name = resolved.url.lastPathComponent
                if let bookmark = resolved.renewed { roots[index].bookmark = bookmark }
            }
            openTask = nil
        }
        openTask = task
        await task.value
    }

    @concurrent private static func resolve(_ bookmark: Data) async -> (url: URL, renewed: Data?)? {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale) else { return nil }
        _ = url.startAccessingSecurityScopedResource()
        return (url, isStale ? try? url.bookmarkData() : nil)
    }

    // MARK: Looking through folders

    /// Finds what was added, changed or removed. Reading new files goes on after this returns.
    func refresh() async {
        guard !roots.isEmpty else { return }
        wantsRefresh = true
        if let refreshTask { return await refreshTask.value }
        let task = Task {
            isRefreshing = true
            while wantsRefresh {
                wantsRefresh = false
                await lookThroughFolders()
            }
            isRefreshing = false
            refreshTask = nil
        }
        refreshTask = task
        await task.value
    }

    private func lookThroughFolders() async {
        await open()
        justAdded = []
        for root in roots {
            guard let url = urls[root.id] else { continue }
            let result = try? await FolderScanner.scan(url)
            guard urls[root.id] == url else { continue }   // removed meanwhile
            if let result {
                unavailable.remove(root.id)
                merge(result, from: root.id)
            } else {
                // The folder may have been moved or renamed: find it again next time.
                unavailable.insert(root.id)
                urls.removeValue(forKey: root.id)?.stopAccessingSecurityScopedResource()
            }
        }
        if unavailable.isEmpty { lastRefreshed = .now }
        rebuild()
        persist()
        readNewFiles()
    }

    private func merge(_ result: FolderScanner.Result, from root: UUID) {
        var merged = entries.filter { id, entry in
            entry.folder.root != root || justAdded.contains(id)
                || result.unreadable.contains { entry.folder.folders.starts(with: $0) }
        }
        for file in result.files {
            var entry = Entry(folder: Location(root: root, folders: file.folders), name: file.name, size: file.size,
                              modified: file.modified, added: file.added, cloud: file.cloud)
            if let old = entries[entry.id], old.tags != nil {
                if !file.cloud.isLocal {
                    // Keep what's known, and what it was known for: if the file did change, that shows once it's here.
                    entry = old
                    entry.cloud = file.cloud
                } else if old.size == file.size, abs(old.modified.timeIntervalSince(file.modified)) < 1 {
                    entry.tags = old.tags
                }
            }
            merged[entry.id] = entry
        }
        entries = merged
    }

    private func readNewFiles() {
        guard readTask == nil else { return }
        readTask = Task {
            while true {
                let files = tracks.filter { isLocal($0) && !hasRead($0) }
                    .compactMap { track in url(for: track).map { (id: track.id, url: $0) } }
                if files.isEmpty { break }
                await read(files)
            }
            reading = nil
            persist()
            Covers.removeAll(except: Set(entries.values.compactMap(\.tags?.cover)))
            readTask = nil
        }
    }

    private func read(_ files: [(id: String, url: URL)]) async {
        reading = (0, files.count)
        var remaining = files.makeIterator()
        var shown = ContinuousClock.now
        var done = 0
        await withTaskGroup(of: (String, AudioTags).self) { group in
            func addNext() {
                guard let file = remaining.next() else { return }
                group.addTask { (file.id, await AudioTags.read(file.url)) }
            }
            for _ in 0..<4 { addNext() }
            for await (id, tags) in group {
                entries[id]?.tags = tags
                done += 1
                addNext()
                // Showing every single one would keep the list busy.
                guard shown.duration(to: .now) > .seconds(1) else { continue }
                reading = (done, files.count)
                rebuild()
                shown = .now
            }
        }
        rebuild()
    }

    // MARK: Changes to single files

    /// Call when a file has come from iCloud, to read it if that hasn't happened yet.
    func arrived(_ track: Track) async {
        guard let url = url(for: track), let folder = track.folder,
              let file = FolderScanner.file(at: url, in: folder.folders), file.cloud.isLocal else { return }
        let old = entries[track.id]
        let isUnchanged = old?.size == file.size && old.map { abs($0.modified.timeIntervalSince(file.modified)) < 1 } == true
        var tags = isUnchanged ? old?.tags : nil
        if tags == nil { tags = await AudioTags.read(url) }
        guard entries[track.id] != nil else { return }
        entries[track.id]?.size = file.size
        entries[track.id]?.modified = file.modified
        entries[track.id]?.cloud = file.cloud
        entries[track.id]?.tags = tags
        rebuild()
        persist()
    }

    /// Call when a file is only in iCloud any more, and `persist` after the last one.
    func left(_ track: Track) {
        entries[track.id]?.cloud = .remote(requested: false)
    }

    /// Puts a finished file into the folder the track belongs to. `preferred` names the section to use if it has none.
    func add(_ file: URL, for track: Track, preferred: String?) async throws {
        await open()
        let folder = [track.folder, sections.first { $0.title == preferred }?.tracks.first?.folder.map {
            Location(root: $0.root, folders: Array($0.folders.prefix(1)))
        }, roots.first { urls[$0.id] != nil }.map { Location(root: $0.id, folders: []) }]
            .compactMap(\.self).first { urls[$0.root] != nil }
        guard let folder, let directory = url(folder) else { throw FolderError.noFolder }
        let target = try await RadioFile.move(file, to: directory, name: RadioFile.name(for: track))
        let tags = await AudioTags.read(target)
        guard let found = FolderScanner.file(at: target, in: folder.folders) else { throw CocoaError(.fileNoSuchFile) }
        let entry = Entry(folder: folder, name: found.name, size: found.size, modified: found.modified,
                          added: found.added, cloud: found.cloud, tags: tags)
        entries[entry.id] = entry
        justAdded.insert(entry.id)
        rebuild()
        persist()
    }
}

private extension String {
    func trimmingSuffix(_ suffix: Character) -> String {
        var text = self
        while text.last == suffix { text.removeLast() }
        return text
    }
}
