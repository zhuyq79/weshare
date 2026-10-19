import SwiftUI
import WeShareKit

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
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
