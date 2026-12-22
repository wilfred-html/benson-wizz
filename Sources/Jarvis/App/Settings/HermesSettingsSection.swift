import Security
import SwiftUI

/// Connects Benson to Wiz, the Hermes Agent on the user's own server: its address, its key and a check of both.
struct HermesSettingsSection: View {
    @ObservedObject var appState: AppState

    private enum Field: Hashable {
        case address, key
    }

    @FocusState private var focusedField: Field?
    @State private var keyInput = ""
    @State private var note = ""
    @State private var noteIsProblem = false
    @State private var check: Task<Void, Never>?

    var body: some View {
        Section {
            SettingsRow(
                title: "Address",
                detail: "The https:// address \"tailscale serve\" prints on your server.",
                entry: SettingsIndex.hermesAddress
            ) {
                TextField("Wiz address", text: $appState.hermesBaseURL, prompt: Text("https://server.tailnet.ts.net"))
                    .textFieldStyle(.roundedBorder)
                    .labelsHidden()
                    .multilineTextAlignment(.leading)
                    .autocorrectionDisabled()
                    .frame(minWidth: 200, idealWidth: 260, maxWidth: 300)
                    .focused($focusedField, equals: .address)
                    .onSubmit(testConnection)
                    .accessibilityLabel("Wiz address")
            }

            SettingsKeyRow(
                title: "Key",
                detail: "API_SERVER_KEY from your server. Stored in your Keychain and sent only to the address above.",
                placeholder: "API_SERVER_KEY",
                isSaved: appState.hasHermesKey,
                input: $keyInput,
                focus: $focusedField,
                field: .key,
                entry: SettingsIndex.hermesKey,
                onSave: saveKey,
                onClear: clearKey
            )

            SettingsToggle(
                title: "Share context with Wiz",
                detail: "Wiz learns what you do with Benson, and Benson learns what you discuss with Wiz, in Telegram too. Text only, never your screen.",
                isOn: $appState.sharesContextWithWiz,
                entry: SettingsIndex.hermesContext
            )

            SettingsRow(title: "Connection", detail: "Checks the address and the key.") {
                Button("Test Connection", action: testConnection)
                    .disabled(check != nil || appState.hermesBaseURL.isEmpty || !appState.hasHermesKey)
            }

            if check != nil || !note.isEmpty {
                HStack(spacing: 6) {
                    if check != nil {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Checking the connection")
                    }
                    SettingsNote(
                        text: check != nil ? "Checking the connection..." : note,
                        systemImage: noteIsProblem ? "exclamationmark.triangle.fill" : nil,
                        tint: noteIsProblem ? .orange : .secondary
                    )
                }
            }
        } header: {
            Text("Wiz")
        } footer: {
            Text("Say \"ask Wiz to...\" to hand a task to the Hermes Agent on your server. Benson keeps working while Wiz does.")
                .foregroundStyle(.secondary)
        }
        .onReceive(NotificationCenter.default.publisher(for: .bensonSettingsWindowClosed)) { _ in
            cancelCheck()
            keyInput = ""
            note = ""
        }
    }

    private func saveKey() {
        cancelCheck()
        let status = KeychainStore.saveWithStatus(keyInput, for: .hermes)
        guard status == errSecSuccess else {
            show("Could not save key: \(KeychainStore.describeError(status))", isProblem: true)
            return
        }
        keyInput = ""
        appState.refreshKeychainStatus()
        show("Key saved.")
        dismissFocus()
        if !appState.hermesBaseURL.isEmpty { testConnection() }
    }

    private func clearKey() {
        cancelCheck()
        let removed = KeychainStore.delete(.hermes)
        appState.refreshKeychainStatus()
        show(removed ? "Key removed." : "Could not remove the key.", isProblem: !removed)
        dismissFocus()
    }

    private func testConnection() {
        guard check == nil else { return }
        dismissFocus()
        let address = appState.hermesBaseURL
        check = Task { @MainActor in
            do {
                let client = try HermesClient(address: address, apiKey: KeychainStore.load(.hermes))
                let version = try await client.checkConnection()
                var text = version.isEmpty ? "Connected to Hermes." : "Connected to Hermes \(version)."
                if AppState.shared.sharesContextWithWiz {
                    if try await client.sharedNotes() != nil {
                        text += " Shared context is on."
                        HermesSharedContext.shared.sync(now: true)
                    } else {
                        text += " For shared context, install the wiz-context plugin on the server (docs/wiz.md)."
                    }
                }
                guard !Task.isCancelled else { return }
                show(text)
            } catch {
                guard !Task.isCancelled else { return }
                show(error.localizedDescription, isProblem: true)
            }
            check = nil
        }
    }

    private func cancelCheck() {
        check?.cancel()
        check = nil
    }

    private func show(_ text: String, isProblem: Bool = false) {
        note = text
        noteIsProblem = isProblem
    }

    private func dismissFocus() {
        focusedField = nil
        SettingsActions.dismissFocus()
    }
}
