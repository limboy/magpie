import SwiftUI

struct TransportControls: View {
    enum Style { case toolbar, large }

    @Environment(PlayerEngine.self) private var player
    let style: Style
    var showsModes = true

    var body: some View {
        let large = style == .large
        HStack(spacing: large ? 28 : 4) {
            if showsModes {
                toggle(
                    "Shuffle", symbol: "shuffle", isOn: player.shuffle
                ) { player.shuffle.toggle() }
            }

            button("Previous", symbol: "backward.fill", size: large ? 24 : 16) { player.previous() }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: large ? 36 : 24, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: large ? 52 : 32, height: large ? 52 : 32)
                    .contentShape(.rect)
            }
            .buttonStyle(PressableStyle())
            .help(player.isPlaying ? "Pause (Space)" : "Play (Space)")

            button("Next", symbol: "forward.fill", size: large ? 24 : 16) { player.next() }

            if showsModes {
                toggle(
                    "Repeat", symbol: player.repeatMode.symbol, isOn: player.repeatMode != .off
                ) { player.repeatMode = player.repeatMode.next }
            }
        }
    }

    private func button(_ title: String, symbol: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .frame(width: style == .large ? 44 : 28, height: style == .large ? 44 : 30)
                .contentShape(.rect)
        }
        .buttonStyle(PressableStyle())
        .help(title)
        .disabled(player.currentPath == nil)
    }

    private func toggle(_ title: String, symbol: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        let large = style == .large
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: large ? 15 : 13, weight: .semibold))
                .foregroundStyle(isOn ? (large ? AnyShapeStyle(.primary) : AnyShapeStyle(.tint)) : (large ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
                .frame(width: large ? 32 : 26, height: large ? 32 : 30)
                .background {
                    if isOn && large {
                        RoundedRectangle(cornerRadius: 7).fill(.white.opacity(0.18))
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(PressableStyle())
        .help(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

struct PressableStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(duration: 0.2), value: configuration.isPressed)
    }
}

struct VolumeControl: View {
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        HStack(spacing: 6) {
            Button {
                player.isMuted.toggle()
            } label: {
                Image(systemName: player.isMuted || player.volume == 0 ? "speaker.slash.fill" : "speaker.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 14)
            }
            .buttonStyle(PressableStyle())
            .help(player.isMuted ? "Unmute" : "Mute")

            ThinSlider(value: player.isMuted ? 0 : player.volume, thickness: 4, activeThickness: 6) { value in
                player.isMuted = false
                player.volume = value
            } onCommit: { value in
                player.volume = value
            }

            Image(systemName: "speaker.wave.3.fill")
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 6)
    }
}

struct FavoriteButton: View {
    @Environment(LibraryStore.self) private var library
    let path: String?
    var size: CGFloat = 12
    var weight: Font.Weight = .semibold

    var body: some View {
        let isRemote = path.map(RemoteTrackID.isRemote) ?? false
        let isFavorite = !isRemote && (path.map(library.isFavorite) ?? false)
        Button {
            if let path, !isRemote { library.toggleFavorite(path) }
        } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.system(size: size, weight: weight))
                .foregroundStyle(isFavorite ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: size * 2, height: size * 2)
                .contentShape(.rect)
        }
        .buttonStyle(PressableStyle())
        .disabled(path == nil || isRemote)
        .help(isRemote ? "Favorites are for local tracks" : isFavorite ? "Unfavorite (⌘L)" : "Favorite (⌘L)")
    }
}
