import AppKit
import SwiftUI

/// Displays online search results from external music sources when a local library
/// search finds no matches, supporting auditioning and downloading into the current folder.
struct OnlineSearchView: View {
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerEngine.self) private var player
    @Environment(ResolverPluginManager.self) private var sources
    @Environment(RadioCoordinator.self) private var radio

    let search: OnlineSearchStore
    let query: String
    let scope: SearchScope
    let localMatchCount: Int
    let onShowLibrary: () -> Void

    @State private var hoveredID: String?
    @State private var playTask: Task<Void, Never>?

    private var activeSource: MusicSource {
        search.selectedSource(from: sources)
    }

    private var selectableSources: [MusicSource] {
        search.availableSources(from: sources)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onDisappear { playTask?.cancel() }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            sourcePicker

            if let folderName = radio.currentDownloadFolderName {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 11))
                    Text("Save to \(folderName)")
                        .font(.system(size: 11))
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
            } else {
                Text("Select a folder to download")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if localMatchCount > 0 {
                Button {
                    onShowLibrary()
                } label: {
                    Label(
                        "Show in Library (\(localMatchCount))",
                        systemImage: "music.note.list"
                    )
                    .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var sourcePicker: some View {
        Menu {
            ForEach(selectableSources) { source in
                Button {
                    search.selectSource(source.id, query: query, artistOnly: scope == .artist, sources: sources)
                } label: {
                    if source.id == activeSource.id {
                        Label(source.name, systemImage: "checkmark")
                    } else {
                        Text(source.name)
                    }
                }
            }
            Divider()
            Button("Music Source Settings…") {
                Self.openSettingsWindow()
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: activeSource.symbol)
                    .font(.system(size: 10, weight: .medium))
                Text(activeSource.name)
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.7), in: .capsule)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch search.phase {
        case .idle:
            EmptyView()

        case .searching:
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("Searching \(activeSource.name) for \"\(query)\"…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, TrackListView.playerClearance)

        case .empty:
            let alternate = selectableSources.first { $0.id != activeSource.id }
            ContentUnavailableView {
                Label("No Online Results", systemImage: "magnifyingglass")
            } description: {
                Text("No songs matching \"\(query)\" were found on \(activeSource.name).")
            } actions: {
                HStack(spacing: 10) {
                    if let alternate {
                        Button("Try \(alternate.name)") {
                            search.selectSource(alternate.id, query: query, artistOnly: scope == .artist, sources: sources)
                        }
                        .buttonStyle(.glassProminent)
                        .controlSize(.large)
                    }
                    Button("Try Again") {
                        search.search(query: query, artistOnly: scope == .artist, sourceID: activeSource.id, sources: sources)
                    }
                    .controlSize(.large)
                }
            }
            .padding(.bottom, TrackListView.playerClearance)

        case .failed(let message):
            ContentUnavailableView {
                Label("Search Failed", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                HStack(spacing: 10) {
                    Button("Try Again") {
                        search.search(query: query, artistOnly: scope == .artist, sourceID: activeSource.id, sources: sources)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)

                    Button("Music Source Settings…") {
                        Self.openSettingsWindow()
                    }
                    .controlSize(.large)
                }
            }
            .padding(.bottom, TrackListView.playerClearance)

        case .results(let tracks):
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(tracks) { meta in
                        resultRow(meta)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, TrackListView.playerClearance)
            }
        }
    }

    // MARK: Result Row

    private func resultRow(_ meta: RemoteTrackMeta) -> some View {
        let downloadState = radio.downloader.state(for: meta.id)
        let downloadedURL: URL? = if case .downloaded(let url) = downloadState { url } else { nil }
        let isCurrent = player.currentPath == meta.id
            || (downloadedURL != nil && player.currentPath == downloadedURL?.path)
        let isLoadingThis = isCurrent && player.loadState.isLoading
        let isPlayingThis = isCurrent && player.isPlaying
        let isHovered = hoveredID == meta.id
        let canDownload = radio.canDownloadToCurrentFolder(meta)

        return HStack(spacing: 12) {
            Button {
                playOrToggle(meta, downloadedURL: downloadedURL)
            } label: {
                ArtworkView(path: meta.id, remoteMeta: meta, maxPixel: 96, cornerRadius: 5)
                    .frame(width: 40, height: 40)
                    .overlay {
                        if isHovered || isCurrent {
                            RoundedRectangle(cornerRadius: 5)
                                .fill(.black.opacity(0.42))
                                .overlay {
                                    if isLoadingThis {
                                        ProgressView()
                                            .controlSize(.small)
                                            .colorScheme(.dark)
                                    } else {
                                        Image(systemName: isPlayingThis ? "pause.fill" : "play.fill")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(.white)
                                    }
                                }
                        }
                    }
            }
            .buttonStyle(.plain)
            .help(isPlayingThis ? "Pause" : "Play")

            VStack(alignment: .leading, spacing: 2) {
                Text(meta.track.title)
                    .font(.system(size: 13, weight: isCurrent ? .semibold : .medium))
                    .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    .lineLimit(1)

                if !meta.track.subtitle.isEmpty {
                    Text(meta.track.subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if case .failed(let message) = downloadState {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .onTapGesture(count: 2) {
                playOrToggle(meta, downloadedURL: downloadedURL)
            }

            if meta.isPreview {
                Text("Preview")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: .capsule)
            }

            if meta.track.duration > 0 {
                Text(formatTime(meta.track.duration))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            downloadControl(for: meta, state: downloadState, canDownload: canDownload, isHovered: isHovered)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(isHovered ? Color.primary.opacity(0.05) : Color.clear, in: .rect(cornerRadius: 8))
        .onHover { hovering in
            if hovering {
                hoveredID = meta.id
            } else if hoveredID == meta.id {
                hoveredID = nil
            }
        }
        .contextMenu {
            Button(isPlayingThis ? "Pause" : "Play") {
                playOrToggle(meta, downloadedURL: downloadedURL)
            }
            if case .downloaded(let url) = downloadState {
                Button("Show Downloaded File in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } else if canDownload {
                let label = radio.currentDownloadFolderName.map { "Download to \"\($0)\"" } ?? "Download"
                Button(label) {
                    radio.downloadToCurrentFolder(meta)
                }
                .disabled(downloadState == .downloading)
            }
            if let pageURL = meta.externalPageURL {
                Divider()
                Button("Open in Browser") {
                    NSWorkspace.shared.open(pageURL)
                }
            }
        }
    }

    @ViewBuilder
    private func downloadControl(
        for meta: RemoteTrackMeta,
        state: TrackDownloadState,
        canDownload: Bool,
        isHovered: Bool
    ) -> some View {
        let folderName = radio.currentDownloadFolderName
        switch state {
        case .downloading:
            ProgressView()
                .controlSize(.small)
                .frame(width: 28, height: 28)
                .help(folderName.map { "Downloading to \"\($0)\"…" } ?? "Downloading…")

        case .downloaded(let fileURL):
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            } label: {
                downloadIcon("checkmark.circle.fill")
                    .foregroundStyle(.tint)
            }
            .buttonStyle(PressableStyle())
            .help("Saved to \"\(fileURL.deletingLastPathComponent().lastPathComponent)\" — Click to show in Finder")

        case .failed(let message):
            Button {
                radio.downloadToCurrentFolder(meta)
            } label: {
                downloadIcon("exclamationmark.arrow.circlepath")
                    .foregroundStyle(.orange)
            }
            .buttonStyle(PressableStyle())
            .disabled(!canDownload)
            .help("Download failed: \(message) — Click to retry")

        case .idle:
            Button {
                radio.downloadToCurrentFolder(meta)
            } label: {
                downloadIcon("arrow.down.circle")
                    .foregroundStyle(isHovered ? .primary : .secondary)
            }
            .buttonStyle(PressableStyle())
            .disabled(!canDownload)
            .help(
                canDownload
                    ? (folderName.map { "Download to \"\($0)\"" } ?? "Download to Current Folder")
                    : (meta.isPreview
                        ? "Preview clips cannot be downloaded"
                        : "Select a folder or collection to download")
            )
        }
    }

    private func downloadIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .medium))
            .frame(width: 28, height: 28)
            .contentShape(.rect)
    }

    // MARK: Actions

    private func playOrToggle(_ meta: RemoteTrackMeta, downloadedURL: URL?) {
        if let downloadedURL {
            if player.currentPath == downloadedURL.path {
                player.togglePlayPause()
            } else {
                let list = library.playable(library.paths(for: library.listSelection))
                let queue = list.contains(downloadedURL.path) ? list : [downloadedURL.path]
                player.play(downloadedURL.path, in: queue)
            }
            return
        }

        if player.currentPath == meta.id {
            player.togglePlayPause()
            return
        }

        playTask?.cancel()
        playTask = Task {
            if radio.isActive {
                radio.stop(restoreLocalQueue: false)
            }
            _ = try? await sources.resolver(for: meta.resolverID)
            guard !Task.isCancelled else { return }
            player.playRemoteQueue([meta])
        }
    }

    static func openSettingsWindow() {
        if let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }),
           let action = item.action {
            NSApp.sendAction(action, to: item.target, from: item)
        } else {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
    }
}
