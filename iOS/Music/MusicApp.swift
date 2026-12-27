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
    @State private var lyrics: LyricsService
    @State private var downloads: Downloads
    @State private var connectivity: Connectivity
    @State private var player: Player
    @State private var radio: Radio

    init() {
        let library = Library()
        let downloads = Downloads(library: library)
        let connectivity = Connectivity()
        let player = Player(library: library, downloads: downloads, connectivity: connectivity)
        _library = State(initialValue: library)
        _lyrics = State(initialValue: LyricsService(library: library))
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
                .tint(.primary)
        }
    }
}

struct RootView: View {
    @Environment(Library.self) private var library
    @Environment(Player.self) private var player
    @Environment(Downloads.self) private var downloads
    @Environment(\.scenePhase) private var scenePhase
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
                // The stack is only for the toolbar's color scheme, which makes the status bar light on the dark
                // player. A preferred color scheme would too, but also darken the mini player it zooms back into.
                NavigationStack {
                    NowPlayingView()
                        .toolbarVisibility(.hidden, for: .navigationBar)
                        .toolbarColorScheme(.dark, for: .navigationBar)
                }
                .navigationTransition(.zoom(sourceID: "nowPlaying", in: transition))
            }
            // Also runs at launch. Music may have been added on another device since the last look.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                await refresh()
            }
            .onChange(of: library.roots.map(\.id)) {
                Task { await refresh() }
            }
    }

    private func refresh() async {
        await library.refresh()
        downloads.followRequests()
        downloads.resumeSaves()
        if !library.tracks.isEmpty { await Legacy.removeServerFiles() }
    }
}
