import SwiftUI

/// Shown until there's a folder to play from.
struct WelcomeView: View {
    @State private var isChoosing = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(Color.highlight)
                .padding(.bottom, 6)
            Text("Choose Your Music Folder")
                .font(.system(size: 24, weight: .bold))
            Text("Pick a folder in iCloud Drive. Each folder inside it gets its own tab, and changes you make on your Mac show up here.")
                .font(.system(size: 16))
                .foregroundStyle(Color.subdued)
            Button {
                isChoosing = true
            } label: {
                Text("Choose Folder")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color(light: .white, dark: .black))
                    .padding(.horizontal, 28)
                    .frame(minHeight: 50)
                    .background(Capsule().fill(Color.highlight))
            }
            .buttonStyle(.plain)
            .padding(.top, 14)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 36)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .folderChooser(isPresented: $isChoosing)
    }
}

/// The folders the library is made of.
struct FoldersSheet: View {
    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var isChoosing = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(library.roots) { root in
                        FolderRow(root: root)
                            .swipeActions {
                                Button("Remove", role: .destructive) { library.removeFolder(root.id) }
                            }
                    }
                    Button("Add Folder", systemImage: "plus") { isChoosing = true }
                } footer: {
                    Text("Each folder directly inside these gets its own tab. Removing one here leaves its files in iCloud Drive.")
                }
                Section {
                    Button("Look for Changes", systemImage: "arrow.clockwise") {
                        Task { await library.refresh() }
                    }
                    .disabled(library.isRefreshing || library.roots.isEmpty)
                }
            }
            .navigationTitle("Music Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark") { dismiss() }
                }
            }
            .folderChooser(isPresented: $isChoosing)
        }
    }
}

private struct FolderRow: View {
    let root: Library.Root
    @Environment(Library.self) private var library

    var body: some View {
        let isUnavailable = library.unavailable.contains(root.id)
        HStack(spacing: 14) {
            Image(systemName: isUnavailable ? "exclamationmark.triangle.fill" : "folder.fill")
                .font(.system(size: 20))
                .foregroundStyle(isUnavailable ? .orange : Color.highlight)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(root.name).font(.body.weight(.semibold))
                Text(isUnavailable ? "Can’t be opened. If it was moved or deleted, remove it and add it again." : "\(count) tracks")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 0)
            Menu {
                Button("Remove from Library", systemImage: "minus.circle", role: .destructive) { library.removeFolder(root.id) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("Options for \(root.name)")
        }
    }

    private var count: Int { library.tracks.count { $0.folder?.root == root.id } }
}

private extension View {
    func folderChooser(isPresented: Binding<Bool>) -> some View {
        modifier(FolderChooser(isPresented: isPresented))
    }
}

private struct FolderChooser: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(Library.self) private var library
    @State private var message: String?

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: [.folder]) { result in
                do {
                    try library.addFolder(result.get())
                } catch {
                    message = error.localizedDescription
                }
            }
            .alert("Couldn’t Add Folder", isPresented: Binding { message != nil } set: { if !$0 { message = nil } }) {
                Button("OK") {}
            } message: {
                Text(message ?? "")
            }
    }
}
