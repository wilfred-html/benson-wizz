import SwiftUI

/// The models Benson downloads to this Mac, with their size on disk and a download or delete button: the voice
/// pack (speech recognition and speech detection, one row), Voice ID and echo cancellation. The local click
/// model is under Show advanced. Earlybird and smart turn detection are built in.
struct LocalModelsSettingsPage: View {
    @ObservedObject var appState: AppState
    @EnvironmentObject private var navigator: SettingsNavigator

    @State private var sizes: [LocalModelKind: Int64] = [:]
    @State private var pendingDelete: PendingDelete?
    @State private var refreshToken = 0

    /// What the delete confirmation is for.
    private enum PendingDelete: Identifiable, Equatable {
        case voicePack
        case model(LocalModelKind)

        var id: String {
            switch self {
            case .voicePack: return "voicePack"
            case .model(let kind): return kind.rawValue
            }
        }

        var name: String {
            switch self {
            case .voicePack: return "the voice pack"
            case .model(let kind): return kind.name
            }
        }
    }

    private let plan = SpeechLanguagePlan.current

    var body: some View {
        SettingsForm(page: .localModels) {
            Section {
                voicePackRow
                modelRow(.voiceID)
                modelRow(.echoCancellation)
            } header: {
                Text("On this Mac")
            } footer: {
                Text("Downloaded models use \(LocalModelDisk.formatted(totalDownloaded)). They run offline and cost nothing to use.")
                    .foregroundStyle(.secondary)
            }

            if LocalClickModelSlot.isAvailable {
                SettingsAdvancedToggle(page: .localModels)
                if navigator.isAdvancedExpanded(.localModels) {
                    Section("Experimental") {
                        LocalClickModelSection(appState: appState)
                    }
                }
            }
        }
        .task(id: sizeKey) {
            await refreshSizes()
        }
        .confirmationDialog(
            pendingDelete.map { "Delete \($0.name)?" } ?? "",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { item in
            Button("Delete", role: .destructive) { delete(item) }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: { item in
            Text("This frees \(LocalModelDisk.formatted(size(of: item))). You can download it again at any time.")
        }
    }

    // MARK: - Voice pack

    private static let voicePackKinds: [LocalModelKind] = [.parakeetV2, .parakeetUltra, .silero]

    private var voicePackSize: Int64 {
        Self.voicePackKinds.reduce(0) { $0 + (sizes[$1] ?? 0) }
    }

    /// The parts the speech language needs: speech detection always, Parakeet unless Apple's speech
    /// recognition transcribes the language.
    private var voicePackInstalled: Bool {
        appState.isSileroVADInstalled && (!plan.usesVoicePack || appState.isParakeetInstalled)
    }

    private var voicePackDownloading: Bool {
        appState.isParakeetDownloading || appState.isSileroVADDownloading
    }

    private var voicePackPurpose: String {
        plan.usesVoicePack
            ? "\(appState.parakeetModelChoice.shortName) speech recognition and Silero speech detection."
            : "Silero speech detection. Commands in \(plan.languageName) use Apple's speech recognition."
    }

    private var voicePackStatus: String {
        if voicePackDownloading {
            if let progress = appState.parakeetDownloadFraction, appState.isParakeetDownloading {
                return "Downloading, \(Int((progress * 100).rounded()))%…"
            }
            return "Downloading…"
        }
        if voicePackInstalled {
            return voicePackSize > 0 ? "On this Mac, \(LocalModelDisk.formatted(voicePackSize))." : "On this Mac."
        }
        return plan.usesVoicePack ? "Not downloaded (about 630 MB)." : "Not downloaded (about 2 MB)."
    }

    private var voicePackRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            LabeledContent {
                HStack(spacing: 8) {
                    if voicePackInstalled && !voicePackDownloading {
                        SettingsStatusBadge(text: "In use", tint: .green)
                    }
                    if voicePackDownloading {
                        if appState.parakeetDownloadFraction == nil || !appState.isParakeetDownloading {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Downloading the voice pack")
                        }
                    } else if voicePackInstalled || voicePackSize > 0 {
                        if !voicePackInstalled {
                            Button("Download", action: downloadVoicePack)
                                .accessibilityLabel("Download the voice pack")
                        }
                        Button("Delete…", role: .destructive) {
                            pendingDelete = .voicePack
                        }
                        .accessibilityLabel("Delete the voice pack")
                    } else {
                        Button("Download", action: downloadVoicePack)
                            .accessibilityLabel("Download the voice pack")
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    SettingsRowIcon(symbol: "waveform", tint: voicePackInstalled ? .accentColor : .secondary)
                    SettingLabel(title: "Voice pack", detail: "\(voicePackPurpose) \(voicePackStatus)")
                }
            }
            if appState.isParakeetDownloading, let progress = appState.parakeetDownloadFraction {
                ProgressView(value: progress)
                    .controlSize(.small)
                    .accessibilityLabel("Voice pack download")
            }
            if !appState.isParakeetInstalled, plan.usesVoicePack, !appState.parakeetStatusNote.isEmpty, !appState.isParakeetDownloading {
                SettingsNote(text: appState.parakeetStatusNote, systemImage: "exclamationmark.triangle.fill", tint: .orange)
            }
        }
        .settingAnchor(SettingsIndex.localVoicePack)
    }

    private func downloadVoicePack() {
        if !appState.isSileroVADInstalled && !appState.isSileroVADDownloading {
            SileroVADController.shared.downloadAndLoad()
        }
        if plan.usesVoicePack && !appState.isParakeetInstalled && !appState.isParakeetDownloading {
            ParakeetLocalSTT.shared.downloadModel()
        }
    }

    // MARK: - Voice ID and echo cancellation

    private struct RowState {
        var installed: Bool
        var downloading: Bool
        var unsupportedNote: String?
        var inUse: Bool
    }

    private func state(for kind: LocalModelKind) -> RowState {
        switch kind {
        case .voiceID:
            return RowState(
                installed: appState.isSpeakerModelInstalled,
                downloading: appState.isSpeakerDownloading,
                unsupportedNote: SpeakerVerifierController.isSupportedOnThisOS ? nil : "Needs macOS 15 or later.",
                inUse: appState.useSpeakerVerification
            )
        case .echoCancellation:
            return RowState(
                installed: appState.isEnhancerModelInstalled,
                downloading: appState.isEnhancerDownloading,
                unsupportedNote: SystemAudioLoopback.isSupported ? nil : "Needs macOS 14.2 or later.",
                inUse: appState.useSpeechEnhancement
            )
        case .parakeetV2, .parakeetUltra, .silero:
            // Shown together as the voice pack row.
            return RowState(installed: false, downloading: false, unsupportedNote: nil, inUse: false)
        }
    }

    private func statusLine(_ kind: LocalModelKind, _ row: RowState) -> String {
        if let unsupported = row.unsupportedNote { return unsupported }
        if row.downloading { return "Downloading…" }
        if row.installed {
            let size = sizes[kind] ?? 0
            return size > 0 ? "On this Mac, \(LocalModelDisk.formatted(size))." : "On this Mac."
        }
        return "Not downloaded (\(kind.approximateDownload)). Its switch on the Voice page downloads it."
    }

    private func modelRow(_ kind: LocalModelKind) -> some View {
        let row = state(for: kind)
        return LabeledContent {
            HStack(spacing: 8) {
                if row.inUse && row.installed && !row.downloading {
                    SettingsStatusBadge(text: "In use", tint: .green)
                }
                if row.unsupportedNote == nil {
                    if row.downloading {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Downloading \(kind.name)")
                    } else if row.installed {
                        Button("Delete…", role: .destructive) {
                            pendingDelete = .model(kind)
                        }
                        .accessibilityLabel("Delete \(kind.name)")
                    }
                }
            }
        } label: {
            HStack(spacing: 10) {
                SettingsRowIcon(symbol: kind.symbol, tint: row.installed ? .accentColor : .secondary)
                SettingLabel(
                    title: kind.name,
                    detail: "\(kind.purpose) \(statusLine(kind, row))",
                    detailTint: row.unsupportedNote != nil ? .orange : nil
                )
            }
        }
        .settingAnchor(kind.searchEntry)
    }

    // MARK: - Delete

    private func size(of item: PendingDelete) -> Int64 {
        switch item {
        case .voicePack: return voicePackSize
        case .model(let kind): return sizes[kind] ?? 0
        }
    }

    private func delete(_ item: PendingDelete) {
        pendingDelete = nil
        switch item {
        case .voicePack:
            for choice in ParakeetModelChoice.allCases where ParakeetLocalSTT.isModelDownloaded(choice) {
                ParakeetLocalSTT.shared.removeModel(choice)
            }
            SileroVADController.shared.removeCachedModel()
        case .model(.voiceID):
            SpeakerVerifierController.shared.removeCachedModel()
        case .model(.echoCancellation):
            SpeechEnhancerController.shared.removeCachedModel()
        case .model:
            break
        }
        Task { @MainActor in
            // Deletion and the state updates it triggers finish on the next turns of the run loop.
            try? await Task.sleep(nanoseconds: 400_000_000)
            refreshToken &+= 1
        }
    }

    // MARK: - Sizes

    /// Changes whenever a model may have appeared or disappeared on disk.
    private var sizeKey: String {
        [
            appState.isParakeetInstalled, appState.isParakeetDownloading,
            appState.isSileroVADInstalled, appState.isSileroVADDownloading,
            appState.isSpeakerModelInstalled, appState.isEnhancerModelInstalled
        ].map { $0 ? "1" : "0" }.joined() + "\(appState.parakeetModelChoice.rawValue)-\(refreshToken)"
    }

    private var totalDownloaded: Int64 {
        sizes.values.reduce(0, +)
    }

    private func refreshSizes() async {
        let locations = LocalModelKind.allCases.map { ($0, $0.location) }
        let measured = await Task.detached(priority: .utility) { () -> [LocalModelKind: Int64] in
            var result: [LocalModelKind: Int64] = [:]
            for (kind, url) in locations {
                result[kind] = LocalModelDisk.sizeOnDisk(at: url)
            }
            return result
        }.value
        sizes = measured
    }
}
