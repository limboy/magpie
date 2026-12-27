import AppKit
import Foundation
import Observation

/// Manages Radio music sources, presenting a clean single-source selection model to
/// the UI. YouTube Music and the previews are built in; the rest are `JSPluginRuntime`
/// resolvers, bundled inside the app or added by the user in Application Support.
@Observable
final class ResolverPluginManager {
    private(set) var plugins: [InstalledPlugin] = []
    private(set) var availableSources: [MusicSource] = []

    var selectedSourceID: String {
        didSet {
            guard selectedSourceID != oldValue else { return }
            UserDefaults.standard.set(selectedSourceID, forKey: Self.selectedSourceKey)
            syncActiveResolver()
            rebuildSources()
        }
    }

    var preferLocalLibrary: Bool {
        didSet {
            guard preferLocalLibrary != oldValue else { return }
            UserDefaults.standard.set(preferLocalLibrary, forKey: Self.preferLocalKey)
        }
    }

    var allowPreviewFallback: Bool {
        didSet {
            guard allowPreviewFallback != oldValue else { return }
            UserDefaults.standard.set(allowPreviewFallback, forKey: Self.previewFallbackKey)
        }
    }

    var selectedSource: MusicSource {
        availableSources.first(where: { $0.id == selectedSourceID })
            ?? availableSources.first
            ?? Self.previewSource
    }

    let pluginsDirectory: URL
    let bundledDirectory: URL?
    private let registry: ResolverRegistry
    private let stateFile = "resolver-plugins.json"

    private static let selectedSourceKey = "radioMusicSource"
    private static let preferLocalKey = "radioPreferLocalLibrary"
    private static let previewFallbackKey = "radioAllowPreviewFallback"
    private static let builtInOrder = [YouTubeMusicResolver.resolverID, "netease", ITunesPreviewResolver.resolverID]

    private static let previewSource = MusicSource(
        id: ITunesPreviewResolver.resolverID,
        name: "Apple Music Preview",
        subtitle: "30-second previews · Works out of the box",
        symbol: "sparkles",
        isPreviewOnly: true,
        settings: [],
        missingDependency: nil,
        loadError: nil
    )

    private static let youTubeSource = MusicSource(
        id: YouTubeMusicResolver.resolverID,
        name: "YouTube Music",
        subtitle: "Full tracks from YouTube Music",
        symbol: "play.rectangle.fill",
        isPreviewOnly: false,
        settings: YouTubeMusicResolver.settings,
        missingDependency: nil,
        loadError: nil
    )

    /// A user's own source takes the built-in one's place by using its ID.
    private var usesBuiltInYouTube: Bool {
        !plugins.contains { $0.id == YouTubeMusicResolver.resolverID }
    }

    @ObservationIgnored private var savedStates: [String: PluginStateRecord] = [:]
    @ObservationIgnored private var activeResolvers: [String: any TrackResolver] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var registrySyncTask: Task<Void, Never>?

    init(
        registry: ResolverRegistry,
        directory: URL? = nil,
        bundledDirectory: URL? = Bundle.main.resourceURL?.appendingPathComponent("Sources", isDirectory: true)
    ) {
        self.registry = registry
        self.pluginsDirectory = directory ?? Storage.directory.appendingPathComponent("resolvers", isDirectory: true)
        self.bundledDirectory = bundledDirectory
        let defaults = UserDefaults.standard
        self.selectedSourceID = defaults.string(forKey: Self.selectedSourceKey) ?? ITunesPreviewResolver.resolverID
        self.preferLocalLibrary = defaults.object(forKey: Self.preferLocalKey) as? Bool ?? true
        self.allowPreviewFallback = defaults.object(forKey: Self.previewFallbackKey) as? Bool ?? false
        try? FileManager.default.createDirectory(at: pluginsDirectory, withIntermediateDirectories: true)
        savedStates = Storage.read([String: PluginStateRecord].self, from: stateFile) ?? [:]
        reload()
    }

    func reload() {
        let oldResolvers = activeResolvers
        activeResolvers.removeAll()
        for (_, resolver) in oldResolvers {
            (resolver as? JSPluginResolver)?.invalidate()
        }
        let idsToRemove = Array(oldResolvers.keys)
        enqueueRegistryOp { registry in
            for id in idsToRemove {
                await registry.unregister(id)
            }
        }

        var discoveredByID: [String: InstalledPlugin] = [:]
        var bundledIDs: Set<String> = [YouTubeMusicResolver.resolverID]

        // 1. Load built-in sources bundled with the app.
        if let bundledDirectory {
            for plugin in scanDirectory(bundledDirectory, isBundled: true, bundledIDs: []) {
                bundledIDs.insert(plugin.id)
                discoveredByID[plugin.id] = plugin
            }
        }

        // 2. Load any external user resolvers (silent extensibility; overrides bundled IDs if present,
        //    but never inherits bundled command-execution permissions even from stale state files).
        for plugin in scanDirectory(pluginsDirectory, isBundled: false, bundledIDs: bundledIDs) {
            discoveredByID[plugin.id] = plugin
        }

        plugins = discoveredByID.values.sorted { lhs, rhs in
            Self.sortRank(lhs.id) < Self.sortRank(rhs.id)
                || (Self.sortRank(lhs.id) == Self.sortRank(rhs.id)
                    && lhs.manifest.name.localizedStandardCompare(rhs.manifest.name) == .orderedAscending)
        }

        // Ensure selectedSourceID refers to an existing source.
        let validIDs = Set(plugins.map(\.id) + [YouTubeMusicResolver.resolverID, ITunesPreviewResolver.resolverID])
        if !validIDs.contains(selectedSourceID) {
            selectedSourceID = ITunesPreviewResolver.resolverID
        }

        syncActiveResolver()
        rebuildSources()
    }

    // MARK: Source Selection & Settings

    func selectSource(_ id: String) {
        guard availableSources.contains(where: { $0.id == id }) else { return }
        selectedSourceID = id
    }

    func settingValue(_ key: String, for sourceID: String) -> String {
        plugins.first(where: { $0.id == sourceID })?.state.settings[key]
            ?? savedStates[sourceID]?.settings[key]
            ?? ""
    }

    func setSetting(_ key: String, value: String, for sourceID: String) {
        if let index = plugins.firstIndex(where: { $0.id == sourceID }) {
            plugins[index].state.settings[key] = value
            (activeResolvers[sourceID] as? JSPluginResolver)?.updateState(plugins[index].state)
        }
        var record = savedStates[sourceID] ?? PluginStateRecord()
        record.settings[key] = value
        savedStates[sourceID] = record
        if sourceID == YouTubeMusicResolver.resolverID, activeResolvers[sourceID] is YouTubeMusicResolver {
            activateYouTube()
        }
        scheduleSave()
    }

    /// Ensures any pending resolver registration/unregistration has settled in `ResolverRegistry`.
    func waitForActiveSourceReady() async {
        await registrySyncTask?.value
    }

    /// Sources capable of full-track downloads (everything except preview-only sources).
    var downloadableSources: [MusicSource] {
        availableSources.filter { !$0.isPreviewOnly }
    }

    /// Activates `sourceID` in memory and queues its registration in `ResolverRegistry`
    /// without changing `selectedSourceID` or deactivating other active sources.
    @discardableResult
    func activateSourceIfNeeded(_ sourceID: String) -> (any TrackResolver)? {
        if sourceID == ITunesPreviewResolver.resolverID {
            return registry.previewResolver
        }
        if let active = activeResolvers[sourceID] {
            return active
        }
        if sourceID == YouTubeMusicResolver.resolverID, usesBuiltInYouTube {
            activateYouTube()
            return activeResolvers[sourceID]
        }
        guard let index = plugins.firstIndex(where: { $0.id == sourceID }) else {
            return nil
        }
        activate(&plugins[index])
        rebuildSources()
        return activeResolvers[sourceID]
    }

    /// Ensures `sourceID` is activated and registered in `ResolverRegistry`, returning its resolver.
    func resolver(for sourceID: String) async throws -> any TrackResolver {
        if let source = availableSources.first(where: { $0.id == sourceID }),
           let missing = source.missingDependency {
            throw ResolverError.streamUnavailable(missing)
        }
        guard let resolver = activateSourceIfNeeded(sourceID) else {
            if let error = availableSources.first(where: { $0.id == sourceID })?.loadError {
                throw ResolverError.streamUnavailable(error)
            }
            throw ResolverError.unknownResolver(sourceID)
        }
        await waitForActiveSourceReady()
        return resolver
    }

    /// Verifies that the currently selected music source can search and resolve a stream.
    func verifySelectedSource() async -> (ok: Bool, message: String) {
        await waitForActiveSourceReady()
        let id = selectedSourceID
        if id == ITunesPreviewResolver.resolverID {
            do {
                let matches = try await registry.previewResolver.search(TrackCandidate(title: "Yellow", artist: "Coldplay"))
                guard let first = matches.first else {
                    return (false, "Preview service returned no results.")
                }
                _ = try await registry.previewResolver.resolveStream(externalID: first.externalID)
                return (true, "Ready")
            } catch {
                return (false, error.localizedDescription)
            }
        }

        if let missing = selectedSource.missingDependency {
            return (false, missing)
        }
        guard let resolver = activeResolvers[id] else {
            if let err = selectedSource.loadError { return (false, err) }
            return (false, "Source is not ready.")
        }
        do {
            let candidate = id == "netease"
                ? TrackCandidate(title: "晴天", artist: "周杰伦")
                : TrackCandidate(title: "Yellow", artist: "Coldplay")
            let matches = try await resolver.search(candidate)
            guard let first = matches.first else {
                return (false, "Connected, but no matching song was found.")
            }
            _ = try await resolver.resolveStream(externalID: first.externalID)
            return (true, "Ready")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    // MARK: Internals

    private func scanDirectory(_ directory: URL, isBundled: Bool, bundledIDs: Set<String>) -> [InstalledPlugin] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var result: [InstalledPlugin] = []
        for dir in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let isDir = (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDir else { continue }
            guard let manifest = try? Self.loadManifest(in: dir) else { continue }
            let id = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, id != ITunesPreviewResolver.resolverID else { continue }

            // Bundled first-party sources auto-allow their declared commands in-memory only
            // (never persisted into `savedStates`), and an external plugin reusing a bundled
            // ID can never inherit command execution permission even from stale state files.
            var persisted = savedStates[id] ?? PluginStateRecord(enabled: true, allowProcess: false)
            if isBundled || bundledIDs.contains(id) {
                persisted.allowProcess = false
            }
            savedStates[id] = persisted
            var effectiveState = persisted
            if isBundled {
                effectiveState.allowProcess = true
            }
            result.append(InstalledPlugin(
                manifest: manifest,
                directoryURL: dir,
                isBundled: isBundled,
                state: effectiveState,
                loadError: nil
            ))
        }
        return result
    }

    /// Activates only the currently selected JS resolver so switching sources is immediate
    /// and unused JS VMs are not kept resident.
    private func syncActiveResolver() {
        let targetID = selectedSourceID
        for id in Array(activeResolvers.keys) where id != targetID {
            deactivate(id)
        }
        if targetID == YouTubeMusicResolver.resolverID, usesBuiltInYouTube {
            if activeResolvers[targetID] == nil { activateYouTube() }
            return
        }
        guard targetID != ITunesPreviewResolver.resolverID,
              let index = plugins.firstIndex(where: { $0.id == targetID }) else {
            return
        }
        if activeResolvers[targetID] == nil {
            activate(&plugins[index])
        }
    }

    private func rebuildSources() {
        var sources: [MusicSource] = [Self.previewSource]
        if usesBuiltInYouTube { sources.append(Self.youTubeSource) }
        for plugin in plugins {
            sources.append(MusicSource(
                id: plugin.id,
                name: plugin.manifest.name,
                subtitle: plugin.manifest.description ?? "",
                symbol: Self.symbol(for: plugin.id),
                isPreviewOnly: false,
                settings: plugin.manifest.settings,
                missingDependency: Self.missingDependency(for: plugin.manifest),
                loadError: plugin.loadError
            ))
        }
        availableSources = sources.sorted { lhs, rhs in
            let l = Self.sortRank(lhs.id)
            let r = Self.sortRank(rhs.id)
            if l != r { return l < r }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private func activateYouTube() {
        let id = YouTubeMusicResolver.resolverID
        let resolver = YouTubeMusicResolver(cookiesFromBrowser: settingValue("cookiesFromBrowser", for: id))
        activeResolvers[id] = resolver
        enqueueRegistryOp { registry in
            await registry.register(resolver)
        }
    }

    private func activate(_ plugin: inout InstalledPlugin) {
        deactivate(plugin.id)
        let pluginID = plugin.id
        do {
            let runtime = try JSPluginRuntime(
                manifest: plugin.manifest,
                directoryURL: plugin.directoryURL,
                initialState: plugin.state,
                onStorageChange: { [weak self] updatedStorage in
                    Task { @MainActor in
                        self?.persistStorage(updatedStorage, for: pluginID)
                    }
                }
            )
            let resolver = JSPluginResolver(runtime: runtime)
            activeResolvers[pluginID] = resolver
            plugin.loadError = nil
            enqueueRegistryOp { registry in
                await registry.register(resolver)
            }
        } catch {
            plugin.loadError = error.localizedDescription
        }
    }

    private func deactivate(_ id: String) {
        (activeResolvers.removeValue(forKey: id) as? JSPluginResolver)?.invalidate()
        enqueueRegistryOp { registry in
            await registry.unregister(id)
        }
    }

    private func enqueueRegistryOp(_ op: @escaping @Sendable (ResolverRegistry) async -> Void) {
        let previous = registrySyncTask
        let registry = self.registry
        registrySyncTask = Task {
            await previous?.value
            await op(registry)
        }
    }

    private func persistStorage(_ storage: [String: String], for id: String) {
        if let index = plugins.firstIndex(where: { $0.id == id }) {
            plugins[index].state.storage = storage
        }
        var record = savedStates[id] ?? PluginStateRecord()
        record.storage = storage
        savedStates[id] = record
        scheduleSave()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        let snapshot = savedStates
        let file = stateFile
        saveTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            Storage.save(snapshot, to: file)
        }
    }

    private static func sortRank(_ id: String) -> Int {
        builtInOrder.firstIndex(of: id) ?? builtInOrder.count
    }

    private static func symbol(for id: String) -> String {
        switch id {
        case YouTubeMusicResolver.resolverID: "play.rectangle.fill"
        case "netease": "music.note"
        default: "waveform"
        }
    }

    private static func missingDependency(for manifest: PluginManifest) -> String? {
        for cmd in manifest.permissions.process where !cmd.contains("*") && !manifest.optionalCommands.contains(cmd) {
            if !JSPluginRuntime.isCommandAvailable(cmd) {
                return "Requires \(cmd) to be installed"
            }
        }
        return nil
    }

    static func loadManifest(in directory: URL) throws -> PluginManifest {
        let candidates = ["plugin.json", "manifest.json"]
        for name in candidates {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                return try JSONDecoder().decode(PluginManifest.self, from: data)
            }
        }
        throw PluginHostError.invalidManifest("Missing plugin.json")
    }
}
