import AppKit
import SwiftUI

/// The player bar that floats over the bottom of the song list, modeled on
/// Apple Music's: transport controls, then artwork with title and a scrolling
/// artist/album line over a thin progress bar, then favorite and more — all
/// in one glass capsule.
struct NowPlayingLCD: View {
    @Environment(PlayerEngine.self) private var player
    @Environment(LibraryStore.self) private var library
    @Environment(ResolverPluginManager.self) private var sources
    @Environment(RadioCoordinator.self) private var radio
    @Environment(AppState.self) private var ui
    @State private var hovering = false
    @State private var hoveringArt = false
    @State private var showingUpNext = false
    /// Narrow windows drop shuffle, repeat and the more menu.
    @State private var isCompact = false

    var body: some View {
        HStack(spacing: 10) {
            TransportControls(style: .toolbar, showsModes: !isCompact)
            nowPlaying
                .frame(maxWidth: .infinity)
            accessories
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .frame(maxWidth: 760)
        .frame(height: 54)
        // Only the threshold: the width changes on every frame while the
        // sidebar slides, and redoing the bar each time drops frames.
        .onGeometryChange(for: Bool.self) { $0.size.width < 470 } action: { isCompact = $0 }
        // Song rows scroll underneath, so back the glass with a thick
        // material to keep the text over it readable.
        .background(.thickMaterial, in: .capsule)
        .glassEffect(.regular, in: .capsule)
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .onHover { hovering = $0 }
    }

    // MARK: Now playing

    private var statusLine: (text: String, loading: Bool)? {
        switch radio.phase {
        case .analyzing(let count):
            let label = count == 1 ? "Analyzing song…" : "Analyzing \(count) songs…"
            return (label, true)
        case .failed(let message):
            return (message, false)
        case .inactive, .active, .refilling:
            if let text = player.loadState.statusText {
                return (text, player.loadState.isLoading)
            }
            return nil
        }
    }

    private var nowPlaying: some View {
        let track = player.currentTrack
        return HStack(spacing: 10) {
            artwork
            // The progress bar sits under the text, starting where the title does.
            VStack(alignment: .leading, spacing: 1) {
                Text(track?.title ?? "Not Playing")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(track == nil ? .secondary : .primary)
                    .lineLimit(1)
                if let status = statusLine, !hovering || track == nil {
                    HStack(spacing: 5) {
                        if status.loading {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                                .frame(width: 11, height: 11)
                        }
                        Text(status.text)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else if track != nil {
                    if hovering {
                        TimeLabels()
                    } else {
                        MarqueeText(text: track?.subtitle ?? "", isActive: player.isPlaying)
                    }
                }
                ThinSlider(
                    value: player.duration > 0 ? player.currentTime / player.duration : 0,
                    thickness: 3, activeThickness: 5
                ) { _ in } onCommit: { player.seek(to: $0 * player.duration) }
                    .frame(height: 6)
                    .padding(.top, 2)
                    .disabled(track == nil)
            }
        }
    }

    private var artwork: some View {
        Button {
            ui.toggleMode()
        } label: {
            ArtworkView(path: player.currentPath, maxPixel: 96, cornerRadius: 4)
                .frame(width: 38, height: 38)
                .overlay {
                    if hoveringArt && player.currentPath != nil {
                        RoundedRectangle(cornerRadius: 4)
                            .fill(.black.opacity(0.4))
                            .overlay {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.white)
                            }
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { hoveringArt = $0 }
        .help("Show Player (⇧⌘F)")
    }

    // MARK: Accessories

    private var accessories: some View {
        HStack(spacing: 2) {
            radioButton
            upNextButton
            lyricsButton
            if let path = player.currentPath, RemoteTrackID.isRemote(path) {
                downloadButton(for: path)
            } else {
                FavoriteButton(path: player.currentPath, size: Self.iconSize, weight: Self.iconWeight)
            }
            if !isCompact { moreMenu }
        }
    }

    private var radioButton: some View {
        Button {
            radio.toggleFromNowPlaying()
        } label: {
            accessoryIcon("dot.radiowaves.left.and.right")
                .foregroundStyle(radio.isActive ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .buttonStyle(PressableStyle())
        .disabled(!radio.canStartFromCurrentContext)
        .help(radioButtonHelp)
    }

    private var radioButtonHelp: String {
        if radio.isActive { return "Stop Radio" }
        if let track = player.currentTrack {
            if track.isBook || ChapterID.parse(track.path) != nil {
                return "Radio isn't available for audiobooks"
            }
            return "Start Radio from \"\(track.title)\""
        }
        return "Start Radio"
    }

    @ViewBuilder
    private func downloadButton(for remoteID: String) -> some View {
        let state = radio.downloader.state(for: remoteID)
        let folderName = radio.currentDownloadFolderName
        let canDownload = radio.canDownloadToCurrentFolder(remoteID)

        switch state {
        case .downloading:
            ProgressView()
                .controlSize(.small)
                .frame(width: Self.iconSize * 2, height: Self.iconSize * 2)
                .help(folderName.map { "Downloading to \"\($0)\"…" } ?? "Downloading…")
        case .downloaded(let fileURL):
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            } label: {
                accessoryIcon("checkmark.circle.fill")
                    .foregroundStyle(.tint)
            }
            .buttonStyle(PressableStyle())
            .help("Saved to \"\(fileURL.deletingLastPathComponent().lastPathComponent)\" — Click to show in Finder")
        case .failed(let message):
            Button {
                radio.downloadToCurrentFolder(remoteID)
            } label: {
                accessoryIcon("exclamationmark.arrow.circlepath")
                    .foregroundStyle(.orange)
            }
            .buttonStyle(PressableStyle())
            .disabled(!canDownload)
            .help("Download failed: \(message) — Click to retry")
        case .idle:
            Button {
                radio.downloadToCurrentFolder(remoteID)
            } label: {
                accessoryIcon("arrow.down.circle")
                    .foregroundStyle(.primary)
            }
            .buttonStyle(PressableStyle())
            .disabled(!canDownload)
            .help(
                canDownload
                    ? (folderName.map { "Download to \"\($0)\"" } ?? "Download to Current Folder")
                    : ((library.remoteMeta(for: remoteID)?.isPreview == true || library.remoteMeta(for: remoteID)?.resolverID == ITunesPreviewResolver.resolverID)
                        ? "Preview clips cannot be downloaded"
                        : "Select a folder or collection to download")
            )
        }
    }

    private var upNextButton: some View {
        Button {
            showingUpNext.toggle()
        } label: {
            accessoryIcon("list.bullet")
                .foregroundStyle(showingUpNext ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .buttonStyle(PressableStyle())
        .help(radio.isActive ? "Radio Queue" : "Up Next")
        .popover(isPresented: $showingUpNext, arrowEdge: .top) { UpNextView() }
    }

    private var lyricsButton: some View {
        let shown = !ui.isLyricsSidebarCollapsed
        return Button {
            ui.toggleLyricsSidebar()
        } label: {
            accessoryIcon(shown ? "quote.bubble.fill" : "quote.bubble")
                .foregroundStyle(shown ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
        }
        .buttonStyle(PressableStyle())
        .help(shown ? "Hide Lyrics (⌘U)" : "Show Lyrics (⌘U)")
    }

    // Lyrics, star and more share one size and weight.
    private static let iconSize: CGFloat = 15
    private static let iconWeight: Font.Weight = .medium

    private func accessoryIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: Self.iconSize, weight: Self.iconWeight))
            .frame(width: Self.iconSize * 2, height: Self.iconSize * 2)
            .contentShape(.rect)
    }

    private var moreMenu: some View {
        MoreMenuButton(
            symbol: "ellipsis",
            iconSize: Self.iconSize,
            iconWeight: Self.iconWeight,
            help: "More"
        ) { [ui, player, library, sources, radio] in
            Self.buildMoreMenu(ui: ui, player: player, library: library, sources: sources, radio: radio)
        }
        .frame(width: Self.iconSize * 2, height: Self.iconSize * 2)
    }

    private static func buildMoreMenu(
        ui: AppState,
        player: PlayerEngine,
        library: LibraryStore,
        sources: ResolverPluginManager,
        radio: RadioCoordinator
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false

        menu.addItem(menuActionItem("Show Player") { ui.toggleMode() })

        if let path = player.currentPath {
            if RemoteTrackID.isRemote(path) {
                if case .downloaded(let url) = radio.downloader.state(for: path) {
                    menu.addItem(menuActionItem("Show Downloaded File in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    })
                } else if radio.canDownloadToCurrentFolder(path) {
                    let label = radio.currentDownloadFolderName.map { "Download to \"\($0)\"" } ?? "Download to Current Folder"
                    let isDownloading = radio.downloader.state(for: path) == .downloading
                    menu.addItem(menuActionItem(label, enabled: !isDownloading) {
                        radio.downloadToCurrentFolder(path)
                    })
                }
                if let url = player.currentRemoteMeta?.externalPageURL {
                    menu.addItem(menuActionItem("Open in Browser") {
                        NSWorkspace.shared.open(url)
                    })
                }
            } else {
                menu.addItem(menuActionItem("Show in Finder") {
                    library.revealInFinder([path])
                })
            }
        }

        menu.addItem(.separator())

        let speedMenu = NSMenu()
        speedMenu.autoenablesItems = false
        for rate in PlayerEngine.rates {
            speedMenu.addItem(menuActionItem(formatRate(rate), checked: player.rate == rate) {
                player.rate = rate
            })
        }
        let speedItem = NSMenuItem(title: "Playback Speed", action: nil, keyEquivalent: "")
        speedItem.submenu = speedMenu
        menu.addItem(speedItem)

        let sourceMenu = NSMenu()
        sourceMenu.autoenablesItems = false
        for source in sources.availableSources {
            sourceMenu.addItem(menuActionItem(source.name, checked: source.id == sources.selectedSourceID) {
                radio.switchSource(source.id)
            })
        }
        sourceMenu.addItem(.separator())
        sourceMenu.addItem(menuActionItem("Settings…") {
            if let item = NSApp.mainMenu?.items.first?.submenu?.items.first(where: { $0.keyEquivalent == "," }),
               let action = item.action {
                NSApp.sendAction(action, to: item.target, from: item)
            } else {
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
        })
        let sourceItem = NSMenuItem(title: "Radio Source", action: nil, keyEquivalent: "")
        sourceItem.submenu = sourceMenu
        menu.addItem(sourceItem)

        if radio.isActive {
            menu.addItem(menuActionItem("Stop Radio") { radio.stop() })
        }

        if let path = player.currentPath, !RemoteTrackID.isRemote(path) {
            menu.addItem(.separator())
            menu.addItem(menuActionItem("Get Info") { ui.infoPath = path })
        }

        return menu
    }

    private static func menuActionItem(
        _ title: String,
        checked: Bool = false,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> NSMenuItem {
        let target = ClosureMenuTarget(action)
        let item = NSMenuItem(title: title, action: #selector(ClosureMenuTarget.invoke), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        item.state = checked ? .on : .off
        item.isEnabled = enabled
        return item
    }
}

/// Keeps a menu item's action closure alive via `representedObject`.
private final class ClosureMenuTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invoke() { action() }
}

/// AppKit button that pops up a native `NSMenu` on click so submenus remain
/// interactive even while SwiftUI re-renders playback progress underneath.
private struct MoreMenuButton: NSViewRepresentable {
    let symbol: String
    let iconSize: CGFloat
    let iconWeight: Font.Weight
    let help: String
    let buildMenu: () -> NSMenu

    func makeCoordinator() -> Coordinator { Coordinator(buildMenu: buildMenu) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .inline
        button.imagePosition = .imageOnly
        button.toolTip = help
        button.target = context.coordinator
        button.action = #selector(Coordinator.clicked(_:))
        button.contentTintColor = .labelColor
        let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: Self.nsWeight(iconWeight))
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: help)?.withSymbolConfiguration(config)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.buildMenu = buildMenu
        button.toolTip = help
    }

    private static func nsWeight(_ weight: Font.Weight) -> NSFont.Weight {
        switch weight {
        case .semibold: .semibold
        case .bold: .bold
        case .medium: .medium
        default: .regular
        }
    }

    final class Coordinator: NSObject {
        var buildMenu: () -> NSMenu
        init(buildMenu: @escaping () -> NSMenu) { self.buildMenu = buildMenu }

        @objc func clicked(_ sender: NSButton) {
            let menu = buildMenu()
            menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
        }
    }
}

/// Elapsed and remaining time, shown in place of the artist line on hover.
private struct TimeLabels: View {
    @Environment(PlayerEngine.self) private var player

    var body: some View {
        HStack {
            Text(formatTime(player.currentTime))
            Spacer()
            Text(formatTime(-(player.duration - player.currentTime)))
        }
        .font(.system(size: 11, weight: .medium).monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

/// A single line that scrolls sideways when it doesn't fit, resting at the
/// start between passes. Scrolls only while `isActive` (e.g. playing).
///
/// Drawn by AppKit and moved with a Core Animation layer animation, which runs
/// in the render server: animating the offset in SwiftUI redrew the glass
/// player every frame and cost ~20% CPU.
struct MarqueeText: NSViewRepresentable {
    let text: String
    var isActive = true
    var font: NSFont = .systemFont(ofSize: 12)
    var color: NSColor = .secondaryLabelColor

    func makeNSView(context: Context) -> MarqueeView { MarqueeView() }

    func updateNSView(_ view: MarqueeView, context: Context) {
        view.configure(text: text, font: font, color: color, active: isActive)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarqueeView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 100, height: ceil(font.ascender - font.descender + font.leading) + 1)
    }
}

final class MarqueeView: NSView {
    // Plain layers rather than subviews: AppKit manages views' backing layers
    // and doesn't play well with animations added to them.
    private let strip = CALayer()
    private let first = CATextLayer()
    private let second = CATextLayer()
    private let fade = CAGradientLayer()
    private var text = ""
    private var font: NSFont = .systemFont(ofSize: 12)
    private var color: NSColor = .secondaryLabelColor
    private var active = false
    private var animatedDistance: CGFloat = 0

    private let gap: CGFloat = 36
    private let speed: Double = 28
    private let pause: Double = 2.5

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.addSublayer(strip)
        for label in [first, second] {
            label.truncationMode = .none
            label.isWrapped = false
            strip.addSublayer(label)
        }
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        fade.locations = [0, 0.04, 0.92, 1]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    func configure(text: String, font: NSFont, color: NSColor, active: Bool) {
        guard text != self.text || font != self.font || color != self.color || active != self.active else { return }
        self.text = text
        self.font = font
        self.color = color
        self.active = active
        needsLayout = true
        needsDisplay = true
    }

    /// Colors resolve against the current appearance, so restyle here.
    override func updateLayer() {
        var attributes: [NSAttributedString.Key: Any] = [.font: font]
        effectiveAppearance.performAsCurrentDrawingAppearance {
            attributes[.foregroundColor] = color.cgColor
        }
        let string = NSAttributedString(string: text, attributes: attributes)
        let scale = window?.backingScaleFactor ?? 2
        for label in [first, second] {
            label.string = string
            label.contentsScale = scale
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        let height = bounds.height
        let overflows = textWidth > bounds.width + 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        first.frame = CGRect(x: 0, y: 0, width: textWidth + 2, height: height)
        second.frame = CGRect(x: textWidth + gap, y: 0, width: textWidth + 2, height: height)
        second.isHidden = !overflows
        strip.frame = CGRect(x: 0, y: 0, width: textWidth * 2 + gap + 2, height: height)
        fade.frame = bounds
        layer?.mask = overflows ? fade : nil
        CATransaction.commit()

        let distance = overflows && active ? textWidth + gap : 0
        if distance == animatedDistance && (distance == 0 || strip.animation(forKey: "marquee") != nil) { return }
        animatedDistance = distance
        strip.removeAnimation(forKey: "marquee")
        guard distance > 0 else { return }

        // Rest, then glide one copy's width left so the second copy lands where
        // the first began; the loop restarts seamlessly from there.
        let travel = Double(distance) / speed
        let animation = CAKeyframeAnimation(keyPath: "position.x")
        let start = strip.position.x
        animation.values = [start, start, start - distance].map { NSNumber(value: Double($0)) }
        animation.keyTimes = [0, NSNumber(value: pause / (pause + travel)), 1]
        animation.duration = pause + travel
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        strip.add(animation, forKey: "marquee")
    }
}
