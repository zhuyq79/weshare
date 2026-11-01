import SwiftUI
import UniformTypeIdentifiers
import WeShareKit

struct FolderView: View {
    @Environment(AppModel.self) private var model
    @Environment(TransferManager.self) private var transfers

    @State private var vm: FolderViewModel
    @AppStorage("folderLayout") private var layoutRaw = Layout.grid.rawValue
    @State private var sheet: Sheet?
    @State private var pendingDelete: FileEntry?
    @State private var uploads = UploadCoordinator()
    @State private var saver = SaveCoordinator()
    @State private var reloadTask: Task<Void, Never>?

    enum Layout: String { case grid, list }

    enum Sheet: Identifiable {
        case newFolder
        case rename(FileEntry)
        case move(FileEntry)
        case preview(FileEntry)

        var id: String {
            switch self {
            case .newFolder: return "new"
            case .rename(let e): return "rename:\(e.path)"
            case .move(let e): return "move:\(e.path)"
            case .preview(let e): return "preview:\(e.path)"
            }
        }
    }

    init(path: String, canWriteHint: Bool?) {
        // The session is guaranteed by RootView before this view appears.
        let client = AppModel.currentClient()
        _vm = State(initialValue: FolderViewModel(path: path, client: client, canWriteHint: canWriteHint))
    }

    private var layout: Layout { Layout(rawValue: layoutRaw) ?? .grid }

    var body: some View {
        content
            .navigationTitle(vm.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { toolbarContent }
            .task { if !vm.loadedOnce { await vm.load() } }
            .refreshable { await vm.load() }
            .onReceive(NotificationCenter.default.publisher(for: .weshareFolderDidChange)) { note in
                guard note.userInfo?["path"] as? String == vm.path else { return }
                scheduleReload()
            }
            .onDisappear { reloadTask?.cancel(); reloadTask = nil }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .newFolder:
                    NameSheet(title: "New Folder", initial: "", confirm: "Create") { name in
                        await vm.createFolder(named: name)
                    }
                case .rename(let entry):
                    NameSheet(title: "Rename", initial: entry.name, confirm: "Rename") { name in
                        await vm.rename(entry, to: name)
                    }
                case .move(let entry):
                    FolderPickerSheet(entry: entry, startAt: FolderViewModel.parent(of: entry.path)) { destination in
                        await vm.move(entry, toFolder: destination)
                    }
                case .preview(let entry):
                    PreviewSheet(entry: entry, siblings: vm.files.filter(\.isMedia))
                }
            }
            .confirmationDialog(
                "Delete \(pendingDelete?.name ?? "")?",
                isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    if let e = pendingDelete { Task { await vm.delete(e) } }
                    pendingDelete = nil
                }
            } message: {
                if pendingDelete?.isDirectory == true {
                    Text("The folder and everything inside it will be removed from the server.")
                } else {
                    Text("The file will be removed from the server.")
                }
            }
            .errorAlert($vm.error)
            .errorAlert($uploads.error)
            .errorAlert($saver.error)
            .uploadPickers(uploads) { requests in
                transfers.enqueueUploads(requests, to: vm.path)
            }
            .savePresenters(saver)
            #if os(macOS)
            .dropDestination(for: URL.self) { urls, _ in
                guard vm.canWrite else { return false }
                transfers.enqueueUploads(UploadCoordinator.requests(fromFileURLs: urls), to: vm.path)
                return true
            }
            #endif
    }

    /// Uploads post a change notification per completed file. During a bulk
    /// upload that is several per second, each of which would re-list a folder
    /// that keeps growing; coalesce them into one reload every second or so.
    private func scheduleReload() {
        guard reloadTask == nil else { return }
        reloadTask = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { await vm.load() }
            reloadTask = nil
        }
    }

    @ViewBuilder
    private var content: some View {
        if vm.loading && !vm.loadedOnce {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.entries.isEmpty && vm.loadedOnce {
            ContentUnavailableView {
                Label("Empty folder", systemImage: "folder")
            } description: {
                Text(vm.canWrite ? "Upload photos or create a folder using the toolbar." : "Nothing here yet.")
            }
        } else if layout == .grid {
            gridContent
        } else {
            listContent
        }
    }

    private var gridContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110, maximum: 160), spacing: 8)], spacing: 8) {
                ForEach(vm.entries) { entry in
                    cell(entry)
                }
            }
            .padding(8)
        }
    }

    private var listContent: some View {
        List(vm.entries) { entry in
            row(entry)
        }
        #if os(macOS)
        .listStyle(.inset)
        #endif
    }

    @ViewBuilder
    private func cell(_ entry: FileEntry) -> some View {
        if entry.isDirectory {
            NavigationLink(value: entry.path) {
                EntryGridCell(entry: entry, thumbnailSize: model.gridThumbnailSize)
            }
            .buttonStyle(.plain)
            .contextMenu { contextMenu(entry) }
        } else {
            Button { open(entry) } label: {
                EntryGridCell(entry: entry, thumbnailSize: model.gridThumbnailSize)
            }
            .buttonStyle(.plain)
            .contextMenu { contextMenu(entry) }
        }
    }

    @ViewBuilder
    private func row(_ entry: FileEntry) -> some View {
        if entry.isDirectory {
            NavigationLink(value: entry.path) {
                EntryRow(entry: entry)
            }
            .contextMenu { contextMenu(entry) }
        } else {
            Button { open(entry) } label: {
                EntryRow(entry: entry)
            }
            .buttonStyle(.plain)
            .contextMenu { contextMenu(entry) }
            .swipeActions(edge: .trailing) {
                if vm.canWrite {
                    Button(role: .destructive) { pendingDelete = entry } label: { Label("Delete", systemImage: "trash") }
                }
                Button { saver.save(entry, transfers: transfers) } label: { Label("Save", systemImage: "square.and.arrow.down") }
                    .tint(.blue)
            }
        }
    }

    @ViewBuilder
    private func contextMenu(_ entry: FileEntry) -> some View {
        if !entry.isDirectory {
            Button { open(entry) } label: { Label(entry.isMedia ? "Preview" : "Open", systemImage: "eye") }
            Button { saver.save(entry, transfers: transfers) } label: {
                Label(entry.isMedia ? "Save to Photos" : "Download", systemImage: "square.and.arrow.down")
            }
            #if os(macOS)
            if entry.isMedia {
                Button { saver.saveAs(entry, transfers: transfers) } label: { Label("Save As…", systemImage: "folder") }
            }
            #endif
        }
        if vm.canWrite {
            Divider()
            Button { sheet = .rename(entry) } label: { Label("Rename", systemImage: "pencil") }
            Button { sheet = .move(entry) } label: { Label("Move to…", systemImage: "folder.badge.gearshape") }
            Button(role: .destructive) { pendingDelete = entry } label: { Label("Delete", systemImage: "trash") }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if vm.canWrite {
                Menu {
                    Button { uploads.pickPhotos() } label: { Label("From Photos…", systemImage: "photo.on.rectangle") }
                    Button { uploads.pickFiles() } label: { Label("From Files…", systemImage: "doc") }
                    Divider()
                    Button { sheet = .newFolder } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                } label: {
                    Label("Add", systemImage: "plus")
                }
            }
            Button {
                layoutRaw = (layout == .grid ? Layout.list : .grid).rawValue
            } label: {
                Label(layout == .grid ? "List" : "Grid", systemImage: layout == .grid ? "list.bullet" : "square.grid.2x2")
            }
        }
    }

    private func open(_ entry: FileEntry) {
        if entry.isMedia {
            sheet = .preview(entry)
        } else {
            saver.save(entry, transfers: transfers)
        }
    }
}

// MARK: - Cells

struct EntryGridCell: View {
    let entry: FileEntry
    let thumbnailSize: Int

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                if entry.type == .image {
                    ThumbnailView(entry: entry, size: thumbnailSize)
                } else {
                    Rectangle().fill(.quaternary)
                    Image(systemName: EntryIcon.name(for: entry))
                        .font(.system(size: 34))
                        .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(entry.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .contentShape(Rectangle())
    }
}

struct EntryRow: View {
    let entry: FileEntry

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if entry.type == .image {
                    ThumbnailView(entry: entry, size: 256)
                } else {
                    Image(systemName: EntryIcon.name(for: entry))
                        .font(.title2)
                        .foregroundStyle(entry.isDirectory ? Color.accentColor : .secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary.opacity(entry.isDirectory ? 0 : 1))
                }
            }
            .frame(width: 44, height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name).lineLimit(1)
                Text(entry.isDirectory ? "Folder" : "\(Format.bytes(entry.size)) · \(Format.date(entry.modified))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
        }
        .contentShape(Rectangle())
    }
}

// MARK: - Sheets

struct NameSheet: View {
    let title: String
    let initial: String
    let confirm: String
    let action: (String) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var busy = false
    @FocusState private var focused: Bool

    private var violation: FilenameRules.Violation? {
        name.isEmpty ? nil : FilenameRules.validate(name)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                    .focused($focused)
                    .onSubmit { submit() }
                    .autocorrectionDisabled()
                if let v = violation {
                    Text(v.localizedDescription).foregroundStyle(.red).font(.callout)
                }
            }
            .formStyle(.grouped)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(confirm) { submit() }
                        .disabled(busy || name.trimmingCharacters(in: .whitespaces).isEmpty || violation != nil)
                }
            }
            .onAppear { name = initial; focused = true }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 160)
        #endif
    }

    private func submit() {
        guard !busy, violation == nil else { return }
        busy = true
        Task {
            await action(name)
            dismiss()
        }
    }
}

/// Browse folders to pick a move destination.
struct FolderPickerSheet: View {
    let entry: FileEntry
    let startAt: String
    let action: (String) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var current: String
    @State private var folders: [FileEntry] = []
    @State private var loading = false
    @State private var error: UserError?

    init(entry: FileEntry, startAt: String, action: @escaping (String) async -> Void) {
        self.entry = entry
        self.startAt = startAt
        self.action = action
        _current = State(initialValue: startAt)
    }

    var body: some View {
        NavigationStack {
            List {
                if current != "/" {
                    Button {
                        current = FolderViewModel.parent(of: current)
                    } label: {
                        Label("Up to \(FolderViewModel.parent(of: current))", systemImage: "arrow.up.doc")
                    }
                }
                ForEach(folders) { f in
                    Button { current = f.path } label: {
                        Label(f.name, systemImage: "folder")
                    }
                    .disabled(f.path == entry.path)
                }
                if folders.isEmpty && !loading {
                    Text("No subfolders").foregroundStyle(.secondary)
                }
            }
            .overlay { if loading { ProgressView() } }
            .navigationTitle(current == "/" ? "All files" : (current as NSString).lastPathComponent)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move Here") {
                        Task { await action(current); dismiss() }
                    }
                    .disabled(current == FolderViewModel.parent(of: entry.path) || current.hasPrefix(entry.path + "/") || current == entry.path)
                }
            }
            .task(id: current) { await load() }
            .errorAlert($error)
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let listing = try await AppModel.currentClient().list(path: current)
            folders = listing.entries.filter(\.isDirectory)
        } catch {
            if current != "/" {
                // Probably no grant at this level; drop to the entry's own folder.
                current = FolderViewModel.parent(of: entry.path)
            } else {
                self.error = UserError(error)
            }
        }
    }
}
