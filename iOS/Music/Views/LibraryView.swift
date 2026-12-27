import SwiftUI

struct LibraryView: View {
    @Environment(Library.self) private var library
    @Environment(Connectivity.self) private var connectivity
    @AppStorage("selectedSection") private var selection = ""
    @State private var page: String?
    @State private var query = ""
    @State private var searching = false
    @State private var showDownloads = false
    @State private var showFolders = false
    @State private var onlineSearch = OnlineSearch()
    @State private var saveTargetID = ""
    @FocusState private var searchFocused: Bool

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var activeSaveTarget: Library.SaveTarget? {
        library.saveTarget(preferredSectionID: saveTargetID.isEmpty ? selection : saveTargetID)
    }

    private var showingOnlineSearch: Bool {
        !trimmedQuery.isEmpty && onlineSearch.phase != .idle && onlineSearch.query == trimmedQuery
    }

    /// What matches the search in any folder, or nil when not searching.
    private var results: LibrarySection? {
        let q = trimmedQuery
        guard !q.isEmpty else { return nil }
        let groups = library.sections.compactMap { section -> LibrarySection.Group? in
            let found = section.tracks.filter {
                $0.title.localizedCaseInsensitiveContains(q) ||
                $0.artist.localizedCaseInsensitiveContains(q) ||
                $0.album.localizedCaseInsensitiveContains(q)
            }
            return found.isEmpty ? nil : .init(heading: section.title, tracks: found)
        }
        return LibrarySection(id: "search", title: "", groups: groups)
    }

    private func startOnlineSearch() {
        guard connectivity.isOnline, !trimmedQuery.isEmpty else { return }
        searchFocused = false
        onlineSearch.search(trimmedQuery, folder: activeSaveTarget?.folder)
    }

    var body: some View {
        let sections = library.sections
        VStack(spacing: 0) {
            if library.roots.isEmpty {
                WelcomeView()
            } else {
                let results = self.results
                header(showsPicker: results == nil && sections.count > 1)
                    .padding(.bottom, 14)
                if showingOnlineSearch {
                    OnlineSearchPage(
                        search: onlineSearch,
                        query: trimmedQuery,
                        localMatchCount: results?.tracks.count ?? 0,
                        target: activeSaveTarget,
                        targets: library.saveTargets,
                        onSelectTarget: { target in
                            saveTargetID = target.id
                            onlineSearch.updateFolder(target.folder)
                        },
                        onRetry: { startOnlineSearch() },
                        onShowLibrary: { onlineSearch.reset() }
                    )
                    .ignoresSafeArea(edges: .bottom)
                } else if let results {
                    SectionPage(
                        section: results,
                        query: trimmedQuery,
                        onSearchOnline: connectivity.isOnline ? { startOnlineSearch() } : nil
                    )
                    .ignoresSafeArea(edges: .bottom)
                } else if sections.isEmpty {
                    SectionPage(section: LibrarySection(id: "", title: "", groups: []))
                } else {
                    pages(sections)
                }
            }
        }
        .onChange(of: query) {
            if onlineSearch.phase != .idle, trimmedQuery != onlineSearch.query {
                onlineSearch.reset()
            }
        }
        .onChange(of: page) { _, new in
            guard let new, new != selection else { return }
            withAnimation(.spring(duration: 0.45, bounce: 0.18)) { selection = new }
        }
        .onChange(of: selection) { _, new in
            if saveTargetID.isEmpty { onlineSearch.updateFolder(activeSaveTarget?.folder) }
            guard page != new else { return }
            withAnimation(.smooth(duration: 0.35)) { page = new }
        }
        .onChange(of: sections.map(\.id), initial: true) { _, ids in
            // The folder on screen may be gone.
            if !ids.contains(selection), let first = ids.first { selection = first }
            page = selection
        }
        .background(Color.page.ignoresSafeArea())
        .sheet(isPresented: $showDownloads) {
            DownloadsSheet()
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showFolders) {
            FoldersSheet()
                .presentationDetents([.medium, .large])
        }
    }

    private func pages(_ sections: [LibrarySection]) -> some View {
        // Horizontal paging scroll view rather than a page-style TabView: UIPageViewController
        // can leave a page's vertical offset stuck, pushing the list under the picker.
        ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(sections) { section in
                    SectionPage(section: section)
                        .containerRelativeFrame([.horizontal, .vertical])
                        .id(section.id)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $page)
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .clipped()   // keep the list from drawing over the picker
        .ignoresSafeArea(edges: .bottom)   // let rows scroll under the glass mini player
    }

    // MARK: Header

    private func header(showsPicker: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                HStack {
                    Text("Library")
                        .font(.system(size: 34, weight: .bold))
                    Spacer()
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            GlassIconButton(systemName: searching ? "xmark" : "magnifyingglass",
                                            label: searching ? "Close search" : "Search library") {
                                withAnimation(.spring(duration: 0.4, bounce: 0.15)) {
                                    searching.toggle()
                                    if !searching {
                                        query = ""
                                        onlineSearch.reset()
                                    }
                                }
                                searchFocused = searching
                            }
                            GlassIconButton(systemName: "arrow.down.circle", label: "Downloads") {
                                showDownloads = true
                            }
                            GlassIconButton(systemName: "folder", label: "Music folders") {
                                showFolders = true
                            }
                        }
                    }
                }
                .frame(height: 52)

                LibraryStatus()
                    .padding(.top, 4)

                if searching {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search all folders", text: $query)
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .onSubmit {
                                if results?.tracks.isEmpty == true || showingOnlineSearch {
                                    startOnlineSearch()
                                }
                            }
                        if !query.isEmpty {
                            Button {
                                query = ""
                                onlineSearch.reset()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 14)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 20)

            if showsPicker {
                SectionPicker(sections: library.sections, selection: $selection)
                    .padding(.top, 16)
            }
        }
    }
}

// MARK: - Status

private struct LibraryStatus: View {
    @Environment(Library.self) private var library
    @Environment(Downloads.self) private var downloads
    @Environment(Connectivity.self) private var connectivity

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 7) {
                    Circle().fill(dotColor).frame(width: 7, height: 7)
                    Text(label)
                        .monospacedDigit()
                        .lineLimit(1)
                        .contentTransition(.numericText())
                }
                .font(.footnote)
                .foregroundStyle(Color.subdued)

                if let (done, total) = library.reading {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                        .progressViewStyle(.linear)
                        .tint(.primary)
                        .scaleEffect(y: 0.6)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.3), value: library.reading?.done)
        }
    }

    private var isWorking: Bool { library.isRefreshing || library.reading != nil }

    private var dotColor: Color {
        if !connectivity.isOnline { return Color(white: 0.5) }
        if !library.unavailable.isEmpty { return .red }
        return isWorking ? .yellow : .green
    }

    private var label: String {
        if !connectivity.isOnline {
            return "Offline · \(library.tracks.count(where: downloads.isDownloaded)) downloaded tracks available"
        }
        if let root = library.roots.first(where: { library.unavailable.contains($0.id) }) {
            return "Can’t open “\(root.name)”"
        }
        if let (done, total) = library.reading { return "Reading songs · \(done) of \(total)" }
        if library.isRefreshing { return "Looking for changes…" }
        guard let date = library.lastRefreshed else { return "\(library.tracks.count) tracks" }
        let ago = date.timeIntervalSinceNow > -60 ? "just now" : date.formatted(.relative(presentation: .named))
        return "\(library.tracks.count) tracks · Updated \(ago)"
    }
}

// MARK: - Section picker

/// Shares the width between a few folders and scrolls sideways for many.
private struct SectionPicker: View {
    let sections: [LibrarySection]
    @Binding var selection: String
    @Namespace private var ns

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabs(fill: true)
                .padding(3)
                .background(Capsule().fill(.fill.tertiary))
                .padding(.horizontal, 20)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    tabs(fill: false)
                        .padding(3)
                        .background(Capsule().fill(.fill.tertiary))
                        .padding(.horizontal, 20)
                }
                .scrollIndicators(.hidden)
                .onChange(of: selection, initial: true) { _, id in
                    withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo(id, anchor: .center) }
                }
            }
        }
    }

    private func tabs(fill: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(sections) { section in
                let isSelected = selection == section.id
                Button {
                    withAnimation(.spring(duration: 0.45, bounce: 0.18)) { selection = section.id }
                } label: {
                    HStack(spacing: 6) {
                        Text(section.title).font(.system(size: 14, weight: .semibold))
                        Text("\(section.tracks.count)")
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .opacity(0.6)
                            .contentTransition(.numericText())
                    }
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .foregroundStyle(isSelected ? Color.primary : Color.subdued)
                    .frame(maxWidth: fill ? .infinity : nil, minHeight: 34)
                    .background {
                        if isSelected {
                            Capsule()
                                .fill(Color(light: .white, dark: .white.opacity(0.16)))
                                .shadow(color: Color(light: .black.opacity(0.12), dark: .black.opacity(0.25)), radius: 5, y: 3)
                                .matchedGeometryEffect(id: "indicator", in: ns)
                        }
                    }
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .id(section.id)
            }
        }
    }
}

// MARK: - Section page

/// How songs are shown, in every folder alike.
private enum LibraryLayout: String {
    case list, grid

    var other: LibraryLayout { self == .list ? .grid : .list }
}

private struct SectionPage: View {
    let section: LibrarySection
    var query = ""
    var onSearchOnline: (() -> Void)? = nil
    @AppStorage("libraryLayout") private var layout = LibraryLayout.list
    @Environment(Library.self) private var library
    @Environment(Player.self) private var player

    var body: some View {
        let tracks = section.tracks
        ScrollView {
            VStack(spacing: 18) {
                HStack(spacing: 12) {
                    actionButton("Play", icon: "play.fill") { player.playAll(tracks, shuffled: false) }
                        .disabled(tracks.isEmpty)
                    actionButton("Shuffle", icon: "shuffle") { player.playAll(tracks, shuffled: true) }
                        .disabled(tracks.isEmpty)
                    sortMenu
                    layoutSwitch
                }

                if tracks.isEmpty {
                    emptyState
                } else if layout == .list {
                    LazyVStack(spacing: 0) {
                        ForEach(section.groups) { group in
                            heading(group)
                            ForEach(group.tracks) { t in
                                TrackRow(track: t, list: tracks) { player.play(t, in: tracks) }
                            }
                        }
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)], spacing: 22) {
                        ForEach(section.groups) { group in
                            Section {
                                ForEach(group.tracks) { t in
                                    TrackCell(track: t, list: tracks) { player.play(t, in: tracks) }
                                }
                            } header: {
                                heading(group)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .contentMargins(.bottom, player.current == nil ? 40 : 120, for: .scrollContent)
        .refreshable { await library.refresh() }
    }

    @ViewBuilder private func heading(_ group: LibrarySection.Group) -> some View {
        if !group.heading.isEmpty { FolderHeading(title: group.heading, count: group.tracks.count) }
    }

    private func actionButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .foregroundStyle(Color.highlight)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(buttonShape.fill(.fill.tertiary))
                .contentShape(buttonShape)
        }
        .buttonStyle(.plain)
    }

    private var sortMenu: some View {
        let order = library.order
        return Menu {
            Picker("Sort By", selection: Binding {
                order.key
            } set: { key in
                guard key != order.key else { return }
                library.order = TrackOrder(key: key, ascending: key.startsAscending)
            }) {
                ForEach(TrackOrder.Key.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            if order.key != .standard {
                Picker("Direction", selection: Binding { order.ascending } set: { library.order.ascending = $0 }) {
                    // What each key starts with comes first.
                    ForEach([order.key.startsAscending, !order.key.startsAscending], id: \.self) {
                        Text(order.key.directionTitle(ascending: $0)).tag($0)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        } label: {
            squareIcon("arrow.up.arrow.down")
        }
        .menuOrder(.fixed)
        .buttonStyle(.plain)
        .accessibilityLabel("Sort")
        .accessibilityValue(order.key.title)
    }

    private var layoutSwitch: some View {
        Button {
            withAnimation(.smooth(duration: 0.3)) { layout = layout.other }
        } label: {
            // Shows what it switches to.
            squareIcon(layout == .list ? "square.grid.2x2" : "list.bullet")
        }
        .buttonStyle(.plain)
        .accessibilityLabel(layout == .list ? "Show as grid" : "Show as list")
    }

    private func squareIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 17, weight: .semibold))
            .contentTransition(.symbolEffect(.replace))
            .foregroundStyle(Color.subdued)
            .frame(width: 48, height: 48)
            .background(buttonShape.fill(.fill.tertiary))
            .contentShape(buttonShape)
    }

    private var buttonShape: RoundedRectangle { RoundedRectangle(cornerRadius: 14, style: .continuous) }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 8) {
            if library.isRefreshing && library.tracks.isEmpty {
                ProgressView()
                Text("Looking for music…")
            } else if !query.isEmpty {
                Image(systemName: "magnifyingglass").font(.title2)
                Text("No matches for “\(query)”")
                if let onSearchOnline {
                    Button(action: onSearchOnline) {
                        Label("Search YouTube Music", systemImage: "globe")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.highlight)
                            .padding(.horizontal, 18)
                            .frame(height: 44)
                            .background(Capsule().fill(.fill.tertiary))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10)
                } else {
                    Text("Connect to the internet to search YouTube Music.")
                        .font(.footnote)
                        .foregroundStyle(Color.subdued)
                        .padding(.top, 2)
                }
            } else {
                Image(systemName: "music.note.list").font(.title2)
                Text("No music in your folders yet.")
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.top, 80)
    }
}

// MARK: - Cells

private struct FolderHeading: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill").font(.system(size: 12))
            Text(title).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.head)
            Spacer(minLength: 0)
            Text("\(count)").font(.system(size: 13)).monospacedDigit()
        }
        .foregroundStyle(Color.subdued)
        .padding(.top, 20)
        .padding(.bottom, 6)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct TrackRow: View {
    let track: Track
    let list: [Track]
    let action: () -> Void
    @Environment(Player.self) private var player

    var body: some View {
        let isCurrent = player.current?.id == track.id
        Button(action: action) {
            HStack(spacing: 12) {
                Artwork(track.cover(150), cornerRadius: 8)
                    .frame(width: 48, height: 48)
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(isCurrent ? Color.highlight : .primary)
                        HStack(spacing: 5) {
                            DownloadBadge(track: track, size: 12)
                            Text(track.subtitle)
                        }
                        .font(.system(size: 13))
                        .foregroundStyle(Color.subdued)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if isCurrent {
                        LevelBars(isPlaying: player.isPlaying, color: .highlight)
                    } else if track.seconds > 0 {
                        Text(track.seconds.clock)
                            .font(.system(size: 13))
                            .monospacedDigit()
                            .foregroundStyle(Color.subdued)
                    }
                }
                .frame(height: 64)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 0.5)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(player.isPlayable(track) ? 1 : 0.35)
        .disabled(!player.isPlayable(track))
        .contextMenu {
            StartRadioButton(track: track, list: list)
            DownloadMenuItems(track: track)
        }
        .animation(.easeInOut(duration: 0.25), value: isCurrent)
    }
}

private struct TrackCell: View {
    let track: Track
    let list: [Track]
    let action: () -> Void
    @Environment(Player.self) private var player

    var body: some View {
        let isCurrent = player.current?.id == track.id
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                Artwork(track.cover(520), cornerRadius: 14)
                    .aspectRatio(1, contentMode: .fit)
                    .shadow(color: Color(light: .black.opacity(0.16), dark: .black.opacity(0.35)), radius: 12, y: 10)
                    .overlay(alignment: .bottomTrailing) {
                        if isCurrent {
                            LevelBars(isPlaying: player.isPlaying, color: .highlight, barWidth: 2.5, maxHeight: 13)
                                .frame(width: 30, height: 30)
                                .glassEffect(.regular, in: .circle)
                                .padding(8)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(isCurrent ? Color.highlight : .primary)
                    HStack(spacing: 5) {
                        DownloadBadge(track: track, size: 12)
                        Text(track.artist.isEmpty ? " " : track.artist)   // keeps cells the same height
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(Color.subdued)
                }
                .lineLimit(1)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(player.isPlayable(track) ? 1 : 0.35)
        .disabled(!player.isPlayable(track))
        .contextMenu {
            StartRadioButton(track: track, list: list)
            DownloadMenuItems(track: track)
        }
        .animation(.spring(duration: 0.35), value: isCurrent)
    }
}


// MARK: - Online Search

private struct OnlineSearchPage: View {
    let search: OnlineSearch
    let query: String
    let localMatchCount: Int
    let target: Library.SaveTarget?
    let targets: [Library.SaveTarget]
    let onSelectTarget: (Library.SaveTarget) -> Void
    let onRetry: () -> Void
    let onShowLibrary: () -> Void
    @Environment(Player.self) private var player

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                header

                switch search.phase {
                case .idle:
                    EmptyView()

                case .searching:
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Searching YouTube Music…")
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)

                case .empty:
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").font(.title2)
                        Text("No results on YouTube Music for “\(query)”")
                            .multilineTextAlignment(.center)
                        Button("Try Again", action: onRetry)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.highlight)
                            .padding(.top, 6)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)

                case .failed(let message):
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").font(.title2)
                        Text(message)
                            .multilineTextAlignment(.center)
                        Button("Try Again", action: onRetry)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.highlight)
                            .padding(.top, 6)
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 80)

                case .results(let tracks):
                    LazyVStack(spacing: 0) {
                        ForEach(tracks) { track in
                            OnlineTrackRow(track: track, canSave: target != nil)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
        .contentMargins(.bottom, player.current == nil ? 40 : 120, for: .scrollContent)
    }

    private var header: some View {
        HStack(spacing: 8) {
            if let target {
                if targets.count > 1 {
                    Menu {
                        ForEach(targets) { item in
                            Button {
                                onSelectTarget(item)
                            } label: {
                                if item.id == target.id {
                                    Label(item.title, systemImage: "checkmark")
                                } else {
                                    Text(item.title)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "folder.fill").font(.system(size: 11))
                            Text("Save to \(target.title)")
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                        }
                        .foregroundStyle(Color.subdued)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(.fill.tertiary))
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "folder.fill").font(.system(size: 11))
                        Text("Save to \(target.title)")
                            .font(.footnote.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Color.subdued)
                }
            }

            Spacer(minLength: 8)

            if localMatchCount > 0 {
                Button(action: onShowLibrary) {
                    Text("In Library (\(localMatchCount))")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color.highlight)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(.fill.tertiary))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private struct OnlineTrackRow: View {
    let track: Track
    let canSave: Bool
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads

    var body: some View {
        let isCurrent = player.current?.id == track.id
            || (track.videoID != nil && player.current?.videoID == track.videoID)
        let state = downloads.state(for: track)

        HStack(spacing: 12) {
            Button {
                if isCurrent {
                    player.togglePlay()
                } else {
                    player.play(track, in: [track])
                }
            } label: {
                HStack(spacing: 12) {
                    Artwork(track.cover(150), cornerRadius: 8)
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(isCurrent ? Color.highlight : .primary)
                        if !track.subtitle.isEmpty {
                            Text(track.subtitle)
                                .font(.system(size: 13))
                                .foregroundStyle(Color.subdued)
                        }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                    if isCurrent {
                        LevelBars(isPlaying: player.isPlaying, color: .highlight)
                    } else if track.seconds > 0 {
                        Text(track.seconds.clock)
                            .font(.system(size: 13))
                            .monospacedDigit()
                            .foregroundStyle(Color.subdued)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!player.isPlayable(track))

            downloadButton(state: state)
        }
        .frame(height: 64)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.08))
                .frame(height: 0.5)
                .padding(.leading, 60)
        }
        .opacity(player.isPlayable(track) ? 1 : 0.35)
        .contextMenu {
            StartRadioButton(track: track)
            DownloadMenuItems(track: track)
        }
        .animation(.easeInOut(duration: 0.25), value: isCurrent)
    }

    @ViewBuilder
    private func downloadButton(state: Downloads.State) -> some View {
        switch state {
        case .queued, .downloading:
            Menu {
                DownloadMenuItems(track: track)
            } label: {
                DownloadBadge(track: track, size: 18)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Downloading")

        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(Color.highlight)
                .frame(width: 36, height: 36)
                .accessibilityLabel("In your library")

        case .failed:
            Button {
                downloads.download([track])
            } label: {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .font(.system(size: 20))
                    .foregroundStyle(.orange)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .accessibilityLabel("Retry download")

        case .none:
            Button {
                downloads.download([track])
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 20))
                    .foregroundStyle(Color.subdued)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canSave)
            .accessibilityLabel("Save to library")
        }
    }
}
