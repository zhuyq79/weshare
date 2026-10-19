import SwiftUI
import WeShareKit

/// Shows the certificate fingerprint the server presented so the user can
/// compare it with the one printed by the server (or shown in the admin
/// app) before trusting it. Confirming pins the certificate.
struct FingerprintConfirmView: View {
    let result: PairingProbe.Result
    let onConfirm: (String) -> Void
    let onCancel: () -> Void

    @State private var name: String = ""

    private var fingerprintText: String? {
        result.observedFingerprint.map(Fingerprint.display)
    }

    private var serverReportsSame: Bool? {
        guard let seen = result.observedFingerprint, let reported = result.info.certFingerprintSha256 else { return nil }
        return Fingerprint.matches(seen, reported)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    LabeledContent("Name") {
                        TextField("Name", text: $name)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent("Address", value: result.baseURL.absoluteString)
                    LabeledContent("Version", value: "\(result.info.version) (API \(result.info.apiVersion))")
                }

                if let fp = fingerprintText {
                    Section {
                        Text(fp)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                        if serverReportsSame == false {
                            Label("The certificate presented does not match the one the server reports. Do not continue.", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                        }
                    } header: {
                        Text("Certificate fingerprint (SHA-256)")
                    } footer: {
                        Text("The server prints this value when it starts. If it matches, this app will only ever talk to a server presenting this exact certificate.")
                    }
                } else {
                    Section {
                        Label("This server does not use HTTPS. Traffic on your network is not encrypted.", systemImage: "lock.open")
                            .foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Trust this server?")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Trust & Continue") {
                        onConfirm(name.isEmpty ? defaultName : name)
                    }
                    .disabled(serverReportsSame == false)
                }
            }
            .onAppear { name = defaultName }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 380)
        #endif
    }

    private var defaultName: String {
        result.info.name == "Home Fileshare" ? (result.baseURL.host ?? "WeShare") : result.info.name
    }
}
