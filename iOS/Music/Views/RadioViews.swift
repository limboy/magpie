import SwiftUI

/// The radio symbol, with its waves moving while the station looks for songs.
struct RadioIcon: View {
    var size: CGFloat
    @Environment(Radio.self) private var radio

    var body: some View {
        Image(systemName: "dot.radiowaves.left.and.right")
            .font(.system(size: size))
            .symbolEffect(.variableColor.iterative, options: .repeat(.continuous), isActive: radio.isLoading)
            .accessibilityLabel("Radio")
    }
}

/// Context-menu item that starts a station from a track.
struct StartRadioButton: View {
    let track: Track
    /// The list the track was in, to continue with after radio if nothing was playing before.
    var list: [Track] = []
    @Environment(Radio.self) private var radio
    @Environment(Connectivity.self) private var connectivity

    var body: some View {
        Button("Start Radio", systemImage: "dot.radiowaves.left.and.right") {
            radio.start(from: track, in: list)
        }
        .disabled(!connectivity.isOnline)
    }
}

extension View {
    /// Says why radio stopped. Only the frontmost screen can present an alert, so covered ones pass `enabled: false`.
    func radioAlert(enabled: Bool = true) -> some View {
        modifier(RadioAlert(enabled: enabled))
    }
}

private struct RadioAlert: ViewModifier {
    let enabled: Bool
    @Environment(Radio.self) private var radio

    func body(content: Content) -> some View {
        content.alert("Radio Stopped", isPresented: Binding {
            enabled && radio.errorMessage != nil
        } set: { shown in
            if !shown, enabled { radio.errorMessage = nil }
        }) {
            Button("OK") {}
        } message: {
            Text(radio.errorMessage ?? "")
        }
    }
}
