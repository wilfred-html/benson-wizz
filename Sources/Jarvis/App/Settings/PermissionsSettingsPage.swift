import AppKit
import AVFoundation
import Speech
import SwiftUI

/// Each macOS permission with its live status and a way to fix it, and the browser extension. The demo lives
/// in setup and the menu bar checklist; the command bar runs commands.
struct PermissionsSettingsPage: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var browserExtension = BrowserExtensionStatus.shared

    @State private var permissionRepairNote = ""

    var body: some View {
        SettingsForm(page: .permissions) {
            staleRepairSection

            Section {
                permissionRow(
                    title: "Microphone",
                    detail: "Hears your wake phrase and commands on this Mac.",
                    symbol: "mic.fill",
                    granted: appState.permissions.microphone,
                    actionTitle: micActionTitle,
                    pane: .microphone,
                    entry: SettingsIndex.micPermission
                ) {
                    SettingsActions.requestMicrophone(appState)
                }
                permissionRow(
                    title: "Accessibility",
                    detail: "Clicks, types, scrolls and reads labels for you.",
                    symbol: "hand.point.up.left.fill",
                    granted: appState.permissions.accessibility,
                    actionTitle: "Allow…",
                    pane: .accessibility,
                    entry: SettingsIndex.accessibilityPermission
                ) {
                    SettingsActions.requestAccessibility(appState)
                }
                permissionRow(
                    title: "Screen Recording",
                    detail: "Sees your screen, only when a task needs it.",
                    symbol: "macwindow",
                    granted: appState.permissions.screenRecording,
                    actionTitle: "Allow…",
                    pane: .screenRecording,
                    entry: SettingsIndex.screenRecordingPermission
                ) {
                    SettingsActions.requestScreenRecording(appState)
                }
            } header: {
                Text("Needed")
            } footer: {
                Text("Status updates on its own after you change it in System Settings.")
                    .foregroundStyle(.secondary)
            }

            Section {
                permissionRow(
                    title: "Keyboard shortcuts",
                    detail: appState.permissions.inputMonitoring
                        ? "Esc twice and push to talk are working."
                        : "Esc twice and push to talk need Input Monitoring (or Accessibility). The Stop button still works.",
                    detailTint: appState.permissions.inputMonitoring ? nil : .orange,
                    symbol: "keyboard",
                    granted: appState.permissions.inputMonitoring,
                    actionTitle: "Allow…",
                    pane: .inputMonitoring,
                    entry: SettingsIndex.inputMonitoringPermission
                ) {
                    SettingsActions.requestInputMonitoring(appState)
                }
                if SettingsActions.needsSpeechPermission(appState) {
                    permissionRow(
                        title: "Speech Recognition",
                        detail: SpeechLanguagePlan.current.usesVoicePack
                            ? "Needed by Apple's speech recognition, which hears the wake phrase on this Mac."
                            : "Understands commands in \(SpeechLanguagePlan.current.languageName) on this Mac.",
                        symbol: "waveform",
                        granted: appState.permissions.speechRecognition,
                        actionTitle: speechActionTitle,
                        pane: .speechRecognition,
                        entry: SettingsIndex.speechPermission
                    ) {
                        SettingsActions.requestSpeechRecognition(appState)
                    }
                }
                browserExtensionRow
            } header: {
                Text("Optional")
            }
        }
    }

    /// Connected, or a link to get Benson's extension for Chromium browsers.
    private var browserExtensionRow: some View {
        let browsers = browserExtension.connectedBrowsers
        let connected = !browsers.isEmpty
        return LabeledContent {
            if connected {
                SettingsStatusBadge(text: "Connected", systemImage: "checkmark", tint: .green)
                    .accessibilityLabel("Browser extension connected")
            } else {
                Button("Get the Extension") {
                    NSWorkspace.shared.open(BrowserExtensionLinks.getExtension)
                }
                .help("Opens the Benson extension for Chrome, Brave, Edge, Arc and Vivaldi")
            }
        } label: {
            HStack(spacing: 10) {
                SettingsRowIcon(symbol: "puzzlepiece.extension.fill", tint: connected ? .green : .orange)
                SettingLabel(
                    title: "Browser extension",
                    detail: connected
                        ? "Connected in \(ListFormatter.localizedString(byJoining: browsers)). Benson uses pages through their buttons and fields, without your pointer."
                        : "Lets Benson use web pages through their buttons and fields, without moving your pointer."
                )
            }
        }
        .settingAnchor(SettingsIndex.browserExtension)
    }

    private var micActionTitle: String {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return (status == .denied || status == .restricted) ? "Open Settings…" : "Allow…"
    }

    private var speechActionTitle: String {
        let status = SFSpeechRecognizer.authorizationStatus()
        return (status == .denied || status == .restricted) ? "Open Settings…" : "Allow…"
    }

    private func permissionRow(
        title: String,
        detail: String,
        detailTint: Color? = nil,
        symbol: String,
        granted: Bool,
        actionTitle: String,
        pane: SettingsActions.PrivacyPane,
        entry: SettingsSearchEntry,
        action: @escaping () -> Void
    ) -> some View {
        LabeledContent {
            if granted {
                HStack(spacing: 6) {
                    SettingsStatusBadge(text: "Allowed", systemImage: "checkmark", tint: .green)
                        .accessibilityLabel("\(title) allowed")
                    Button {
                        SettingsActions.openSystemSettings(pane)
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderless)
                    .help("Open \(title) in System Settings")
                    .accessibilityLabel("Open \(title) in System Settings")
                }
            } else {
                Button(actionTitle, action: action)
                    .buttonStyle(.borderedProminent)
                    .help("Click to grant \(title)")
                    .accessibilityLabel("Grant \(title) permission")
            }
        } label: {
            HStack(spacing: 10) {
                SettingsRowIcon(symbol: symbol, tint: granted ? .green : .orange)
                SettingLabel(title: title, detail: detail, detailTint: detailTint)
            }
        }
        .settingAnchor(entry)
    }

    // MARK: - Stale permissions

    /// After an update, macOS can keep showing Benson as allowed while the permission no longer
    /// applies to the new copy. This explains the remove-and-re-add step and offers to do the
    /// removal.
    @ViewBuilder
    private var staleRepairSection: some View {
        let stale = PermissionRepair.staleKinds(
            hasCompletedOnboarding: appState.hasCompletedOnboarding,
            accessibility: appState.permissions.accessibility,
            screenRecording: appState.permissions.screenRecording
        )
        if !stale.isEmpty {
            Section {
                SettingsBanner(
                    systemImage: "exclamationmark.triangle.fill",
                    tint: .orange,
                    title: "\(stale.map(\.title).joined(separator: " and ")) needs to be granted again",
                    text: PermissionRepair.explanation
                )
                ForEach(stale, id: \.rawValue) { kind in
                    SettingsRow(title: kind.title) {
                        Button("Reset Benson's Entry") {
                            permissionRepairNote = SettingsActions.repairPermission(kind, appState: appState)
                        }
                        .help("Removes Benson's old entry so macOS asks again, then opens the \(kind.title) list")
                        Button("Open Settings…") {
                            if let url = URL(string: kind.settingsURL) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
                if !permissionRepairNote.isEmpty {
                    SettingsNote(text: permissionRepairNote, systemImage: "info.circle")
                }
            } header: {
                Text("Needs attention")
            }
        }
    }
}
