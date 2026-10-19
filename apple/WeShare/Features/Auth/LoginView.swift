import SwiftUI
import WeShareKit

struct LoginView: View {
    @Environment(AppModel.self) private var model
    let session: AuthSession

    @State private var username = ""
    @State private var password = ""
    @State private var busy = false
    @State private var message: String?
    @State private var showServers = false
    @FocusState private var focus: Field?

    private enum Field { case user, pass }

    var body: some View {
        VStack(spacing: 24) {
            Spacer(minLength: 0)
            VStack(spacing: 6) {
                Image(systemName: "externaldrive.connected.to.line.below")
                    .font(.system(size: 44))
                    .foregroundStyle(.tint)
                Text(session.server.name).font(.title2.bold())
                HStack(spacing: 4) {
                    Image(systemName: session.server.isSecure ? "lock.fill" : "lock.open")
                    Text(session.server.displayAddress)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            VStack(spacing: 12) {
                TextField("Username", text: $username)
                    .textContentType(.username)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused($focus, equals: .user)
                    .onSubmit { focus = .pass }
                SecureField("Password", text: $password)
                    .textContentType(.password)
                    .focused($focus, equals: .pass)
                    .onSubmit { Task { await signIn() } }
            }
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 340)

            if let message {
                Text(message).foregroundStyle(.red).font(.callout).multilineTextAlignment(.center)
            }

            Button {
                Task { await signIn() }
            } label: {
                Group {
                    if busy { ProgressView().controlSize(.small) } else { Text("Sign In") }
                }
                .frame(maxWidth: 340)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy || username.isEmpty || password.isEmpty)
            .keyboardShortcut(.defaultAction)

            Button("Use a different server…") { showServers = true }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .font(.callout)
            Spacer(minLength: 0)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            username = session.server.lastUsername ?? ""
            focus = username.isEmpty ? .user : .pass
        }
        .sheet(isPresented: $showServers) {
            ServerSetupView().environment(model)
        }
    }

    private func signIn() async {
        busy = true
        message = nil
        defer { busy = false }
        do {
            try await session.signIn(username: username.trimmingCharacters(in: .whitespaces), password: password)
            model.rememberUsername(username.trimmingCharacters(in: .whitespaces))
            password = ""
        } catch {
            message = error.localizedDescription
        }
    }
}
