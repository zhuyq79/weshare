import SwiftUI
import WeShareKit

/// Navigation container for the signed-in experience.
struct BrowserRootView: View {
    @Environment(AppModel.self) private var model
    @Environment(TransferManager.self) private var transfers
    let session: AuthSession

    @State private var path: [String] = []
    @State private var roots: [RootInfo] = []
    @State private var loading = true
    @State private var error: UserError?
    @State private var showTransfers = false
    @State private var showServers = false

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if loading {
                    ProgressView("Loading…")
                } else if roots.count == 1, let only = roots.first {
                    FolderView(path: only.logicalPath, canWriteHint: only.canWrite)
                } else {
                    RootsView(roots: roots)
                }
            }
            .navigationDestination(for: String.self) { folder in
                FolderView(path: folder, canWriteHint: nil)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showTransfers = true
                    } label: {
                        Label("Transfers", systemImage: transfers.activeCount > 0 ? "arrow.up.arrow.down.circle.fill" : "arrow.up.arrow.down.circle")
                            .overlay(alignment: .topTrailing) {
                                if transfers.activeCount > 0 {
                                    Text("\(transfers.activeCount)")
                                        .font(.caption2.bold())
                                        .padding(.horizontal, 4)
                                        .background(Color.red, in: Capsule())
                                        .foregroundStyle(.white)
                                        .offset(x: 8, y: -6)
                                }
                            }
                    }
                }
                ToolbarItem(placement: accountPlacement) {
                    Menu {
                        Section(session.username ?? "") {
                            Label(session.server.name, systemImage: session.server.isSecure ? "lock.fill" : "lock.open")
                        }
                        Button("Switch server…") { showServers = true }
                        Button("Sign Out", role: .destructive) {
                            Task { await model.signOut() }
                        }
                    } label: {
                        Label("Account", systemImage: "person.crop.circle")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            TransferProgressBar { showTransfers = true }
        }
        .task { await loadRoots() }
        .sheet(isPresented: $showTransfers) {
            TransfersView()
                .environment(transfers)
                #if os(macOS)
                .frame(minWidth: 480, minHeight: 360)
                #endif
        }
        .sheet(isPresented: $showServers) {
            ServerSetupView().environment(model)
        }
        .errorAlert($error)
    }

    private var accountPlacement: ToolbarItemPlacement {
        #if os(iOS)
        return .topBarLeading
        #else
        return .automatic
        #endif
    }

    private func loadRoots() async {
        loading = true
        defer { loading = false }
        do {
            roots = try await session.loadRoots()
        } catch {
            if (error as? APIError) != .notAuthenticated {
                self.error = UserError(error)
            }
        }
    }
}

struct RootsView: View {
    let roots: [RootInfo]

    var body: some View {
        List(roots) { root in
            NavigationLink(value: root.logicalPath) {
                Label {
                    VStack(alignment: .leading) {
                        Text(root.logicalPath == "/" ? "All files" : root.logicalPath)
                        Text(root.canWrite ? "Read & write" : "Read only")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: "folder.fill")
                }
            }
        }
        .navigationTitle("Shared folders")
        .overlay {
            if roots.isEmpty {
                ContentUnavailableView("No folders shared with you", systemImage: "folder.badge.questionmark",
                                       description: Text("Ask the server administrator to grant access to a folder."))
            }
        }
    }
}
