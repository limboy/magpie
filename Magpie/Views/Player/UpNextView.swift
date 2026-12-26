import AppKit
import SwiftUI

/// What plays after the current song: songs added with Play Next or Add to
/// Queue, then the rest of the queue. Click a song to jump to it.
struct UpNextView: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(ResolverPluginManager.self) private var sources
    @Environment(RadioCoordinator.self) private var radio
    @State private var hoveredRowKey: String?

    /// Enough to see what's coming without laying out thousands of rows.
    private static let aheadLimit = 100

    var body: some View {
        let ahead = player.queueAhead.prefix(Self.aheadLimit)
        VStack(spacing: 0) {
            if radio.phase != .inactive {
                radioBanner
                Divider()
            }
            if player.upNext.isEmpty && ahead.isEmpty {
                ContentUnavailableView(
                    radio.isActive ? "Finding Related Songs…" : "Nothing Up Next",
                    systemImage: radio.isActive ? "dot.radiowaves.left.and.right" : "list.bullet",
                    description: Text(
                        radio.isActive
                            ? "New recommendations will appear here as the radio runs."
                            : "Right-click songs to play them next or add them to the queue."
                    )
                )
            } else {
                List {
                    if !player.upNext.isEmpty {
                        Section {
                            ForEach(player.upNext) { entry in
                                row(entry.path, rowKey: "up-\(entry.id.uuidString)") {
                                    player.playFromUpNext(entry.id)
                                }
                                .contextMenu {
                                    Button("Play") { player.playFromUpNext(entry.id) }
                                    Button("Remove from Up Next") { player.removeFromUpNext([entry.id]) }
                                }
                            }
                            .onMove { player.moveUpNext(from: $0, to: $1) }
                        } header: {
                            HStack {
                                Text("Playing Next")
                                Spacer()
                                Button("Clear") { player.clearUpNext() }
                                    .buttonStyle(.link)
                            }
                        }
                    }
                    if !ahead.isEmpty {
                        Section(radio.isActive ? "Radio Queue" : "Continue Playing") {
                            // Offsets as IDs: with repeat on, a song can come round twice.
                            ForEach(Array(ahead.enumerated()), id: \.offset) { offset, path in
                                row(path, rowKey: "q-\(offset)-\(path)") {
                                    player.playFromQueue(path)
                                }
                                .contextMenu {
                                    Button("Play") { player.playFromQueue(path) }
                                    if RemoteTrackID.isRemote(path) {
                                        if case .downloaded(let url) = radio.downloader.state(for: path) {
                                            Button("Show Downloaded File in Finder") {
                                                NSWorkspace.shared.activateFileViewerSelecting([url])
                                            }
                                        } else if radio.canDownloadToCurrentFolder(path) {
                                            let label = radio.currentDownloadFolderName.map { "Download to \"\($0)\"" } ?? "Download to Current Folder"
                                            Button(label) { radio.downloadToCurrentFolder(path) }
                                                .disabled(radio.downloader.state(for: path) == .downloading)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(width: 340, height: 440)
    }

    private var radioBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(radio.profile?.summary ?? radioHeadline)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    if !radioSubtitle.isEmpty {
                        Text(radioSubtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if case .analyzing = radio.phase {
                    ProgressView().controlSize(.mini)
                } else if case .refilling = radio.phase {
                    ProgressView().controlSize(.mini)
                }
            }

            HStack(spacing: 6) {
                Text("Source")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Menu {
                    ForEach(sources.availableSources) { source in
                        Button {
                            radio.switchSource(source.id)
                        } label: {
                            if source.id == sources.selectedSourceID {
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
                    HStack(spacing: 4) {
                        Image(systemName: sources.selectedSource.symbol)
                            .font(.system(size: 10))
                        Text(sources.selectedSource.name)
                            .font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.7), in: .capsule)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private static func openSettingsWindow() {
        if let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }),
           let action = item.action {
            NSApp.sendAction(action, to: item.target, from: item)
        } else {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        }
    }

    private var radioHeadline: String {
        switch radio.phase {
        case .analyzing(let count):
            count == 1 ? "Analyzing 1 song…" : "Analyzing \(count) songs…"
        case .failed:
            "Radio"
        default:
            "Radio"
        }
    }

    private var radioSubtitle: String {
        switch radio.phase {
        case .failed(let message):
            return message
        case .analyzing:
            return "Finding related artists & tracks"
        case .refilling:
            return "Loading more tracks…"
        case .active, .inactive:
            return ""
        }
    }

    private func row(_ path: String, rowKey: String, onPlay: @escaping () -> Void) -> some View {
        let track = library.track(for: path)
        let isPreview = library.remoteMeta(for: path)?.isPreview == true
        let isHovered = hoveredRowKey == rowKey
        return HStack(spacing: 10) {
            Button(action: onPlay) {
                HStack(spacing: 10) {
                    ArtworkView(path: path, maxPixel: 64, cornerRadius: 3)
                        .frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(track.title)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !track.subtitle.isEmpty {
                            Text(track.subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if RemoteTrackID.isRemote(path), radio.canDownloadToCurrentFolder(path) {
                rowDownloadAccessory(for: path)
            }
            if isPreview {
                Text("Preview")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(.quaternary, in: .capsule)
            }
            if track.duration > 0 {
                Text(formatTime(track.duration))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(isHovered ? Color.primary.opacity(0.06) : Color.clear, in: .rect(cornerRadius: 6))
        .onHover { hovering in
            if hovering {
                hoveredRowKey = rowKey
            } else if hoveredRowKey == rowKey {
                hoveredRowKey = nil
            }
        }
    }

    @ViewBuilder
    private func rowDownloadAccessory(for remoteID: String) -> some View {
        let state = radio.downloader.state(for: remoteID)
        let folderName = radio.currentDownloadFolderName
        switch state {
        case .downloading:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 18, height: 18)
        case .downloaded(let url):
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
            .help("Saved to \"\(url.deletingLastPathComponent().lastPathComponent)\"")
        case .failed(let message):
            Button {
                radio.downloadToCurrentFolder(remoteID)
            } label: {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .font(.system(size: 13))
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .help("Retry download (\(message))")
        case .idle:
            Button {
                radio.downloadToCurrentFolder(remoteID)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help(folderName.map { "Download to \"\($0)\"" } ?? "Download to Current Folder")
        }
    }
}
