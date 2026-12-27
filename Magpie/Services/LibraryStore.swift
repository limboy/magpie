import AppKit
import Observation

@Observable
final class LibraryStore {
    var collections: [LibraryCollection] = [] {
        didSet {
            revision &+= 1
            scheduleSave()
            watcher.watch(collections.flatMap(\.folders))
            updateFolderTrees()
        }
    }
    /// Each collection's subfolders, for the sidebar.
    private(set) var folderTrees: [UUID: [FolderNode]] = [:]
    var selection: SidebarItem? {
        didSet {
            scheduleSave()
            // After this frame, so the sidebar's highlight isn't held up by
            // the song list redrawing in it.
            afterFrame { [weak self] in self?.listSelection = self?.selection }
        }
    }
    /// What the song list (and the window's title) shows: the selection,
    /// once the sidebar has drawn it.
    private(set) var listSelection: SidebarItem?
    private(set) var favorites: Set<String> = [] {
        didSet {
            revision &+= 1
            scheduleSave()
        }
    }
    private(set) var playCounts: [String: Int] = [:] {
        didSet {
            revision &+= 1
            scheduleSave()
        }
    }
    private(set) var tracks: [String: Track] = [:] {
        didSet {
            revision &+= 1
            tracksRevision &+= 1
        }
    }
    /// In-memory remote tracks for transient sessions (never persisted).
    let remote = EphemeralTrackStore()
    private(set) var isLoadingMetadata = false
    /// Bumped whenever what the song list shows from the library (collections,
    /// tracks, favorites, play counts) changes, so it can cache its rows.
    private(set) var revision = 0
    /// Bumped only when `tracks` changes, so an index of them outlives plays and favorites.
    @ObservationIgnored private(set) var tracksRevision = 0

    // Written often by the player and never displayed, so not observed.
    @ObservationIgnored var lastTrackPath: String? { didSet { schedulePlaybackSave() } }
    @ObservationIgnored private(set) var positions: [String: Double] = [:]

    @ObservationIgnored private var modified: [String: Date] = [:]
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var metadataSaveTask: Task<Void, Never>?
    @ObservationIgnored private var playbackSaveTask: Task<Void, Never>?
    /// When reads that found no usable metadata happened, so they aren't
    /// retried on every refresh.
    @ObservationIgnored private var failedReads: [String: Date] = [:]
    @ObservationIgnored private var mountObserver: NSObjectProtocol?
    @ObservationIgnored private var isRestoring = false
    @ObservationIgnored private let watcher = FolderWatcher()
    @ObservationIgnored private var pendingChanges: Set<String> = []
    @ObservationIgnored private var changeTask: Task<Void, Never>?

    nonisolated private static let libraryFile = "library.json"
    nonisolated private static let metadataFile = "metadata.json"
    nonisolated private static let playbackFile = "playback.json"
    /// How long a file that couldn't be read is left alone, unless it changes.
    /// Some files (like iCloud downloads) become readable without a new date.
    private static let failedReadRetry: TimeInterval = 10 * 60

    init() {
        isRestoring = true
        if let snapshot = Storage.read(LibrarySnapshot.self, from: Self.libraryFile) {
            collections = snapshot.collections
            selection = snapshot.selection
            favorites = snapshot.favorites
            playCounts = snapshot.playCounts
        }
        if let playback = Storage.read(PlaybackSnapshot.self, from: Self.playbackFile) {
            positions = playback.positions
            lastTrackPath = playback.lastTrackPath
        } else if let snapshot = Storage.read(LibrarySnapshot.self, from: Self.libraryFile),
                  snapshot.positions != nil || snapshot.lastTrackPath != nil {
            // Saved before playback had its own file: move it over before the
            // library is next saved without it.
            positions = snapshot.positions ?? [:]
            lastTrackPath = snapshot.lastTrackPath
            Storage.save(playback, to: Self.playbackFile)
        }
        if let cache = Storage.read([String: CachedTrack].self, from: Self.metadataFile) {
            tracks = cache.mapValues(\.track)
            modified = cache.mapValues(\.modified)
        }
        if selection == nil, let first = collections.first { selection = .collection(first.id) }
        updateFolderTrees()
        listSelection = selection
        isRestoring = false

        ArtworkCache.shared.remoteMetadata = { [weak remote] id in remote?.meta(for: id) }
        LyricsCache.shared.isPreview = { [weak remote] id in remote?.meta(for: id)?.isPreview ?? false }

        watcher.onChange = { [weak self] paths in self?.foldersChanged(paths) }
        watcher.watch(collections.flatMap(\.folders))
        // A disk or share coming back brings its collections' songs with it.
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { _ = Task { await self?.refresh() } }
        }
        Task { await refresh() }
    }

    // MARK: Queries

    func track(for path: String) -> Track {
        if let remoteTrack = remote.track(for: path) { return remoteTrack }
        if let (file, index) = ChapterID.parse(path), let chapter = tracks[file]?.chapterTrack(index) {
            return chapter
        }
        return tracks[path] ?? .placeholder(path: path)
    }

    func remoteMeta(for id: String) -> RemoteTrackMeta? {
        remote.meta(for: id)
    }

    /// The book a path is, or one of whose chapters it is.
    func book(_ path: String) -> Track? {
        guard !RemoteTrackID.isRemote(path) else { return nil }
        return tracks[ChapterID.file(path)].flatMap { $0.isBook ? $0 : nil }
    }

    func chapter(_ id: String) -> Chapter? {
        ChapterID.parse(id).flatMap { tracks[$0.file]?.chapters?[safe: $0.index] }
    }

    /// A book's chapters as tracks to play.
    func chapterIDs(_ book: String) -> [String] {
        (tracks[book]?.chapters ?? []).map { ChapterID.make(book, $0.id) }
    }

    /// What plays from a list: a book is a folder, opened to play its
    /// chapters, so lists play past it.
    func playable(_ paths: [String]) -> [String] {
        paths.filter { ChapterID.parse($0) != nil || book($0) == nil }
    }

    func collection(_ id: UUID) -> LibraryCollection? {
        collections.first { $0.id == id }
    }

    func paths(for item: SidebarItem?) -> [String] {
        switch item {
        case .favorites:
            // Each starred book or song, then any starred chapters of it.
            var seen = Set<String>()
            return collections.flatMap(\.items).filter { seen.insert($0).inserted }.flatMap { path in
                (favorites.contains(path) ? [path] : []) + favoriteChapters(of: path)
            }
        case .collection(let id):
            return collection(id)?.items ?? []
        case .folder(let id, let folder):
            return collection(id)?.items(in: folder) ?? []
        case nil:
            return []
        }
    }

    func title(for item: SidebarItem?) -> String {
        switch item {
        case .favorites: "Favorites"
        case .collection(let id): collection(id)?.name ?? "Magpie"
        case .folder(_, let folder): (folder as NSString).lastPathComponent
        case nil: "Magpie"
        }
    }

    struct DownloadTarget: Identifiable, Hashable {
        let folder: URL
        let collectionID: UUID?
        let title: String
        let depth: Int

        var id: String { folder.path }
    }

    struct DownloadTargetGroup: Identifiable, Hashable {
        let id: UUID
        let name: String
        let targets: [DownloadTarget]
    }

    /// Available download folders grouped by collection, including watched subfolders.
    func downloadTargetGroups() -> [DownloadTargetGroup] {
        let fm = FileManager.default
        func existingDir(_ path: String) -> URL? {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        var groups: [DownloadTargetGroup] = []
        for col in collections {
            var targets: [DownloadTarget] = []
            var seen = Set<String>()

            func appendIfValid(_ path: String, title: String, depth: Int) {
                guard let dir = existingDir(path), seen.insert(dir.path).inserted else { return }
                targets.append(DownloadTarget(folder: dir, collectionID: col.id, title: title, depth: depth))
            }

            func walk(_ nodes: [FolderNode], depth: Int) {
                for node in nodes {
                    appendIfValid(node.path, title: node.name, depth: depth)
                    walk(node.children, depth: depth + 1)
                }
            }

            let tree = folderTrees[col.id] ?? []
            if col.folders.count == 1 {
                appendIfValid(col.folders[0], title: col.name, depth: 0)
                walk(tree, depth: 1)
            } else if !col.folders.isEmpty {
                walk(tree, depth: 0)
                for folder in col.folders {
                    appendIfValid(folder, title: (folder as NSString).lastPathComponent, depth: 0)
                }
            } else if let item = col.items.first {
                let dirPath = (ChapterID.file(item) as NSString).deletingLastPathComponent
                appendIfValid(dirPath, title: col.name, depth: 0)
            }

            if !targets.isEmpty {
                groups.append(DownloadTargetGroup(id: col.id, name: col.name, targets: targets))
            }
        }
        return groups
    }

    func downloadTarget(for url: URL) -> DownloadTarget {
        let dir = url.standardizedFileURL
        let path = dir.path
        let owner = collections.first { col in
            col.folders.contains { folder in
                let normalized = URL(fileURLWithPath: folder).standardizedFileURL.path
                return path == normalized || path.hasPrefix(normalized + "/")
            }
        }?.id
        return DownloadTarget(folder: dir, collectionID: owner, title: dir.lastPathComponent, depth: 0)
    }

    func presentChooseDownloadFolder(initial: URL? = nil) -> DownloadTarget? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = initial
        panel.prompt = "Select"
        panel.message = "Choose a folder to save downloaded songs into"
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return downloadTarget(for: url)
    }

    /// Destination folder for saving a remote radio track into the currently active folder/collection.
    func currentDownloadTarget(fallbackSeedPath: String? = nil) -> (folder: URL, collectionID: UUID?)? {
        let fm = FileManager.default
        func existingDir(_ path: String) -> URL? {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        switch listSelection {
        case .folder(let id, let folder):
            if let dir = existingDir(folder) { return (dir, id) }
        case .collection(let id):
            if let col = collection(id) {
                if let folder = col.folders.first, let dir = existingDir(folder) {
                    return (dir, id)
                }
                if let item = col.items.first,
                   let dir = existingDir((ChapterID.file(item) as NSString).deletingLastPathComponent) {
                    return (dir, id)
                }
            }
        case .favorites, nil:
            if let seedPath = fallbackSeedPath, !RemoteTrackID.isRemote(seedPath) {
                let seedDir = (ChapterID.file(seedPath) as NSString).deletingLastPathComponent
                if let dir = existingDir(seedDir) {
                    let owner = collections.first { col in
                        col.folders.contains { seedDir == $0 || seedDir.hasPrefix($0 + "/") }
                    }?.id
                    return (dir, owner)
                }
            }
            if let first = collections.first, let folder = first.folders.first, let dir = existingDir(folder) {
                return (dir, first.id)
            }
        }
        return nil
    }

    func addedDate(_ path: String, in item: SidebarItem?) -> Date? {
        if let id = item?.collectionID { return collection(id)?.addedAt[path] }
        return collections.lazy.compactMap { $0.addedAt[path] }.first
    }

    // A chapter is starred on its own, under its ID. Its plays and position
    // are its book's; a position is always into the whole file.
    func isFavorite(_ path: String) -> Bool { favorites.contains(path) }

    /// A book's starred chapters, in order.
    func favoriteChapters(of book: String) -> [String] {
        guard tracks[book]?.isBook == true else { return [] }
        return chapterIDs(book).filter(favorites.contains)
    }

    /// Whether a path is starred, or is a book with starred chapters.
    func hasFavorite(_ path: String) -> Bool { isFavorite(path) || !favoriteChapters(of: path).isEmpty }
    func plays(_ path: String) -> Int { playCounts[ChapterID.file(path)] ?? 0 }
    func position(_ path: String) -> Double? { positions[ChapterID.file(path)] }

    // MARK: Mutations

    func toggleFavorite(_ path: String) {
        guard !RemoteTrackID.isRemote(path) else { return }
        if favorites.contains(path) { favorites.remove(path) } else { favorites.insert(path) }
    }

    func recordPlay(_ path: String) {
        guard !RemoteTrackID.isRemote(path) else { return }
        playCounts[ChapterID.file(path), default: 0] += 1
    }

    func setPosition(_ position: Double?, for path: String) {
        guard !RemoteTrackID.isRemote(path) else { return }
        positions[ChapterID.file(path)] = position
        schedulePlaybackSave()
    }

    /// Asks for folders and turns each into a new collection.
    func presentAddFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders to add as collections"
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await addCollections(from: urls) }
    }

    /// Turns each folder into a new collection, and any loose audio files into
    /// one more, named after their folder. A folder that's already a
    /// collection is just selected.
    func addCollections(from urls: [URL]) async {
        for folder in urls where AudioFiles.isDirectory(folder) {
            if let existing = collections.first(where: { $0.folders.contains(folder.path) }) {
                selection = .collection(existing.id)
                continue
            }
            let items = await AudioFiles.scan([folder])
            await addCollection(named: folder.lastPathComponent, folders: [folder.path], items: items)
        }
        let files = urls.filter { !AudioFiles.isDirectory($0) && AudioFiles.isAudio($0) }
        if let first = files.first {
            let items = await AudioFiles.scan(files)
            await addCollection(named: first.deletingLastPathComponent().lastPathComponent, folders: [], items: items)
        }
    }

    private func addCollection(named name: String, folders: [String], items: [String]) async {
        let now = Date()
        let collection = LibraryCollection(
            name: name,
            folders: folders,
            items: items,
            addedAt: Dictionary(items.map { ($0, now) }, uniquingKeysWith: { first, _ in first })
        )
        collections.append(collection)
        selection = .collection(collection.id)
        await loadMetadata(items)
    }

    /// Adds dropped files and folders to an existing collection.
    func add(_ urls: [URL], to id: UUID) async {
        let items = await AudioFiles.scan(urls)
        guard let index = collections.firstIndex(where: { $0.id == id }) else { return }
        var collection = collections[index]
        for url in urls where AudioFiles.isDirectory(url) && !collection.folders.contains(url.path) {
            collection.folders.append(url.path)
        }
        let existing = Set(collection.items)
        let now = Date()
        for path in items where !existing.contains(path) {
            collection.items.append(path)
            collection.addedAt[path] = now
            collection.excluded.remove(path)
        }
        collections[index] = collection
        await loadMetadata(items)
    }

    func remove(_ paths: Set<String>, from id: UUID) {
        guard let index = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[index].items.removeAll { paths.contains($0) }
        collections[index].excluded.formUnion(paths)
        for path in paths { collections[index].addedAt[path] = nil }
    }

    func rename(_ id: UUID, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let index = collections.firstIndex(where: { $0.id == id }) else { return }
        collections[index].name = name
    }

    func deleteCollection(_ id: UUID) {
        collections.removeAll { $0.id == id }
        if selection?.collectionID == id {
            selection = collections.first.map { .collection($0.id) }
        }
    }

    /// Rebuilds the sidebar's folder trees, and moves the selection up to its
    /// collection if its folder is gone.
    private func updateFolderTrees() {
        let trees = Dictionary(uniqueKeysWithValues: collections.map { ($0.id, $0.folderTree) })
        if trees != folderTrees { folderTrees = trees }
        if case .folder(let id, let folder) = selection, let collection = collection(id),
           collection.items(in: folder).isEmpty {
            selection = .collection(id)
        }
    }

    /// Collects FSEvents for a moment, then rescans only the collections they touch.
    private func foldersChanged(_ changes: [FolderWatcher.Change]) {
        // Ignore noise like .DS_Store or lyric files. Folders count whatever
        // their name: one moved in or out (say "Mr.Children") brings or takes
        // its songs without an event for each.
        let relevant = changes.filter { change in
            change.isFolder || AudioFiles.extensions.contains((change.path as NSString).pathExtension.lowercased())
        }.map(\.path)
        guard !relevant.isEmpty else { return }
        pendingChanges.formUnion(relevant)
        changeTask?.cancel()
        changeTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            let changed = pendingChanges
            pendingChanges.removeAll()
            let affected = collections.filter { collection in
                collection.folders.contains { folder in
                    changed.contains { $0 == folder || $0.hasPrefix(folder + "/") }
                }
            }
            guard !affected.isEmpty else { return }
            await refresh(Set(affected.map(\.id)))
        }
    }

    /// Rescans collections' folders (all of them by default): new files are
    /// appended, files that disappeared from disk are dropped, and edited files
    /// have their metadata re-read.
    func refresh(_ ids: Set<UUID>? = nil) async {
        let targets = collections.filter { ids?.contains($0.id) ?? true }
        let mounted = await AudioFiles.mountedVolumes()
        for collection in targets {
            let scanned = await AudioFiles.scan(collection.folders.map { URL(fileURLWithPath: $0) })
            let alive = await AudioFiles.existing(collection.items)
            guard let index = collections.firstIndex(where: { $0.id == collection.id }) else { continue }
            var updated = collections[index]
            let known = Set(updated.items)
            let found = Set(scanned)
            let now = Date()
            // Songs on a disk that isn't attached stay: they're away, not deleted.
            let gone = Set(updated.items.filter {
                !alive.contains($0) && !found.contains($0) && AudioFiles.isOnMountedVolume($0, mounted)
            })
            if !gone.isEmpty {
                updated.items.removeAll { gone.contains($0) }
                for path in gone { updated.addedAt[path] = nil }
            }
            for path in scanned where !known.contains(path) && !updated.excluded.contains(path) {
                updated.items.append(path)
                updated.addedAt[path] = now
            }
            if updated != collections[index] { collections[index] = updated }
        }
        await loadMetadata(collections.filter { ids?.contains($0.id) ?? true }.flatMap(\.items))
    }

    func revealInFinder(_ paths: [String]) {
        let local = paths.filter { !RemoteTrackID.isRemote($0) }
        guard !local.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(Set(local.map(ChapterID.file)).map { URL(fileURLWithPath: $0) })
    }

    // MARK: Metadata

    func loadMetadata(_ paths: [String]) async {
        let candidates = Array(Set(paths).subtracting(loading))
        // Retry incomplete reads even when the file on disk hasn't changed,
        // but not on every refresh: only once a while has passed.
        let now = Date()
        let known = modified.filter { entry in
            if tracks[entry.key]?.hasLoadedMetadata == true { return true }
            return failedReads[entry.key].map { now.timeIntervalSince($0) < Self.failedReadRetry } ?? false
        }
        let stale = await MetadataReader.stale(candidates, known: known)
        guard !stale.isEmpty else { return }
        loading.formUnion(stale)
        isLoadingMetadata = true
        defer {
            loading.subtract(stale)
            isLoadingMetadata = !loading.isEmpty
            scheduleMetadataSave()
        }

        // Files we'd read before have changed on disk; their artwork may have too.
        ArtworkCache.shared.invalidate(stale.filter { modified[$0] != nil })
        await withTaskGroup(of: CachedTrack.self) { group in
            var pending = stale.makeIterator()
            for _ in 0..<8 {
                guard let path = pending.next() else { break }
                group.addTask { await MetadataReader.read(path: path) }
            }
            // Shown a few times a second rather than every so many files:
            // each update redraws the song list, and costs more the bigger
            // the library already is.
            var batch: [CachedTrack] = []
            let clock = ContinuousClock()
            var lastApplied = clock.now
            for await result in group {
                batch.append(result)
                if let path = pending.next() {
                    group.addTask { await MetadataReader.read(path: path) }
                }
                if clock.now - lastApplied >= .milliseconds(400) {
                    apply(batch)
                    batch.removeAll()
                    lastApplied = clock.now
                }
            }
            apply(batch)
        }
    }

    private func apply(_ batch: [CachedTrack]) {
        guard !batch.isEmpty else { return }
        let now = Date()
        var updated = tracks
        for entry in batch {
            let path = entry.track.path
            updated[path] = entry.track
            modified[path] = entry.modified
            failedReads[path] = entry.track.hasLoadedMetadata ? nil : now
        }
        tracks = updated
    }

    // MARK: Persistence

    // Snapshots are cheap copies; encoding and writing happen off the main thread.

    private var snapshot: LibrarySnapshot {
        LibrarySnapshot(collections: collections, selection: selection, favorites: favorites, playCounts: playCounts)
    }

    private var playback: PlaybackSnapshot {
        PlaybackSnapshot(positions: positions, lastTrackPath: lastTrackPath)
    }

    private func scheduleSave() {
        guard !isRestoring else { return }
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            saveTask = nil
            Storage.save(snapshot, to: Self.libraryFile)
        }
    }

    private func schedulePlaybackSave() {
        guard !isRestoring else { return }
        playbackSaveTask?.cancel()
        playbackSaveTask = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            playbackSaveTask = nil
            Storage.save(playback, to: Self.playbackFile)
        }
    }

    private func scheduleMetadataSave() {
        metadataSaveTask?.cancel()
        metadataSaveTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            metadataSaveTask = nil
            saveMetadata(now: false)
        }
    }

    /// Caches metadata for the files still in a collection; files that were
    /// removed or deleted drop out.
    private func saveMetadata(now: Bool) {
        let tracks = tracks, modified = modified, collections = collections
        let make: @Sendable () -> [String: CachedTrack] = {
            let kept = Set(collections.flatMap(\.items).map(ChapterID.file))
            var cache: [String: CachedTrack] = [:]
            for (path, track) in tracks where kept.contains(path) {
                if let date = modified[path] { cache[path] = CachedTrack(track: track, modified: date) }
            }
            return cache
        }
        if now { Storage.saveNow(make(), to: Self.metadataFile) } else { Storage.save(to: Self.metadataFile, make) }
    }

    /// Writes whatever is waiting, before returning; used when the app is about to quit.
    func saveNow() {
        if saveTask != nil {
            saveTask?.cancel()
            saveTask = nil
            Storage.saveNow(snapshot, to: Self.libraryFile)
        }
        playbackSaveTask?.cancel()
        playbackSaveTask = nil
        Storage.saveNow(playback, to: Self.playbackFile)
        if metadataSaveTask != nil {
            metadataSaveTask?.cancel()
            metadataSaveTask = nil
            saveMetadata(now: true)
        }
    }
}

/// Runs `body` once the main run loop has drawn the frame in progress: it
/// goes idle (after Core Animation's commit), then wakes for `body`.
func afterFrame(_ body: @escaping @MainActor () -> Void) {
    let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
        DispatchQueue.main.async { body() }
    }
    CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
}
