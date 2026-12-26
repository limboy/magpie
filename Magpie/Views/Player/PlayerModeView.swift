import AppKit
import SwiftUI

/// The immersive full-window player: artwork, controls, and synced lyrics
/// over a backdrop tinted by the artwork.
struct PlayerModeView: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(AppState.self) private var ui

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let wide = size.width >= 820
            Group {
                if wide {
                    wideLayout(size)
                } else {
                    narrowLayout(size)
                }
            }
            .padding(.top, 68)
            .padding(.bottom, 28)
            .frame(width: size.width, height: size.height)
            .animation(.smooth(duration: 0.4), value: ui.showLyrics)
        }
        .background { AmbientBackground(path: player.currentPath).ignoresSafeArea() }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        // Scroll views don't follow the slide; draw lyrics statically until
        // the player has settled.
        .environment(\.lyricsStatic, ui.settledMode != .player)
        .foregroundStyle(.white)
    }

    // MARK: Layouts

    @ViewBuilder
    private func wideLayout(_ size: CGSize) -> some View {
        let columnWidth = min(440, size.width * 0.4)
        let artSide = min(columnWidth, size.height - 290)
        HStack(spacing: 56) {
            if !ui.showLyrics { Spacer(minLength: 0) }
            NowPlayingPanel(artSide: artSide)
                .frame(width: columnWidth)
            if ui.showLyrics {
                LyricsPanel(fontSize: 30)
                    .frame(maxWidth: 620, maxHeight: .infinity)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 64)
    }

    @ViewBuilder
    private func narrowLayout(_ size: CGSize) -> some View {
        let width = min(size.width - 56, 460)
        VStack(spacing: 18) {
            if ui.showLyrics {
                CompactTrackHeader()
                    .frame(width: width)
                LyricsPanel(fontSize: 24)
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .transition(.opacity)
                PlaybackControls()
                    .frame(width: width)
            } else {
                Spacer(minLength: 0)
                NowPlayingPanel(artSide: min(width, size.height - 320))
                    .frame(width: width)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

/// Artwork, title, and every control, stacked.
private struct NowPlayingPanel: View {
    @Environment(PlayerEngine.self) private var player
    let artSide: CGFloat

    var body: some View {
        VStack(spacing: 22) {
            // The whole cover, tall or wide, within a square of artSide.
            ArtworkView(path: player.currentPath, maxPixel: 1200, cornerRadius: 12, contentMode: .fit)
                .frame(width: max(120, artSide), height: max(120, artSide))
                .shadow(color: .black.opacity(0.35), radius: player.isPlaying ? 30 : 14, y: player.isPlaying ? 16 : 6)
                .scaleEffect(player.isPlaying ? 1 : 0.86)
                .animation(.spring(duration: 0.55, bounce: 0.3), value: player.isPlaying)
                .frame(maxWidth: .infinity)
            TrackTitle()
            PlaybackControls()
        }
    }
}

private struct TrackTitle: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(RadioCoordinator.self) private var radio

    var body: some View {
        let track = player.currentTrack
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(track?.title ?? "Not Playing")
                    .font(.system(size: 19, weight: .semibold))
                    .lineLimit(1)
                if let status = player.loadState.statusText {
                    HStack(spacing: 6) {
                        if player.loadState.isLoading {
                            ProgressView()
                                .controlSize(.mini)
                                .colorScheme(.dark)
                        }
                        Text(status)
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.7))
                            .lineLimit(1)
                    }
                } else {
                    Text(track?.subtitle ?? " ")
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if let path = player.currentPath, RemoteTrackID.isRemote(path) {
                remoteDownloadButton(for: path)
            } else {
                FavoriteButton(path: player.currentPath, size: 15)
                    .foregroundStyle(.white.opacity(0.8))
            }
        }
    }

    @ViewBuilder
    private func remoteDownloadButton(for remoteID: String) -> some View {
        let state = radio.downloader.state(for: remoteID)
        let folderName = radio.currentDownloadFolderName
        let canDownload = radio.canDownloadToCurrentFolder(remoteID)

        switch state {
        case .downloading:
            ProgressView()
                .controlSize(.small)
                .colorScheme(.dark)
                .frame(width: 30, height: 30)
        case .downloaded(let url):
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(width: 30, height: 30)
                    .contentShape(.rect)
            }
            .buttonStyle(PressableStyle())
            .help("Saved to \"\(url.deletingLastPathComponent().lastPathComponent)\"")
        case .failed(let message):
            Button {
                radio.downloadToCurrentFolder(remoteID)
            } label: {
                Image(systemName: "exclamationmark.arrow.circlepath")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.orange)
                    .frame(width: 30, height: 30)
                    .contentShape(.rect)
            }
            .buttonStyle(PressableStyle())
            .disabled(!canDownload)
            .help("Download failed: \(message)")
        case .idle:
            Button {
                radio.downloadToCurrentFolder(remoteID)
            } label: {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 30, height: 30)
                    .contentShape(.rect)
            }
            .buttonStyle(PressableStyle())
            .disabled(!canDownload)
            .help(folderName.map { "Download to \"\($0)\"" } ?? "Download to Current Folder")
        }
    }
}

private struct CompactTrackHeader: View {
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        HStack(spacing: 14) {
            ArtworkView(path: player.currentPath, maxPixel: 200, cornerRadius: 8)
                .frame(width: 64, height: 64)
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
            TrackTitle()
        }
    }
}

private struct PlaybackControls: View {
    var body: some View {
        VStack(spacing: 18) {
            Scrubber()
            TransportControls(style: .large)
            VolumeControl()
                .padding(.horizontal, -6)
        }
    }
}
