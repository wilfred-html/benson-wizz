import AppKit
import ServiceManagement
import SwiftUI

/// Startup, shortcuts, updates, memory files and examples. The top bar has no setting: drag it to move it,
/// right-click it to put it back.
struct GeneralSettingsPage: View {
    @ObservedObject var appState: AppState
    let onRerunSetup: (() -> Void)?

    @AppStorage(RestingTypeBarSettings.defaultsKey) private var alwaysShowCommandBar: Bool = RestingTypeBarSettings.defaultValue
    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var launchAtLoginNote: String = ""
    @State private var memoryClearedNote = false
    @State private var shortcutsClearedNote = false
    @State private var mcpCopiedNote = false
    @State private var showThingsToTry = false

    var body: some View {
        SettingsForm(page: .general) {
            Section("Startup") {
                SettingsToggle(
                    title: "Launch at login",
                    detail: launchAtLoginNote.isEmpty ? "Start Benson when you sign in to your Mac." : launchAtLoginNote,
                    detailTint: launchAtLoginNote.isEmpty ? nil : .orange,
                    isOn: launchAtLoginBinding,
                    entry: SettingsIndex.launchAtLogin
                )
            }

            Section("Shortcuts") {
                Picker(selection: $appState.notchBarHotkey) {
                    ForEach(NotchBarHotkey.allCases) { hotkey in
                        Text(hotkey.displayName).tag(hotkey)
                    }
                } label: {
                    SettingLabel(title: "Command bar", detail: "Opens the command bar so you can type to Benson.")
                }
                .settingAnchor(SettingsIndex.commandBarShortcut)

                if let warning = appState.commandShortcut.warning {
                    SettingsNote(text: warning, systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }

                SettingsToggle(
                    title: "Always show command bar",
                    detail: "Keeps the compact type and voice bar at the top of the screen while idle. \(appState.commandShortcut.name.map { "Click it or press \($0) to type." } ?? "Click it to type.") Drag it to move it; right-click it to put it back.",
                    isOn: $alwaysShowCommandBar,
                    entry: SettingsIndex.alwaysShowCommandBar
                )

                Picker(selection: $appState.pushToTalkTrigger) {
                    ForEach(PushToTalkTrigger.allCases) { trigger in
                        Text(trigger.displayName).tag(trigger)
                    }
                } label: {
                    SettingLabel(title: "Push to talk", detail: "Hold this key to speak without the wake phrase.")
                }
                .settingAnchor(SettingsIndex.pushToTalk)

                if appState.pushToTalkTrigger != .off {
                    Picker(selection: $appState.pushToTalkMode) {
                        ForEach(PushToTalkMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    } label: {
                        SettingLabel(title: "When you hold it", detail: "Give a command, or dictate cleaned-up text.")
                    }
                    .pickerStyle(.segmented)
                    .settingAnchor(SettingsIndex.pushToTalkMode)
                }
            }

            Section("Updates") {
                SettingsToggle(
                    title: UpdateText.switchTitle,
                    detail: UpdateText.switchDetail,
                    isOn: $appState.updatesAutomatically,
                    entry: SettingsIndex.updateAutomatically
                )
                .disabled(!canUpdateItself)
                if let tag = appState.availableUpdateTag {
                    SettingsRow(
                        title: "Update available: \(tag)",
                        detail: "Opens the release on GitHub, for you to download.",
                        entry: SettingsIndex.updates
                    ) {
                        Button {
                            NSWorkspace.shared.open(UpdateChecker.releasesPageURL)
                        } label: {
                            Label("Download", systemImage: "arrow.up.right")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    SettingsRow(
                        title: canUpdateItself
                            ? UpdateText.statusTitle(appState.updateStatus, automatic: appState.updatesAutomatically)
                            : UpdateText.ownBuildTitle,
                        detail: canUpdateItself
                            ? UpdateText.statusDetail(appState.updateStatus, automatic: appState.updatesAutomatically)
                            : UpdateText.ownBuildDetail,
                        entry: SettingsIndex.updates
                    ) {
                        SettingsStatusBadge(text: versionString, tint: .secondary)
                    }
                }
            }

            SkillsSettingsView(isOn: $appState.usesSkills)

            Section {
                SettingsToggleWithAccessory(
                    title: "Personal memory",
                    detail: memoryDetail,
                    isOn: $appState.usesMemory,
                    entry: SettingsIndex.personalMemory
                ) {
                    Button("Open") {
                        JarvisMemoryStore.shared.openInDefaultEditor()
                    }
                    .accessibilityLabel("Open memory.md")
                    .help("Open memory.md (for example: \"Use Apple Mail for email\")")
                    Button("Clear", role: .destructive) {
                        clearMemory()
                    }
                    .accessibilityLabel("Clear personal memory")
                }
                SettingsRow(
                    title: "Voice shortcuts",
                    detail: shortcutsClearedNote ? "Shortcuts cleared." : "Phrases in shortcuts.md. Say \u{201C}when I say <phrase>, <action>\u{201D} to add one.",
                    entry: SettingsIndex.voiceShortcuts
                ) {
                    Button("Open") {
                        JarvisShortcutStore.shared.openInDefaultEditor()
                    }
                    .accessibilityLabel("Open shortcuts.md")
                    .help("Open shortcuts.md")
                    Button("Clear", role: .destructive) {
                        clearShortcuts()
                    }
                    .accessibilityLabel("Clear voice shortcuts")
                }
            } header: {
                Text("Memory and voice shortcuts")
            } footer: {
                Text("Both files are kept on your Mac. While memory is on, what it says goes to your AI model with each request.")
                    .foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup(isExpanded: $showThingsToTry) {
                    ForEach(ThingsToTry.examples) { example in
                        SettingLabel(title: "\u{201C}\(example.phrase)\u{201D}", detail: example.note)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityElement(children: .combine)
                    }
                    SettingsNote(
                        text: ThingsToTry.howToStop + " Moving the mouse while Benson is clicking also takes control back.",
                        systemImage: "stop.circle"
                    )
                } label: {
                    SettingLabel(title: "Things to try", detail: "Example commands, and how to stop Benson.")
                }
                .settingAnchor(SettingsIndex.thingsToTry)
            }

            SettingsAdvancedToggle(page: .general)
            if navigatorExpanded {
                Section("Stop") {
                    Picker(selection: $appState.abortHotkey) {
                        ForEach(AbortHotkey.allCases) { hotkey in
                            Text(hotkey.displayName).tag(hotkey)
                        }
                    } label: {
                        SettingLabel(title: "Stop shortcut", detail: "Halts whatever Benson is doing. Esc twice and the Stop button always work too.")
                    }
                    .settingAnchor(SettingsIndex.stopShortcut)
                }
                Section("Setup") {
                    SettingsRow(
                        title: "Run setup again",
                        detail: "Opens the first-run window: model, permissions and voice pack.",
                        entry: SettingsIndex.rerunSetup
                    ) {
                        Button("Open Setup…") {
                            onRerunSetup?()
                        }
                        .disabled(onRerunSetup == nil)
                    }
                }
                Section("Integrations") {
                    SettingsRow(
                        title: "MCP server",
                        detail: "Lets Claude Code, Cursor or Codex drive Benson safely (Benson --mcp).",
                        entry: SettingsIndex.mcpServer
                    ) {
                        Button(mcpCopiedNote ? "Copied!" : "Copy Config") {
                            _ = SystemToolsEngine.shared.setClipboard(JarvisMCPServer.mcpConfigSnippet())
                            mcpCopiedNote = true
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_800_000_000)
                                mcpCopiedNote = false
                            }
                        }
                    }
                }
            }
        }
        .onAppear {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            if navigator.highlightedID == SettingsIndex.thingsToTry.id { showThingsToTry = true }
        }
        .onChange(of: navigator.highlightedID) { _, id in
            if id == SettingsIndex.thingsToTry.id { showThingsToTry = true }
        }
    }

    @EnvironmentObject private var navigator: SettingsNavigator
    private var navigatorExpanded: Bool { navigator.isAdvancedExpanded(.general) }

    private var canUpdateItself: Bool { AppUpdater.isConfigured(Bundle.main.infoDictionary) }

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "dev"
        return "Version \(version)"
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { launchAtLogin },
            set: { enabled in
                do {
                    if enabled {
                        try SMAppService.mainApp.register()
                    } else {
                        try SMAppService.mainApp.unregister()
                    }
                    launchAtLogin = (SMAppService.mainApp.status == .enabled)
                    launchAtLoginNote = ""
                } catch {
                    launchAtLogin = (SMAppService.mainApp.status == .enabled)
                    launchAtLoginNote = "Needs Benson.app to be running. Approve it in System Settings > Login Items."
                }
            }
        )
    }

    private var memoryDetail: String {
        if memoryClearedNote { return "Memory cleared." }
        return appState.usesMemory
            ? "Standing instructions in memory.md. Say \u{201C}Benson, remember that…\u{201D} to add one."
            : "Off. Nothing is added, and what is saved is not used."
    }

    private func clearMemory() {
        JarvisMemoryStore.shared.clear()
        memoryClearedNote = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            memoryClearedNote = false
        }
    }

    private func clearShortcuts() {
        JarvisShortcutStore.shared.clear()
        shortcutsClearedNote = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            shortcutsClearedNote = false
        }
    }
}
