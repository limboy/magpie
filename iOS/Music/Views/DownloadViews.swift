import SwiftUI

/// Small inline indicator: progress ring while downloading, filled arrow when saved.
struct DownloadBadge: View {
    let track: Track
    var size: CGFloat = 13
    @Environment(Downloads.self) private var downloads

    var body: some View {
        Group {
            switch downloads.state(for: track) {
            case .none:
                EmptyView()
            case .queued:
                Circle()
                    .strokeBorder(Color.subdued, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                    .frame(width: size, height: size)
                    .accessibilityLabel("Waiting to download")
            case .downloading(nil):
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: size, height: size)
                    .accessibilityLabel("Downloading from iCloud")
            case .downloading(let p?):
                ZStack {
                    Circle().stroke(Color.primary.opacity(0.18), lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: max(0.03, p))
                        .stroke(Color.primary, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 0.2), value: p)
                }
                .frame(width: size, height: size)
                .accessibilityLabel("Downloading, \(Int(p * 100)) percent")
            case .done:
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: size))
                    .foregroundStyle(Color.subdued)
                    .accessibilityLabel("Downloaded")
            case .failed:
                Image(systemName: "exclamationmark.circle")
                    .font(.system(size: size))
                    .foregroundStyle(.orange)
                    .accessibilityLabel("Download failed")
            }
        }
        .transition(.scale.combined(with: .opacity))
        .animation(.spring(duration: 0.35), value: downloads.state(for: track))
    }
}

/// Download items of a track's context menu. A song from Radio goes into the user's folder.
struct DownloadMenuItems: View {
    let track: Track
    @Environment(Downloads.self) private var downloads

    var body: some View {
        if downloads.canDownload(track) {
            Button(track.isFile ? "Download" : "Save to Library", systemImage: "arrow.down.circle") { downloads.download([track]) }
        } else if downloads.isInProgress(track) {
            Button("Cancel Download", systemImage: "xmark.circle") { downloads.cancel([track]) }
        } else if downloads.canRemove(track) {
            Button("Remove Download", systemImage: "trash", role: .destructive) { downloads.remove([track]) }
        }
    }
}

/// Now Playing's button to keep a song from Radio.
struct SaveSongButton: View {
    let track: Track
    @Environment(Downloads.self) private var downloads

    var body: some View {
        let state = downloads.state(for: track)
        if downloads.isInProgress(track) {
            Menu {
                DownloadMenuItems(track: track)
            } label: {
                DownloadBadge(track: track, size: 18)
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Downloading")
        } else if state == .done {
            Image(systemName: "checkmark")
                .font(.system(size: 17, weight: .semibold))
                .frame(width: 44, height: 44)
                .glassEffect(.regular, in: .circle)
                .accessibilityLabel("In your library")
        } else {
            GlassIconButton(systemName: state == .failed ? "arrow.clockwise" : "arrow.down",
                            label: state == .failed ? "Saving failed. Try again" : "Save to library") {
                downloads.download([track])
            }
        }
    }
}

/// What's on the phone, and bulk downloads per folder.
struct DownloadsSheet: View {
    @Environment(Library.self) private var library
    @Environment(Downloads.self) private var downloads
    @Environment(\.dismiss) private var dismiss
    @State private var confirmRemoveAll = false

    var body: some View {
        let onPhone = library.tracks.filter(downloads.isDownloaded)
        let removable = onPhone.filter(downloads.canRemove)
        let bytes = onPhone.reduce(0) { $0 + Int64(library.size(of: $1)) }
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(bytes.formatted(.byteCount(style: .file)))
                            .font(.system(size: 34, weight: .bold))
                            .contentTransition(.numericText())
                        Text("\(onPhone.count) of \(library.tracks.count) tracks available offline")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                    .padding(.vertical, 6)
                    .animation(.smooth, value: onPhone.count)
                }

                if !downloads.saves.isEmpty {
                    Section("Saving from Radio") {
                        ForEach(downloads.saves) { SaveRow(track: $0.track) }
                    }
                }

                Section {
                    ForEach(library.sections) { SectionDownloadRow(section: $0) }
                } header: {
                    Text("Folders")
                } footer: {
                    Text("iCloud may remove downloads when this iPhone runs low on space. To always keep a folder here, touch and hold it in the Files app and choose Keep Downloaded.")
                }

                if downloads.isBusy {
                    Section {
                        Button("Stop All Downloads", systemImage: "stop.circle") { downloads.cancelAll() }
                    }
                }

                if !removable.isEmpty {
                    Section {
                        Button("Remove All Downloads", systemImage: "trash", role: .destructive) {
                            confirmRemoveAll = true
                        }
                    } footer: {
                        Text("Your music stays in iCloud Drive.")
                    }
                }
            }
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .confirmationDialog("Remove \(removable.count) downloads from this iPhone?", isPresented: $confirmRemoveAll, titleVisibility: .visible) {
                Button("Remove All", role: .destructive) { downloads.remove(removable) }
            } message: {
                Text("Your music stays in iCloud Drive, and you can download it again any time.")
            }
        }
    }
}

private struct SaveRow: View {
    let track: Track
    @Environment(Downloads.self) private var downloads

    var body: some View {
        HStack(spacing: 12) {
            Artwork(track.cover(150), cornerRadius: 6).frame(width: 36, height: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).font(.body.weight(.medium))
                Text(track.artist).font(.footnote).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            if downloads.canDownload(track) {
                Button("Try Again", systemImage: "arrow.clockwise") { downloads.download([track]) }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.orange)
            } else {
                DownloadBadge(track: track, size: 18)
            }
        }
        .swipeActions {
            Button("Cancel", role: .destructive) { downloads.discard(track) }
        }
    }
}

private struct SectionDownloadRow: View {
    let section: LibrarySection
    @Environment(Downloads.self) private var downloads

    var body: some View {
        let done = section.tracks.count(where: downloads.isDownloaded)
        let total = section.tracks.count
        let removable = section.tracks.filter(downloads.canRemove)
        let isBusy = section.tracks.contains(where: downloads.isInProgress)

        HStack(spacing: 14) {
            ZStack {
                Circle().stroke(Color.highlight.opacity(0.2), lineWidth: 4)
                Circle()
                    .trim(from: 0, to: total == 0 ? 0 : Double(done) / Double(total))
                    .stroke(Color.highlight, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.smooth, value: done)
            }
            .frame(width: 36, height: 36)

            VStack(alignment: .leading, spacing: 2) {
                Text(section.title).font(.body.weight(.semibold))
                Text("\(done) of \(total) on this iPhone")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            Spacer()
            if done < total || isBusy || !removable.isEmpty {
                Menu {
                    if done < total {
                        Button("Download All \(total - done)", systemImage: "arrow.down.circle") { downloads.download(section.tracks) }
                    }
                    if isBusy {
                        Button("Stop", systemImage: "stop.circle") { downloads.cancel(section.tracks) }
                    }
                    if !removable.isEmpty {
                        Button("Remove \(removable.count) Downloads", systemImage: "trash", role: .destructive) { downloads.remove(removable) }
                    }
                } label: {
                    Image(systemName: done == total ? "checkmark.circle.fill" : (isBusy ? "ellipsis.circle" : "arrow.down.circle"))
                        .font(.system(size: 24))
                        .foregroundStyle(Color.highlight)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("\(section.title) download options")
            }
        }
    }
}
