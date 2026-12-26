import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @Environment(LibraryStore.self) private var library
    @State private var renaming: UUID?
    @State private var draftName = ""
    /// Expanded collections and folders, one key per line.
    @AppStorage("sidebarExpanded") private var expandedKeys = ""
    @FocusState private var listFocused: Bool
    @FocusState private var renameFocused: Bool

    var body: some View {
        @Bindable var library = library
        List(selection: $library.selection) {
            Section("Library") {
                Self.label("Favorites", systemImage: "star", isBold: library.selection == .favorites)
                    .tag(SidebarItem.favorites)
            }
            Section("Collections") {
                ForEach(library.collections) { collection in
                    let tree = library.folderTrees[collection.id] ?? []
                    if tree.isEmpty {
                        collectionRow(collection)
                    } else {
                        DisclosureGroup(isExpanded: expansion(collection.id.uuidString)) {
                            folderRows(tree, in: collection.id)
                        } label: {
                            collectionRow(collection)
                        }
                    }
                }
            }
        }
        .focused($listFocused)
        // Clicking an already selected row must also take focus back from
        // the AppKit song table; a selection-change handler misses that case.
        .simultaneousGesture(TapGesture().onEnded {
            if renaming == nil { listFocused = true }
        })
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if library.isLoadingMetadata {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
        // Dropping outside a collection or folder row makes new collections.
        // Avoid `.onInsert` on the ForEach above: macOS SwiftUI's
        // OutlineListCoordinator crashes (index -1 out of bounds) when
        // performing a drop insertion on a List containing a collapsed
        // DisclosureGroup.
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            Task { await library.addCollections(from: await Self.fileURLs(providers)) }
            return true
        }
    }

    /// File URLs from a drag, read via NSItemProvider (Finder supplies them as
    /// file-URL data).
    static func fileURLs(_ providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            let url = await withCheckedContinuation { continuation in
                _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
            }
            if let url, url.isFileURL { urls.append(url.standardizedFileURL) }
        }
        return urls
    }

    /// The sidebar's label style overrides weights on the Label itself,
    /// so we apply font weight directly to the Text.
    private static func label(_ title: String, systemImage: String, isBold: Bool = false) -> some View {
        Label {
            Text(title).fontWeight(isBold ? .bold : .regular)
        } icon: {
            Image(systemName: systemImage)
        }
    }

    private func collectionRow(_ collection: LibraryCollection) -> some View {
        row(collection)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .tag(SidebarItem.collection(collection.id))
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in addDrop(providers, to: collection.id) }
            .contextMenu { menu(for: collection) }
    }

    /// A collection's subfolders, each opening onto its own.
    private func folderRows(_ nodes: [FolderNode], in id: UUID) -> AnyView {
        AnyView(ForEach(nodes) { node in
            if node.children.isEmpty {
                folderRow(node, in: id)
            } else {
                DisclosureGroup(isExpanded: expansion(id.uuidString + node.path)) {
                    folderRows(node.children, in: id)
                } label: {
                    folderRow(node, in: id)
                }
            }
        })
    }

    private func folderRow(_ node: FolderNode, in id: UUID) -> some View {
        let item = SidebarItem.folder(id, node.path)
        return Self.label(node.name, systemImage: "folder", isBold: library.selection == item)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .tag(item)
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in addDrop(providers, to: id) }
            .contextMenu {
                Button("Show in Finder") { library.revealInFinder([node.path]) }
                Divider()
                Button("Remove from Collection", role: .destructive) {
                    library.remove(Set(library.collection(id)?.items(in: node.path) ?? []), from: id)
                }
            }
    }

    /// Dropping onto a collection, or a folder in it, adds to the collection.
    private func addDrop(_ providers: [NSItemProvider], to id: UUID) -> Bool {
        Task { await library.add(await Self.fileURLs(providers), to: id) }
        return true
    }

    private func expansion(_ key: String) -> Binding<Bool> {
        Binding {
            expandedKeys.split(separator: "\n").contains { $0 == key }
        } set: { isExpanded in
            var keys = Set(expandedKeys.split(separator: "\n").map(String.init))
            if isExpanded { keys.insert(key) } else { keys.remove(key) }
            expandedKeys = keys.sorted().joined(separator: "\n")
        }
    }

    @ViewBuilder
    private func row(_ collection: LibraryCollection) -> some View {
        if renaming == collection.id {
            Label {
                TextField("Name", text: $draftName)
                    .textFieldStyle(.plain)
                    .focused($renameFocused)
                    .onSubmit { commitRename() }
                    .onExitCommand { renaming = nil }
                    .onChange(of: renameFocused) { if !renameFocused { commitRename() } }
            } icon: {
                Image(systemName: "folder")
            }
        } else {
            Self.label(
                collection.name,
                systemImage: "folder",
                isBold: library.selection == .collection(collection.id)
            )
        }
    }

    @ViewBuilder
    private func menu(for collection: LibraryCollection) -> some View {
        Button("Rename") {
            draftName = collection.name
            renaming = collection.id
            renameFocused = true
        }
        if !collection.folders.isEmpty {
            Button("Show in Finder") { library.revealInFinder(collection.folders) }
        }
        Button("Refresh") { Task { await library.refresh() } }
        Divider()
        Button("Remove Collection", role: .destructive) { library.deleteCollection(collection.id) }
    }

    private func commitRename() {
        if let id = renaming { library.rename(id, to: draftName) }
        renaming = nil
    }
}
