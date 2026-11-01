import SwiftUI
import WeShareKit

struct RootView: View {
    @Environment(AppModel.self) private var model
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    #endif

    var body: some View {
        content
            #if os(iOS)
            // A bulk upload runs far longer than the auto-lock timer. Locking
            // sends the app to the background, where iOS suspends and then
            // terminates it; keep the screen on while anything is transferring.
            .onChange(of: model.transfers.activeCount > 0, initial: true) { _, busy in
                UIApplication.shared.isIdleTimerDisabled = busy
            }
            .onChange(of: scenePhase) { _, phase in
                switch phase {
                case .background: enterBackground()
                case .active: becomeActive()
                default: break
                }
            }
            #endif
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .noServer:
            ServerSetupView()
        case .signedOut:
            if let session = model.session {
                LoginView(session: session)
            }
        case .browsing:
            if let session = model.session {
                BrowserRootView(session: session)
                    .id(session.server.id)
            }
        }
    }

    #if os(iOS)
    /// Stop starting uploads and use the ~30 s of background time to let the
    /// in-flight ones finish. If time runs out first, they are re-queued so
    /// they restart cleanly rather than failing halfway.
    private func enterBackground() {
        let transfers = model.transfers
        guard transfers.activeCount > 0 else { return }
        transfers.holdQueue()
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "weshare.transfers") {
            MainActor.assumeIsolated {
                transfers.suspendRunningUploads()
                endBackgroundTask()
            }
        }
    }

    private func becomeActive() {
        endBackgroundTask()
        model.transfers.resumeQueue()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
    #endif
}

// MARK: - Shared helpers

enum Format {
    static func bytes(_ n: Int64?) -> String {
        guard let n else { return "" }
        return ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func date(_ s: String) -> String {
        guard let d = ISO8601.parse(s) else { return s }
        return d.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Alert-friendly error wrapper.
struct UserError: Identifiable {
    let id = UUID()
    let message: String
    init(_ error: Error) { message = error.localizedDescription }
    init(_ message: String) { self.message = message }
}

extension View {
    func errorAlert(_ error: Binding<UserError?>) -> some View {
        alert("Something went wrong", isPresented: Binding(get: { error.wrappedValue != nil }, set: { if !$0 { error.wrappedValue = nil } })) {
            Button("OK", role: .cancel) { error.wrappedValue = nil }
        } message: {
            Text(error.wrappedValue?.message ?? "")
        }
    }
}
