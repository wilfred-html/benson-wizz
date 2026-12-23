import SwiftUI

/// What Benson can see, when it asks first, and how it drives apps. Privacy Shield is always on: the Hidden
/// apps and sites list is the control people need, and bank and password manager sites are always hidden.
struct PrivacySettingsPage: View {
    @ObservedObject var appState: AppState
    @EnvironmentObject private var navigator: SettingsNavigator
    @ObservedObject private var alwaysAllowed = SafetyGate.shared.alwaysAllowed

    private enum Field: Hashable {
        case newBlockedApp
    }

    @FocusState private var focusedField: Field?
    @State private var newBlockedAppInput = ""

    var body: some View {
        SettingsForm(page: .privacy) {
            privacySection
            safetySection

            SettingsAdvancedToggle(page: .privacy)
            if navigator.isAdvancedExpanded(.privacy) {
                automationSection
            }
        }
    }

    // MARK: - Privacy

    private var hiddenListDetail: String {
        var text = "Left out of every screenshot, and Benson never acts in them. A site counts in any browser tab. Bank and password manager sites are always hidden."
        if appState.lastRedactionCount > 0 {
            text += " Last screenshot: \(appState.lastRedactionCount) item(s) masked."
        }
        return text
    }

    private var privacySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                SettingLabel(title: "Hidden apps and sites", detail: hiddenListDetail)
                hiddenAppChips
                HStack(spacing: 8) {
                    TextField("App or site to hide", text: $newBlockedAppInput, prompt: Text("Hide another app or site (for example WhatsApp or mybank.com)"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .focused($focusedField, equals: .newBlockedApp)
                        .onSubmit(addBlockedApp)
                        .accessibilityLabel("App or site to hide")
                    Button("Hide", action: addBlockedApp)
                        .disabled(newBlockedAppInput.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .settingAnchor(SettingsIndex.hiddenApps)

            SettingsToggle(
                title: "Hide Benson when sharing your screen",
                detail: "Keeps the top bar and drawings out of Zoom, Meet and Discord shares.",
                isOn: $appState.stealthOnScreenShare,
                entry: SettingsIndex.stealthOnScreenShare
            )
        } header: {
            Text("Privacy")
        } footer: {
            Text("Keys, card numbers and password fields are masked on this Mac before a screenshot is sent.")
                .foregroundStyle(.secondary)
        }
    }

    private var hiddenAppChips: some View {
        FlowLayout(spacing: 6) {
            ForEach(appState.excludedAppNamesList(), id: \.self) { app in
                let isSite = SensitiveSites.siteHost(fromEntry: app) != nil
                HStack(spacing: 4) {
                    if isSite {
                        Image(systemName: "globe")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(app)
                        .font(.system(size: 11.5, weight: .medium))
                    Button {
                        appState.removeExcludedApp(app)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop hiding \(app)")
                }
                .padding(.leading, 9)
                .padding(.trailing, 5)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.07)))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
            }
        }
    }

    private func addBlockedApp() {
        let name = newBlockedAppInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        appState.addExcludedApp(name)
        newBlockedAppInput = ""
        focusedField = nil
        SettingsActions.dismissFocus()
    }

    // MARK: - Safety

    private var safetySection: some View {
        Section {
            SettingsToggle(
                title: "Confirm before risky actions",
                detail: "Asks you to allow it (click, or say \u{201C}Benson, allow\u{201D}) before deleting, sending or running commands.",
                isOn: $appState.requireVoiceConfirmation,
                entry: SettingsIndex.confirmRiskyActions
            )
            ForEach(alwaysAllowed.items) { item in
                SettingsRow(title: item.title, detail: "Always allowed") {
                    Button("Remove") { alwaysAllowed.remove(id: item.id) }
                        .accessibilityLabel("Stop always allowing \(item.title)")
                }
            }
        } header: {
            Text("Safety")
        } footer: {
            Text("After reading web or message content, Benson always asks first, also before opening a site you did not name.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Advanced: automation

    private var automationSection: some View {
        Section("Automation") {
            SettingsToggle(
                title: "Terminal and AppleScript commands",
                detail: "Lets Benson run shell and AppleScript steps. Each one still asks first. Benson's own app and tab shortcuts work either way.",
                isOn: $appState.allowShellCommands,
                entry: SettingsIndex.terminalCommands
            )
            SettingsToggle(
                title: "Background mode",
                detail: "Prefers background Accessibility actions and scripts, and puts your pointer back after a click.",
                isOn: $appState.backgroundModeEnabled,
                entry: SettingsIndex.backgroundMode
            )
            SettingsToggle(
                title: "Background browser control (CDP)",
                detail: "Optional. Reads pages and opens links through the debugging port of Brave, Chrome or Arc, found on its own (port \(appState.cdpPort) now). Clicks and typing still use the front window.",
                isOn: $appState.enableBrowserCDP,
                entry: SettingsIndex.browserCDP
            )
        }
    }
}

/// Lays chips out in rows that wrap, left to right.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                y += rowHeight + spacing
                x = 0
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                y += rowHeight + spacing
                x = bounds.minX
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
