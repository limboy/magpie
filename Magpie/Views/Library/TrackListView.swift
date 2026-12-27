import SwiftUI

nonisolated struct TrackRow: Identifiable, Hashable {
    enum Kind { case song, book, chapter }

    let track: Track
    var kind: Kind = .song
    let plays: Int
    let isFavorite: Bool
    let added: Date
    let order: Int

    var id: String { track.path }
    var title: String { track.title }
    var artist: String { track.artist }
    var album: String { track.album }
    var duration: TimeInterval { track.duration }
}

struct TrackListView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerEngine.self) private var player
    @Environment(ResolverPluginManager.self) private var sources
    @Environment(RadioCoordinator.self) private var radio
    @Environment(AppState.self) private var ui

    @State private var selection = Set<String>()
    @State private var cache = RowCache()
    @State private var onlineSearch = OnlineSearchStore()

    /// Everything the rows are built from. Clicking a row or the player
    /// moving on redraws the list, but needn't rebuild and re-sort them.
    private struct RowKey: Equatable {
        let revision: Int
        let item: SidebarItem?
        let openBook: String?
        let query: String
        let scope: SearchScope
        let sortKey: SortKey
        let sortAscending: Bool
        let onlyFavorites: Bool
    }

    private final class RowCache {
        var key: RowKey?
        var rows: [TrackRow] = []
        var queueKey: RowKey?
        var queueIDs: [String] = []
    }

    private static func comparator(_ key: SortKey, ascending: Bool) -> KeyPathComparator<TrackRow> {
        let order: SortOrder = ascending ? .forward : .reverse
        return switch key {
        case .order: KeyPathComparator(\.order, order: order)
        case .title: KeyPathComparator(\.title, order: order)
        case .artist: KeyPathComparator(\.artist, order: order)
        case .album: KeyPathComparator(\.album, order: order)
        case .duration: KeyPathComparator(\.duration, order: order)
        case .plays: KeyPathComparator(\.plays, order: order)
        case .added: KeyPathComparator(\.added, order: order)
        }
    }

    private var rows: [TrackRow] {
        let key = RowKey(
            revision: library.revision, item: library.listSelection, openBook: ui.openBook,
            query: trimmedQuery, scope: ui.searchScope,
            sortKey: ui.sortKey, sortAscending: ui.sortAscending, onlyFavorites: ui.onlyFavorites
        )
        if cache.key == key { return cache.rows }
        let rows = buildRows(key)
        cache.key = key
        cache.rows = rows
        return rows
    }

    private func buildRows(_ key: RowKey) -> [TrackRow] {
        let item = key.item
        let query = key.query
        if let book = key.openBook {
            // Every chapter shares the book's artist and album, so "All"
            // looks only at chapter titles.
            let scope = key.scope == .all ? .title : key.scope
            let rows = library.chapterIDs(book).enumerated().compactMap { index, id -> TrackRow? in
                if key.onlyFavorites && !library.isFavorite(id) { return nil }
                let chapter = library.track(for: id)
                if !query.isEmpty, !scope.matches(chapter, query) { return nil }
                return TrackRow(
                    track: chapter, kind: .chapter, plays: 0, isFavorite: library.isFavorite(id),
                    added: .distantPast, order: index
                )
            }
            return rows.sorted(using: Self.comparator(key.sortKey, ascending: key.sortAscending))
        }
        let rows = library.paths(for: item).enumerated().compactMap { index, path -> TrackRow? in
            if key.onlyFavorites && !library.hasFavorite(path) { return nil }
            let track = library.track(for: path)
            if !query.isEmpty, !key.scope.matches(track, query) { return nil }
            let kind: TrackRow.Kind = track.isBook ? .book : ChapterID.parse(path) != nil ? .chapter : .song
            return TrackRow(
                track: track, kind: kind, plays: library.plays(path), isFavorite: library.isFavorite(path),
                added: library.addedDate(path, in: item) ?? .distantPast, order: index
            )
        }
        return rows.sorted(using: Self.comparator(key.sortKey, ascending: key.sortAscending))
    }

    /// The ids a play from this list queues: the list without the search.
    /// Searching only narrows what the list shows, so clearing it shouldn't
    /// leave the queue stuck on the results it found.
    private func queueIDs(fallback ids: [String]) -> [String] {
        guard !ui.searchText.trimmingCharacters(in: .whitespaces).isEmpty else { return ids }
        let key = RowKey(
            revision: library.revision, item: library.listSelection, openBook: ui.openBook,
            query: "", scope: .all, sortKey: ui.sortKey, sortAscending: ui.sortAscending,
            onlyFavorites: ui.onlyFavorites
        )
        if cache.queueKey == key { return cache.queueIDs }
        let ids = buildRows(key).map(\.id)
        cache.queueKey = key
        cache.queueIDs = ids
        return ids
    }

    private var trimmedQuery: String {
        ui.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var showingOnlineSearch: Bool {
        ui.openBook == nil && !trimmedQuery.isEmpty
            && onlineSearch.phase != .idle
            && onlineSearch.searchedQuery == trimmedQuery
    }

    var body: some View {
        let rows = self.rows
        VStack(spacing: 0) {
            if library.collections.isEmpty {
                emptyLibrary
            } else if showingOnlineSearch {
                OnlineSearchView(
                    search: onlineSearch,
                    query: trimmedQuery,
                    scope: ui.searchScope,
                    localMatchCount: rows.count,
                    onShowLibrary: { onlineSearch.reset() }
                )
            } else if rows.isEmpty {
                emptyList
                    .frame(maxHeight: .infinity)
            } else {
                table(rows)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(.background)
        .overlay(alignment: .bottom) {
            if !library.collections.isEmpty {
                NowPlayingLCD()
                    .padding(.horizontal, 20)
                    .padding(.bottom, Self.playerMargin)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            if let id = library.listSelection?.collectionID {
                Task { await library.add(urls, to: id) }
            } else {
                Task { await library.addCollections(from: urls) }
            }
            return true
        }
        .onChange(of: library.listSelection) {
            selection.removeAll()
            ui.openBook = nil
        }
        .onChange(of: ui.searchText) {
            if onlineSearch.phase != .idle, trimmedQuery != onlineSearch.searchedQuery {
                onlineSearch.reset()
            }
        }
        .onChange(of: ui.searchSubmitRequest) {
            if ui.openBook == nil, !trimmedQuery.isEmpty, (rows.isEmpty || showingOnlineSearch) {
                onlineSearch.search(query: trimmedQuery, artistOnly: ui.searchScope == .artist, sources: sources)
            }
        }
        // Next, Previous and the queue moving on take the selection along.
        .onChange(of: player.currentPath) { _, current in
            if let current, rows.contains(where: { $0.id == current }) { selection = [current] }
        }
        .onChange(of: ui.openBook) { old, new in
            if new != nil { onlineSearch.reset() }
            // Back out with the book still selected.
            selection = old.map { [$0] } ?? []
        }
        // Shown under the collection name in the toolbar.
        .onChange(of: toolbarSummary(rows), initial: true) { ui.listSummary = $1 }
    }

    // MARK: Summary

    /// The floating player's height plus the gap below it; the list scrolls
    /// its last rows clear of it.
    private static let playerMargin: CGFloat = 16
    static let playerClearance: CGFloat = 54 + playerMargin + 12

    private func toolbarSummary(_ rows: [TrackRow]) -> String {
        guard showingOnlineSearch else { return summary(rows) }
        switch onlineSearch.phase {
        case .searching:
            return "Searching \(onlineSearch.selectedSource(from: sources).name)…"
        case .results(let tracks):
            return "\(tracks.count) online \(tracks.count == 1 ? "result" : "results")"
        case .empty:
            return "No online results"
        case .failed:
            return "Online search failed"
        case .idle:
            return summary(rows)
        }
    }

    private func summary(_ rows: [TrackRow]) -> String {
        let noun = ui.openBook == nil ? "song" : "chapter"
        func songs(_ count: Int) -> String { "\(count) \(noun)\(count == 1 ? "" : "s")" }
        let selected = rows.filter { selection.contains($0.id) }
        if selected.count > 1 {
            let time = formatDuration(selected.reduce(0) { $0 + $1.duration })
            return "\(selected.count) of \(songs(rows.count)) selected, \(time)"
        }
        return "\(songs(rows.count)), \(formatDuration(rows.reduce(0) { $0 + $1.duration }))"
    }

    // MARK: Table

    private func table(_ rows: [TrackRow]) -> some View {
        let ids = rows.map(\.id)
        return TrackTable(
            rows: rows,
            bottomInset: Self.playerClearance,
            currentPath: player.currentPath,
            isPlaying: player.isPlaying,
            selection: $selection,
            sortKey: ui.sortKey,
            sortAscending: ui.sortAscending,
            onSort: { key, ascending in
                ui.sortKey = key
                ui.sortAscending = ascending
            },
            onPlay: { open($0, ids: ids) },
            onToggleFavorite: { library.toggleFavorite($0) },
            menu: { menuEntries($0, ids: ids) }
        )
    }

    /// Double-click or Return: a book opens like a folder; anything else plays,
    /// with the list's other songs (not its books) as the queue.
    private func open(_ id: String, ids: [String]) {
        // A starred chapter in Favorites plays rather than opening its book.
        if ui.openBook == nil, ChapterID.parse(id) == nil, library.book(id) != nil {
            ui.openBook = id
        } else {
            player.play(id, in: queueIDs(fallback: ids))
        }
    }

    private func menuEntries(_ selected: Set<String>, ids: [String]) -> [TrackMenuEntry] {
        guard let first = ids.first(where: selected.contains) else { return [] }
        let allFavorite = selected.allSatisfy(library.isFavorite)
        // Books are folders: they open, and never go in the queue themselves.
        let ordered = library.playable(ids.filter(selected.contains))
        let inBook = ui.openBook != nil
        var entries: [TrackMenuEntry] = []
        if !inBook, selected.count == 1, ChapterID.parse(first) == nil, library.book(first) != nil {
            entries += [.item("Open") { ui.openBook = first }, .separator]
        }
        if let firstSong = ordered.first {
            entries += [
                .item("Play") { player.play(firstSong, in: queueIDs(fallback: ids)) },
                .item("Play Next") { player.playNext(ordered) },
                .item("Add to Queue") { player.addToQueue(ordered) },
            ]
            let radioSeeds = ordered.filter { ChapterID.parse($0) == nil }
            if !inBook, !radioSeeds.isEmpty {
                let title = radioSeeds.count == 1 ? "Start Radio" : "Start Radio from \(radioSeeds.count) Songs"
                entries += [
                    .item(title) { radio.start(from: radioSeeds.map(library.track(for:))) },
                ]
            }
            entries += [.separator]
        }
        entries += [.item(allFavorite ? "Unfavorite" : "Favorite") {
            for id in selected where library.isFavorite(id) == allFavorite { library.toggleFavorite(id) }
        }]
        if selected.count == 1 {
            entries += [.item("Get Info") { ui.infoPath = first }]
        }
        entries += [.item("Show in Finder") { library.revealInFinder(Array(selected)) }]
        if !inBook, let collectionID = library.listSelection?.collectionID {
            entries += [.separator, .item("Remove from Collection") { library.remove(selected, from: collectionID) }]
        }
        return entries
    }

    // MARK: Empty states

    private var emptyLibrary: some View {
        ContentUnavailableView {
            Label("No Music Yet", systemImage: "music.note.list")
        } description: {
            Text("Add a folder of audio files, or drop one here.")
        } actions: {
            Button("Add Folder…") { library.presentAddFolder() }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
        }
    }

    @ViewBuilder
    private var emptyList: some View {
        if !trimmedQuery.isEmpty {
            if ui.openBook != nil {
                ContentUnavailableView.search(text: ui.searchText)
            } else {
                let sourceName = onlineSearch.selectedSource(from: sources).name
                ContentUnavailableView {
                    Label("No Results for \"\(trimmedQuery)\"", systemImage: "magnifyingglass")
                } description: {
                    if ui.onlyFavorites {
                        Text("No matching favorites. Show all songs, or search \(sourceName) to download.")
                    } else {
                        Text("Not in \(library.title(for: library.listSelection)). Search \(sourceName) to preview and download.")
                    }
                } actions: {
                    HStack(spacing: 10) {
                        if ui.onlyFavorites {
                            Button("Show All Songs") { ui.onlyFavorites = false }
                                .controlSize(.large)
                        }
                        Button {
                            onlineSearch.search(query: trimmedQuery, artistOnly: ui.searchScope == .artist, sources: sources)
                        } label: {
                            Label("Search Online", systemImage: "globe")
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                    }
                }
                .padding(.bottom, Self.playerClearance)
            }
        } else if ui.onlyFavorites {
            ContentUnavailableView {
                Label("No Favorites Here", systemImage: "star")
            } description: {
                Text("Star songs in this collection, or show all songs.")
            } actions: {
                Button("Show All Songs") { ui.onlyFavorites = false }
            }
        } else if library.listSelection == .favorites {
            ContentUnavailableView(
                "No Favorites", systemImage: "star",
                description: Text("Star songs to collect them here.")
            )
        } else {
            ContentUnavailableView(
                "Empty Collection", systemImage: "folder",
                description: Text("Drop audio files or folders here to add them.")
            )
        }
    }
}
