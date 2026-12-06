import SwiftUI
import WeShareKit

/// Launch / add-server screen. Shown at startup (nothing connects on its own):
/// pick a paired server, scan for Bonjour servers on demand, or type an
/// address, probe `/server-info`, then confirm the TLS fingerprint.
/// Discovery is not started automatically; the user taps "Scan for servers".
struct ServerSetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var discovery = ServerDiscovery()
    @State private var address = ""
    @State private var useHTTPS = true
    @State private var probing = false
    @State private var pending: PairingProbe.Result?
    @State private var error: UserError?

    /// Where the Windows server app (weshare.exe) can be downloaded.
    private static let serverDownloadURL = URL(string: "https://github.com/zhuyq79/weshare/tree/main/dist")!

    var body: some View {
        NavigationStack {
            Form {
                if !model.servers.isEmpty {
                    Section {
                        ForEach(model.servers) { s in
                            Button {
                                model.activate(s)
                                dismiss()
                            } label: {
                                HStack {
                                    Image(systemName: s.isSecure ? "lock.fill" : "lock.open")
                                    VStack(alignment: .leading) {
                                        Text(s.name)
                                        Text(s.displayAddress).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if s.id == model.activeServer?.id {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    } else if model.activeServer == nil, s.id == model.lastUsedServerID {
                                        Text("Last used").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(probing)
                        }
                        .onDelete { idx in
                            for i in idx { model.forgetServer(model.servers[i]) }
                        }
                    } header: {
                        Text("Paired servers")
                    } footer: {
                        Text("Tap a server to connect. Nothing connects automatically when the app opens.")
                    }
                }

                Section {
                    if discovery.isBrowsing {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(discovery.servers.isEmpty ? "Looking for servers on this network…" : "Scanning…")
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("Stop") { discovery.stop() }
                                .buttonStyle(.borderless)
                        }
                    } else {
                        Button {
                            discovery.start()
                        } label: {
                            Label(discovery.servers.isEmpty ? "Scan for servers" : "Scan again", systemImage: "magnifyingglass")
                        }
                        .disabled(probing)
                    }
                    ForEach(discovery.servers) { server in
                        Button {
                            Task { await pick(server) }
                        } label: {
                            HStack {
                                Image(systemName: "desktopcomputer")
                                VStack(alignment: .leading) {
                                    Text(server.name)
                                    Text(server.https ? "Secure (HTTPS)" : "HTTP")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(probing)
                    }
                } header: {
                    Text("Nearby servers")
                } footer: {
                    if let e = discovery.lastError {
                        Text("Discovery unavailable: \(e)")
                    } else {
                        Text("Tap Scan to look for servers on this network. Servers advertise themselves with Bonjour when the admin app's Bonjour option is on.")
                    }
                }

                Section {
                    TextField("192.168.1.20:8443", text: $address)
                        .textContentType(.URL)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        #endif
                    Toggle("Use HTTPS", isOn: $useHTTPS)
                    Button {
                        Task { await pickManual() }
                    } label: {
                        if probing { ProgressView().controlSize(.small) } else { Text("Connect") }
                    }
                    .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || probing)
                } header: {
                    Text("Or enter an address")
                } footer: {
                    Text("The admin app on the Windows PC shows the address and port (default 8443).")
                }

                Section {
                    Link(destination: Self.serverDownloadURL) {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Download weshare.exe")
                                Text("github.com/zhuyq79/weshare/tree/main/dist")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "arrow.down.circle")
                        }
                    }
                    ShareLink(item: Self.serverDownloadURL) {
                        Label("Send the link to your PC", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("Get the server app")
                } footer: {
                    Text("WeShare needs its server running on a Windows PC on the same network. Open this link on the PC, download weshare.exe and double-click it.")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Connect to WeShare")
            .toolbar {
                if model.activeServer != nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
            }
            .sheet(item: $pending) { result in
                FingerprintConfirmView(result: result) { name in
                    model.addServer(name: name, baseURL: result.baseURL, fingerprint: result.observedFingerprint, info: result.info)
                    pending = nil
                    dismiss()
                } onCancel: {
                    pending = nil
                }
            }
            .errorAlert($error)
            .onDisappear { discovery.stop() }
        }
    }

    private func pick(_ server: DiscoveredServer) async {
        probing = true
        defer { probing = false }
        do {
            let url = try await ServerDiscovery.resolve(server)
            var result = try await PairingProbe.probe(url)
            // Cross-check the TXT fingerprint with what the TLS handshake showed.
            if let txt = server.fingerprint, let seen = result.observedFingerprint, !Fingerprint.matches(txt, seen) {
                throw APIError.transport("The server's certificate does not match its Bonjour advertisement. Someone may be impersonating it.")
            }
            result.info.name = server.name
            pending = result
        } catch {
            self.error = UserError(error)
        }
    }

    private func pickManual() async {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = (useHTTPS ? "https://" : "http://") + text }
        guard var comps = URLComponents(string: text), comps.host != nil else {
            error = UserError("Enter a host name or IP address, optionally with :port.")
            return
        }
        if comps.port == nil { comps.port = 8443 }
        comps.path = ""
        guard let url = comps.url else { return }
        probing = true
        defer { probing = false }
        do {
            pending = try await PairingProbe.probe(url)
        } catch {
            self.error = UserError(error)
        }
    }
}
