import AppKit
import SwiftUI

/// Spending, the daily limit, the activity log and diagnostics. The 30-day total rolls over by itself, and
/// memory use is in Copy diagnostics.
struct ActivitySettingsPage: View {
    @ObservedObject var appState: AppState
    @State private var diagnosticsCopiedNote = false

    /// The offered limits, plus a saved value that is not one of them.
    private var dailyLimitChoices: [Double] {
        var choices = SpendingGuard.dailyLimitChoicesUSD
        if !choices.contains(appState.dailySpendLimitUSD) {
            choices.append(appState.dailySpendLimitUSD)
            choices.sort()
        }
        return choices
    }

    var body: some View {
        SettingsForm(page: .activity) {
            spendingSection
            logSection
            diagnosticsSection
        }
    }

    // MARK: - Spending

    private var spendingSection: some View {
        Section {
            SettingsRow(title: "This session", detail: "Since the current session began.", entry: SettingsIndex.spending) {
                Text(appState.usageStats.formattedCost)
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            SettingsRow(title: "Last 30 days", detail: "\(appState.monthlyUsageStats.cacheHitPercent)% of prompt tokens came from the cache.") {
                Text(appState.monthlyUsageStats.formattedCost)
                    .font(.body.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            SettingsRow(
                title: "Daily spending limit",
                detail: "Benson stops for the day once paid models reach this. Today so far: \(SpendingGuard.formatUSD(appState.todaySpendUSD)).",
                entry: SettingsIndex.dailySpendingLimit
            ) {
                Picker("Daily spending limit", selection: $appState.dailySpendLimitUSD) {
                    ForEach(dailyLimitChoices, id: \.self) { value in
                        Text(SpendingGuard.formatUSD(value)).tag(value)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Daily spending limit")
            }
        } header: {
            Text("Spending")
        } footer: {
            Text("Estimated from token counts; models on this Mac are free. A single command that passes \(SpendingGuard.formatUSD(SpendingGuard.firstCommandCheckpointUSD)) asks before it goes on. Only daily totals are kept, never prompts or transcripts.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Log

    private var logSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SettingLabel(title: "Activity log", detail: "The most recent events, newest at the bottom.")
                    Spacer()
                    if !appState.recentLog.isEmpty {
                        Button("Clear Log") { appState.clearLogs() }
                            .help("Clear the activity log (in memory and on disk)")
                    }
                }
                if appState.recentLog.isEmpty {
                    Text("Nothing yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    let lines = appState.recentLog.suffix(60)
                    let text = Text(lines.joined(separator: "\n"))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Group {
                        if lines.count > 12 {
                            ScrollView { text }
                                .defaultScrollAnchor(.bottom)
                                .frame(height: 220)
                        } else {
                            text
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.045))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.5)
                    )
                    .accessibilityLabel("Activity log")
                }
            }
            .settingAnchor(SettingsIndex.activityLog)
        } header: {
            Text("Recent activity")
        }
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        Section("Diagnostics") {
            SettingsRow(
                title: "Copy diagnostics",
                detail: appState.lastTurnTimingSummary.isEmpty
                    ? "Stage timings, memory use, model versions, settings and the recent log. No keys; what was said becomes word counts."
                    : "Last command: \(appState.lastTurnTimingSummary)",
                entry: SettingsIndex.diagnostics
            ) {
                Button(diagnosticsCopiedNote ? "Copied!" : "Copy Diagnostics") {
                    DiagnosticsReport.copyToClipboard(from: appState)
                    diagnosticsCopiedNote = true
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_800_000_000)
                        diagnosticsCopiedNote = false
                    }
                }
                .help("Copies a report you can paste into a GitHub issue")
            }
        }
    }
}
