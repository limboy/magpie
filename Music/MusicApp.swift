import SwiftUI
import UIKit

/// Receives the wake-up iOS sends when background downloads finish while the app isn't running.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == Downloads.sessionID else { return completionHandler() }
        Downloads.backgroundCompletion = completionHandler
    }
}

@main
struct MusicApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var library: Library
    @State private var lyrics = LyricsService()
    @State private var downloads: Downloads
    @State private var connectivity: Connectivity
    @State private var player: Player
    @State private var radio: Radio

    init() {
        let library = Library()
        let downloads = Downloads()
        let connectivity = Connectivity()
        let player = Player(downloads: downloads, connectivity: connectivity)
        _library = State(initialValue: library)
        _downloads = State(initialValue: downloads)
        _connectivity = State(initialValue: connectivity)
        _player = State(initialValue: player)
        _radio = State(initialValue: Radio(player: player, library: library))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .environment(player)
                .environment(radio)
                .environment(lyrics)
                .environment(downloads)
                .environment(connectivity)
                .preferredColorScheme(.dark)
                .tint(.white)
        }
    }
}

struct RootView: View {
    @Environment(Library.self) private var library
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @State private var showPlayer = false
    @Namespace private var transition

    var body: some View {
        LibraryView()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if player.current != nil {
                    MiniPlayer { showPlayer = true }
                        .matchedTransitionSource(id: "nowPlaying", in: transition)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.5, bounce: 0.2), value: player.current == nil)
            .radioAlert(enabled: !showPlayer)
            .fullScreenCover(isPresented: $showPlayer) {
                NowPlayingView()
                    .navigationTransition(.zoom(sourceID: "nowPlaying", in: transition))
            }
            .task {
                await library.sync()
                // Only prune after a successful sync, so a network error never deletes downloads.
                if library.syncState == .idle, library.hasSyncedTracks {
                    downloads.prune(keeping: Set(library.tracks.map(\.id)))
                    // Backfill artwork for downloads made before covers were kept on disk.
                    let urls = library.tracks
                        .filter(downloads.isDownloaded)
                        .flatMap(\.artworkURLs)
                        .filter { !ImageCache.shared.hasOnDisk($0) }
                    await ImageCache.shared.prefetch(urls)
                }
            }
    }
}
