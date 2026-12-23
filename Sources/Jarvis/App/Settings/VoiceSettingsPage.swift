import SwiftUI

/// Wake phrase, speech recognition, spoken replies, microphone and Voice ID. Echo cancellation and the
/// Mac audio buffer are under Show advanced. The speech engine, the voice pack model and the listening
/// rules pick themselves (see `SpeechLanguagePlan` and `AutomaticBehaviour.swift`).
struct VoiceSettingsPage: View {
    @ObservedObject var appState: AppState
    @EnvironmentObject private var navigator: SettingsNavigator

    private enum Field: Hashable {
        case wakeWord
    }

    @FocusState private var focusedField: Field?
    @State private var showCustomWakeField = false
    @State private var customWakeWordDraft = ""
    @State private var inputDevices: [AudioInputDeviceInfo] = []

    private let plan = SpeechLanguagePlan.current

    var body: some View {
        SettingsForm(page: .voice) {
            wakePhraseSection
            speechSection
            repliesSection
            microphoneSection
            voiceIDSection

            SettingsAdvancedToggle(page: .voice)
            if navigator.isAdvancedExpanded(.voice) {
                advancedAudioSection
            }
        }
        .onAppear {
            inputDevices = AudioInputDevices.availableInputs()
        }
    }

    // MARK: - Wake phrase

    private var wakePhraseBinding: Binding<WakePhraseChoice> {
        Binding(
            get: {
                if showCustomWakeField { return .custom }
                return WakePhraseChoice.from(wakeWord: appState.wakeWord)
            },
            set: { choice in
                switch choice {
                case .preset(let phrase):
                    showCustomWakeField = false
                    appState.wakeWord = phrase
                case .custom:
                    // Keep the current phrase until a custom name is typed, so Benson is never left
                    // with an empty wake word.
                    customWakeWordDraft = WakePhraseChoice.from(wakeWord: appState.wakeWord) == .custom ? appState.wakeWord : ""
                    showCustomWakeField = true
                }
            }
        )
    }

    private var wakePhraseSection: some View {
        let presets = VoiceLexicon.active.wake.selectablePhrases
        let isCustom = showCustomWakeField || WakePhraseChoice.from(wakeWord: appState.wakeWord) == .custom
        return Section("Wake phrase") {
            Picker(selection: wakePhraseBinding) {
                ForEach(presets, id: \.self) { preset in
                    Text(WakePhraseChoice.displayName(forPreset: preset)).tag(WakePhraseChoice.preset(preset))
                }
                Text("Custom…").tag(WakePhraseChoice.custom)
            } label: {
                SettingLabel(title: "Wake phrase", detail: "\u{201C}Hey Benson\u{201D} is harder to trigger by accident than the name alone.")
            }
            .accessibilityLabel("Wake phrase")
            .settingAnchor(SettingsIndex.wakePhrase)

            if isCustom {
                SettingsRow(title: "Custom name", detail: "Pick a name of two or more syllables that you do not say often.") {
                    TextField("Custom wake name", text: $customWakeWordDraft, prompt: Text("for example: Athena"))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .multilineTextAlignment(.leading)
                        .frame(width: 180)
                        .focused($focusedField, equals: .wakeWord)
                        .accessibilityLabel("Custom wake name")
                        .onChange(of: customWakeWordDraft) { _, draft in
                            let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                appState.wakeWord = trimmed
                            }
                        }
                        .onAppear {
                            if customWakeWordDraft.isEmpty, WakePhraseChoice.from(wakeWord: appState.wakeWord) == .custom {
                                customWakeWordDraft = appState.wakeWord
                            }
                        }
                }
            }
        }
    }

    // MARK: - Speech recognition

    private var voicePackSummaryText: String {
        if appState.sttMode == .appleLocal && !appState.isParakeetInstalled {
            return "Speech is recognized on this Mac with Apple's speech recognition."
        }
        return appState.isParakeetInstalled
            ? "Speech is recognized on this Mac by the \(appState.parakeetModelChoice.shortName) voice pack."
            : "Speech is recognized on this Mac with the lighter built-in engine. The voice pack (about 630 MB) is more accurate."
    }

    @ViewBuilder
    private var voicePackRow: some View {
        if appState.isParakeetDownloading {
            VStack(alignment: .leading, spacing: 6) {
                SettingLabel(
                    title: "Voice pack",
                    detail: appState.parakeetStatusNote.isEmpty ? "Downloading the voice pack…" : appState.parakeetStatusNote
                )
                if let fraction = appState.parakeetDownloadFraction {
                    ProgressView(value: fraction)
                        .controlSize(.small)
                        .accessibilityLabel("Voice pack download")
                } else {
                    ProgressView().controlSize(.small)
                }
                Text("Benson already works with the lighter built-in engine and switches over when this finishes.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .settingAnchor(SettingsIndex.voicePack)
        } else {
            SettingsRow(title: "Voice pack", detail: voicePackSummaryText, entry: SettingsIndex.voicePack) {
                if appState.isParakeetInstalled {
                    SettingsStatusBadge(text: "Ready", systemImage: "checkmark", tint: .green)
                } else {
                    Button("Download") {
                        ParakeetLocalSTT.shared.downloadModel()
                    }
                    .help("Download the voice pack (about 630 MB, one time)")
                }
            }
            if !appState.parakeetStatusNote.isEmpty && !appState.isParakeetInstalled {
                SettingsNote(text: appState.parakeetStatusNote, systemImage: "exclamationmark.triangle.fill", tint: .orange)
            }
        }
    }

    /// A language the voice pack does not cover: Apple's speech recognition understands it.
    private var appleLanguageRow: some View {
        let allowed = appState.permissions.speechRecognition
        return SettingsRow(
            title: "Speech recognition",
            detail: allowed
                ? "Commands in \(plan.languageName) are recognized on this Mac by Apple's speech recognition. Earlybird hears the wake phrase."
                : "Commands in \(plan.languageName) need Apple's speech recognition. Allow it so Benson understands them.",
            detailTint: allowed ? nil : .orange,
            entry: SettingsIndex.voicePack
        ) {
            if allowed {
                SettingsStatusBadge(text: "Ready", systemImage: "checkmark", tint: .green)
            } else {
                Button("Allow…") {
                    SettingsActions.requestSpeechRecognition(appState)
                }
            }
        }
    }

    /// Where commands are turned into text. The wake word and the live preview always stay on this Mac.
    @ViewBuilder
    private var transcriptionRow: some View {
        Picker(selection: $appState.transcriptionMode) {
            ForEach(TranscriptionMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        } label: {
            SettingLabel(title: "Transcription", detail: appState.transcriptionMode.detail)
        }
        .accessibilityLabel("Transcription")
        .settingAnchor(SettingsIndex.transcription)

        if appState.transcriptionMode.sendsAudio {
            if let provider = appState.cloudTranscriptionProvider {
                if provider != .openRouter {
                    SettingsNote(text: "Uses your \(provider.label) key, because no OpenRouter key is saved.")
                }
            } else {
                SettingsNote(
                    text: "This needs an OpenRouter key, under Model & Keys. Until one is saved, speech stays on this Mac.",
                    systemImage: "info.circle"
                )
            }
        }
    }

    private var speechSection: some View {
        Section {
            if plan.usesVoicePack {
                voicePackRow
            } else {
                appleLanguageRow
            }
            transcriptionRow
        } header: {
            Text("Speech recognition")
        } footer: {
            Text("Benson ignores talk meant for someone else, needs the wake phrase while media plays, and stops listening while the Mac is locked.")
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Replies

    /// Voices that can speak with their own engine in this build, plus the current choice.
    private var selectableVoiceChoices: [DarianVoiceChoice] {
        var list: [DarianVoiceChoice] = [.off, .system]
        for choice in [DarianVoiceChoice.pico, .nano, .clear] where DarianTTSPlayer.helperURL(for: choice) != nil {
            list.append(choice)
        }
        if !list.contains(appState.voiceReplyChoice) {
            list.append(appState.voiceReplyChoice)
        }
        return list
    }

    private var replyVoiceDetail: String {
        if appState.voiceReplyChoice == .system {
            return "The macOS system voice. For a more natural sound, add an Enhanced or Premium voice in Accessibility > Spoken Content."
        }
        if appState.voiceReplyChoice != .off && DarianTTSPlayer.helperURL(for: appState.voiceReplyChoice) == nil {
            return "The \(appState.voiceReplyChoice.displayName) voice is not bundled in this build, so Benson speaks with the macOS system voice."
        }
        if appState.voiceReplyChoice == .off {
            return "Benson answers in a card only."
        }
        return "Benson reads its replies aloud with this voice."
    }

    /// True when this build has no voice besides the system one, so spoken replies are a plain switch.
    private var onlySystemVoice: Bool {
        selectableVoiceChoices.allSatisfy { $0 == .off || $0 == .system }
    }

    private var previewButton: some View {
        Button {
            DarianTTSPlayer.shared.speak(
                "Ready whenever you need me.",
                voice: appState.voiceReplyChoice
            )
        } label: {
            Image(systemName: "speaker.wave.2.fill")
        }
        .help("Preview the \(appState.voiceReplyChoice.displayName) voice")
        .accessibilityLabel("Preview voice")
    }

    private var repliesSection: some View {
        Section("Replies") {
            if onlySystemVoice {
                SettingsToggleWithAccessory(
                    title: "Speak replies",
                    detail: appState.voiceReplyChoice == .off
                        ? "Benson answers in a card only."
                        : "Benson reads its replies aloud with the macOS system voice. Add an Enhanced or Premium voice in Accessibility > Spoken Content for a more natural sound.",
                    isOn: Binding(
                        get: { appState.voiceReplyChoice != .off },
                        set: { appState.voiceReplyChoice = $0 ? .system : .off }
                    ),
                    entry: SettingsIndex.replyVoice
                ) {
                    if appState.voiceReplyChoice != .off {
                        previewButton
                    }
                }
            } else {
                LabeledContent {
                    HStack(spacing: 8) {
                        if appState.voiceReplyChoice != .off {
                            previewButton
                        }
                        Picker("Reply voice", selection: $appState.voiceReplyChoice) {
                            ForEach(selectableVoiceChoices) { choice in
                                Text(choice.displayName).tag(choice)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Reply voice")
                    }
                } label: {
                    SettingLabel(title: "Reply voice", detail: replyVoiceDetail)
                }
                .settingAnchor(SettingsIndex.replyVoice)
            }

            SettingsToggle(
                title: "Sound chimes",
                detail: "Subtle sounds when Benson wakes, finishes a task or needs you to confirm.",
                isOn: $appState.enableChimes,
                entry: SettingsIndex.soundChimes
            )
        }
    }

    // MARK: - Microphone

    private var microphoneSection: some View {
        Section("Microphone") {
            LabeledContent {
                HStack(spacing: 8) {
                    Button {
                        inputDevices = AudioInputDevices.availableInputs()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Refresh the list of microphones")
                    .accessibilityLabel("Refresh microphones")
                    Picker("Microphone", selection: $appState.preferredInputDeviceUID) {
                        Text("System Default").tag("")
                        ForEach(inputDevices) { device in
                            Text(device.name).tag(device.uid)
                        }
                        // A saved device that is unplugged stays selectable so the choice is not lost.
                        if !appState.preferredInputDeviceUID.isEmpty,
                           !inputDevices.contains(where: { $0.uid == appState.preferredInputDeviceUID }) {
                            Text("Saved device (not connected)").tag(appState.preferredInputDeviceUID)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Microphone")
                }
            } label: {
                SettingLabel(
                    title: "Microphone",
                    detail: "The input Benson listens on. On System Default, Benson uses the Mac's own mic while AirPods or other Bluetooth headphones are connected, so they keep full-quality sound."
                )
            }
            .settingAnchor(SettingsIndex.microphone)
        }
    }

    // MARK: - Voice ID and echo cancellation

    private var speakerStatusIsWarning: Bool {
        let note = appState.speakerStatusNote.lowercased()
        return note.contains("failed") || note.contains("blocked") || note.contains("could not")
            || note.contains("requires") || note.contains("enable wake listening")
    }

    private var speakerVerifierSubtitle: String {
        if !SpeakerVerifierController.isSupportedOnThisOS {
            return "Requires macOS 15 or later."
        }
        if !appState.speakerStatusNote.isEmpty {
            return appState.speakerStatusNote
        }
        if appState.isSpeakerEnrollingPhrase {
            return "Listening (~2.8 s)… speak naturally in your normal voice."
        }
        if appState.isSpeakerEnrolled {
            return "Enrolled. Follow-ups need no name, and other voices are ignored. Stores a ~1 KB fingerprint on this Mac, never audio."
        }
        return "Lets you follow up without saying the name, and ignores other voices. Stores a ~1 KB fingerprint on this Mac, never audio."
    }

    private var enhancerStatusIsWarning: Bool {
        let note = appState.enhancerStatusNote.lowercased()
        return note.contains("failed") || note.contains("blocked") || note.contains("requires")
    }

    private var speechEnhancerSubtitle: String {
        if !SystemAudioLoopback.isSupported {
            return "Requires macOS 14.2 or later."
        }
        if !appState.enhancerStatusNote.isEmpty {
            return appState.enhancerStatusNote
        }
        return "Hears you over music or video from the Mac's speakers, so follow-ups work without the wake phrase. Needs a 19 MB download and audio-capture permission."
    }

    private var voiceIDSection: some View {
        Section {
            SettingsToggleWithAccessory(
                title: "Voice ID",
                detail: speakerVerifierSubtitle,
                detailTint: speakerStatusIsWarning ? .orange : nil,
                isOn: $appState.useSpeakerVerification,
                isToggleEnabled: SpeakerVerifierController.isSupportedOnThisOS,
                entry: SettingsIndex.voiceID
            ) {
                if SpeakerVerifierController.isSupportedOnThisOS {
                    speakerVerifierActionControl
                }
            }
        } header: {
            Text("Voice ID (Beta)")
        }
    }

    @ViewBuilder
    private var speakerVerifierActionControl: some View {
        if !appState.isSpeakerModelInstalled {
            if appState.isSpeakerDownloading {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Downloading Voice ID model")
            } else {
                Button("Download (~8 MB)") {
                    SettingsActions.downloadSpeakerModel(appState)
                }
            }
        } else if !appState.isSpeakerEnrolled {
            if appState.isSpeakerEnrollingPhrase {
                ProgressView().controlSize(.small)
                    .accessibilityLabel("Recording phrase")
            } else {
                Button("Record Phrase (\(appState.speakerEnrollProgress)/\(SpeakerVerifierController.requiredEnrollmentPhrases))") {
                    SettingsActions.recordSpeakerEnrollmentPhrase(appState)
                }
            }
        } else {
            Button("Clear", role: .destructive) {
                SettingsActions.clearSpeakerProfile(appState)
            }
            .accessibilityLabel("Clear Voice ID profile")
        }
    }

    // MARK: - Advanced: audio

    private var advancedAudioSection: some View {
        Section("Audio") {
            SettingsToggleWithAccessory(
                title: "Echo cancellation (Beta)",
                detail: speechEnhancerSubtitle,
                detailTint: enhancerStatusIsWarning ? .orange : nil,
                isOn: $appState.useSpeechEnhancement,
                isToggleEnabled: SystemAudioLoopback.isSupported,
                entry: SettingsIndex.echoCancellation
            ) {
                if SystemAudioLoopback.isSupported && !appState.isEnhancerModelInstalled {
                    if appState.isEnhancerDownloading {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel("Downloading echo cancellation model")
                    } else {
                        Button("Download (~19 MB)") {
                            SettingsActions.downloadEnhancerModel(appState)
                        }
                    }
                }
            }
            SettingsToggle(
                title: "Remember recent Mac audio",
                detail: "Optional. Keeps the last 90 seconds in memory only, cleared on sleep and transcribed only when you ask.",
                isOn: $appState.enableSystemAudioEar,
                entry: SettingsIndex.rememberMacAudio
            )
        }
    }
}
