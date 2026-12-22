import AppKit
import AVFoundation
import Security
import ServiceManagement
import Speech
import SwiftUI

/// Neutral first-run & voice-pack setup window matching macOS Light/Dark appearance automatically.
@MainActor
public final class OnboardingWindowController: NSObject, NSWindowDelegate {
    public static let shared = OnboardingWindowController()

    private var window: NSWindow?

    private override init() {
        super.init()
    }

    /// Returns `true` when voice-pack downloads are still missing. Smart speech detection (Silero) always needs
    /// its model. The Parakeet voice pack is needed when it transcribes commands: Earlybird modes, in a language
    /// it covers (`usesVoicePack`). Apple's speech recognition needs no download.
    public nonisolated static func needsVoicePack(
        sttMode: STTProviderMode,
        isParakeetInstalled: Bool,
        isSileroVADInstalled: Bool,
        usesVoicePack: Bool = SpeechLanguagePlan.current.usesVoicePack
    ) -> Bool {
        let needsSilero = !isSileroVADInstalled
        let needsParakeet: Bool
        switch sttMode {
        case .earlybird, .parakeet:
            needsParakeet = usesVoicePack && !isParakeetInstalled
        case .appleLocal:
            needsParakeet = false
        }
        return needsSilero || needsParakeet
    }

    /// Title of the voice step's main button. Setup never waits for the voice pack: the button always
    /// finishes setup, and a missing pack starts (or keeps) downloading in the background.
    public nonisolated static let voiceStepPrimaryTitle = "Finish Setup"

    /// Detail line for the voice pack while setup is open: what is happening and that voice already works.
    /// `progress` is the download fraction when known.
    public nonisolated static func voicePackDetail(
        isInstalled: Bool,
        isDownloading: Bool,
        progress: Double?,
        statusNote: String,
        packName: String
    ) -> String {
        if isInstalled { return "Installed. Runs on the Apple Neural Engine ($0, offline)." }
        func sentence(_ raw: String) -> String {
            var text = raw
            while text.hasSuffix("…") || text.hasSuffix(".") { text.removeLast() }
            return text + "."
        }
        let note = statusNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if isDownloading {
            if !note.isEmpty { return "\(sentence(note)) You can finish setup now." }
            if let progress { return "Downloading \(packName): \(Int((progress * 100).rounded()))%. You can finish setup now." }
            return "Downloading \(packName). You can finish setup now."
        }
        if note.hasPrefix("Download failed") {
            return "\(sentence(note)) Finish Setup tries again in the background."
        }
        return "\(packName) (about 630 MB, $0) downloads in the background after setup. Voice works right away and gets more accurate when it finishes."
    }

    /// One line for the last setup screen while the voice pack is still on its way, or nil once it is ready.
    public nonisolated static func voicePackPendingNote(isInstalled: Bool, isDownloading: Bool, progress: Double?) -> String? {
        guard !isInstalled else { return nil }
        let percent = progress.map { " (\(Int(($0 * 100).rounded()))%)" } ?? ""
        let lead = isDownloading ? "The voice pack is downloading\(percent)." : "The voice pack will download in the background."
        return "\(lead) Voice and typed commands work now; voice gets more accurate when it finishes. Progress is in the menu bar and Settings > Voice."
    }

    // MARK: - Background voice pack

    private nonisolated static let pendingVoicePackKey = "jarvis.onboarding.voicePackPending"

    /// Set when setup finished before the voice pack did, so the download resumes after a relaunch.
    public nonisolated static var isVoicePackPendingFromSetup: Bool {
        get { UserDefaults.standard.bool(forKey: pendingVoicePackKey) }
        set { UserDefaults.standard.set(newValue, forKey: pendingVoicePackKey) }
    }

    /// Starts any missing voice-pack models the current speech settings need. Typed commands never
    /// wait for them, and voice keeps using the built-in engine (Earlybird, or Apple Speech) meanwhile.
    public static func startMissingVoicePackDownloads(_ state: AppState) {
        let missing = needsVoicePack(
            sttMode: state.sttMode,
            isParakeetInstalled: state.isParakeetInstalled,
            isSileroVADInstalled: state.isSileroVADInstalled
        )
        guard missing else {
            isVoicePackPendingFromSetup = false
            return
        }
        isVoicePackPendingFromSetup = true
        if !state.isSileroVADInstalled && !state.isSileroVADDownloading {
            SileroVADController.shared.downloadAndLoad()
        }
        let needsParakeet = (state.sttMode == .earlybird || state.sttMode == .parakeet)
            && SpeechLanguagePlan.current.usesVoicePack
        if needsParakeet && !state.isParakeetInstalled && !state.isParakeetDownloading {
            ParakeetLocalSTT.shared.downloadModel()
        }
    }

    /// After a relaunch, resumes a voice-pack download that setup started but did not see finish.
    public static func resumeBackgroundVoicePackIfNeeded(_ state: AppState) {
        guard state.hasCompletedOnboarding, isVoicePackPendingFromSetup else { return }
        state.appendLog("Voice pack: resuming the download started during setup")
        startMissingVoicePackDownloads(state)
    }

    private var wasVoicePackDownloading = false

    /// Follows a voice-pack download that setup handed to the background: clears the pending flag once
    /// the pack is ready, and says so (with a retry) if the download stops while setup is closed.
    public func trackBackgroundVoicePack(_ state: AppState) {
        let downloading = state.isParakeetDownloading || state.isSileroVADDownloading
        defer { wasVoicePackDownloading = downloading }
        guard Self.isVoicePackPendingFromSetup, state.hasCompletedOnboarding else { return }
        let missing = Self.needsVoicePack(
            sttMode: state.sttMode,
            isParakeetInstalled: state.isParakeetInstalled,
            isSileroVADInstalled: state.isSileroVADInstalled
        )
        if !missing {
            Self.isVoicePackPendingFromSetup = false
            state.appendLog("Voice pack ready: voice now uses the more accurate engine")
            return
        }
        guard wasVoicePackDownloading, !downloading, window == nil else { return }
        state.showReply(
            "The voice pack download stopped. Voice still works with the built-in engine, and Benson tries again next time it starts.",
            autoHideAfter: 12,
            speak: false,
            actionLabel: "Retry"
        ) {
            OnboardingWindowController.startMissingVoicePackDownloads(AppState.shared)
        }
    }

    /// Returns the initial onboarding step to auto-present on launch (`0` = Welcome, `4` = Voice Pack),
    /// or `nil` when onboarding should stay hidden.
    /// Never reopens onboarding once `hasCompletedOnboarding` is true.
    public nonisolated static func autoPresentStep(
        hasCompletedOnboarding: Bool,
        needsSetup: Bool,
        needsVoicePack: Bool
    ) -> Int? {
        if hasCompletedOnboarding { return nil }
        if needsSetup { return 0 }
        if needsVoicePack { return OnboardingStep.voicePack }
        return nil
    }

    public func show(startStep: Int = 0) {
        if let existing = window {
            existing.delegate = nil
            existing.close()
            window = nil
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 536),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isOpaque = false
        win.backgroundColor = .clear
        win.isReleasedWhenClosed = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.delegate = self

        let rootView = OnboardingRootView(
            appState: AppState.shared,
            initialStep: startStep,
            onClose: { [weak self] in
                self?.close()
            }
        )
        let hosting = NSHostingView(rootView: rootView)
        hosting.frame = NSRect(x: 0, y: 0, width: 460, height: 536)
        win.contentView = hosting
        win.center()
        win.makeKeyAndOrderFront(nil)
        NSApp.activate()
        self.window = win
    }

    public func close() {
        window?.close()
        window = nil
    }

    public func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// The steps after Welcome (0), the model (1) and permissions (2).
enum OnboardingStep {
    static let updates = 3
    static let voicePack = 4
    static let done = 5
}

// MARK: - Neutral Apple/OpenAI Palette

struct OnboardingPalette {
    let isDark: Bool

    var bg: Color { isDark ? Color(white: 0.055) : Color(white: 0.985) }
    var surface: Color { isDark ? Color(white: 0.095) : Color.white }
    var surfaceSelected: Color { isDark ? Color(white: 0.125) : Color.white }
    var fieldBg: Color { isDark ? Color(white: 0.09) : Color.white }

    var border: Color { isDark ? Color.white.opacity(0.085) : Color.black.opacity(0.085) }
    var borderStrong: Color { isDark ? Color.white.opacity(0.26) : Color.black.opacity(0.32) }

    var textPrimary: Color { isDark ? Color.white.opacity(0.95) : Color.black.opacity(0.90) }
    var textSecondary: Color { isDark ? Color.white.opacity(0.55) : Color.black.opacity(0.54) }
    var textTertiary: Color { isDark ? Color.white.opacity(0.36) : Color.black.opacity(0.38) }

    var primaryBg: Color { isDark ? Color.white : Color(white: 0.08) }
    var primaryFg: Color { isDark ? Color.black : Color.white }
    var primaryMutedBg: Color { isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.075) }
    var primaryMutedFg: Color { isDark ? Color.white.opacity(0.84) : Color.black.opacity(0.80) }

    var secondaryBg: Color { isDark ? Color.white.opacity(0.075) : Color.black.opacity(0.05) }
    var secondaryFg: Color { isDark ? Color.white.opacity(0.78) : Color.black.opacity(0.74) }

    var segmentTrack: Color { isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.055) }
    var segmentSelectedBg: Color { isDark ? Color(white: 0.19) : Color.white }
    var segmentSelectedBorder: Color { isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06) }
    var segmentSelectedFg: Color { isDark ? Color.white : Color.black.opacity(0.90) }

    var dotActive: Color { isDark ? Color.white.opacity(0.90) : Color.black.opacity(0.84) }
    var dotInactive: Color { isDark ? Color.white.opacity(0.18) : Color.black.opacity(0.15) }

    var badgeBg: Color { isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055) }
    var badgeFg: Color { isDark ? Color.white.opacity(0.56) : Color.black.opacity(0.52) }

    var iconTileBg: Color { isDark ? Color.white.opacity(0.065) : Color.black.opacity(0.045) }
    var iconTileFg: Color { isDark ? Color.white.opacity(0.82) : Color.black.opacity(0.76) }

    var cardShadow: Color { isDark ? Color.clear : Color.black.opacity(0.035) }
    var replyCardBg: Color { isDark ? Color(white: 0.105) : Color.white }
    var replyCardShadow: Color { isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.09) }
}

private enum OnboardingProvider: String, CaseIterable, Identifiable {
    case openRouter = "OpenRouter"
    case anthropic = "Anthropic"
    case openAI = "OpenAI"
    case local = "Local"
    var id: String { rawValue }
}

private enum OnboardingPreviewStage: Equatable {
    case idle, listening, thinking, opening, replied
}

// MARK: - Root View

struct OnboardingRootView: View {
    @ObservedObject var appState: AppState
    let initialStep: Int
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    @State private var step: Int
    @State private var goingForward: Bool = true
    /// The question about automatic updates is a step only while it is still open.
    private let asksAboutUpdates: Bool

    // Step 0 preview
    @State private var previewStage: OnboardingPreviewStage = .idle
    @State private var previewTask: Task<Void, Never>?

    // Step 1 provider / API key
    @State private var provider: OnboardingProvider
    @State private var apiKeyInput: String = ""
    @State private var localHostInput: String
    @State private var localModelInput: String
    @State private var localKeyInput: String = ""
    @State private var keyError: String? = nil
    @State private var isCheckingKey: Bool = false
    /// Set after a key was rejected once, so a second press continues anyway.
    @State private var allowContinueDespiteKeyProblem: Bool = false
    @State private var lastRejectedKey: String? = nil
    @State private var keyValidationGeneration: Int = 0
    @StateObject private var openRouterSignIn = OpenRouterSignInController()

    // Voice pack step
    @State private var downloadError: String? = nil
    @State private var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @State private var launchAtLoginNote: String? = nil

    /// - Parameter openingStep: for snapshots, a later step of a setup that began at `initialStep`.
    init(
        appState: AppState,
        initialStep: Int,
        openingStep: Int? = nil,
        asksAboutUpdates: Bool = UpdateQuestion.isOpen,
        onClose: @escaping () -> Void
    ) {
        self.appState = appState
        self.asksAboutUpdates = asksAboutUpdates
        self.initialStep = initialStep
        self.onClose = onClose
        self._step = State(initialValue: openingStep ?? initialStep)
        let initialProv: OnboardingProvider = {
            switch appState.providerChoice {
            case .openAI: return .openAI
            case .openRouter: return .openRouter
            case .custom: return .local
            case .anthropic, .auto:
                // With no key saved yet, start on OpenRouter: signing in takes one browser approval.
                let anyCloudKey = appState.hasAnthropicKey || appState.hasOpenAIKey || appState.hasOpenRouterKey
                return anyCloudKey ? .anthropic : .openRouter
            }
        }()
        self._provider = State(initialValue: initialProv)
        let savedURL = appState.customBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let isLocal = CustomOpenAIClient.resolvedEndpointURL(from: savedURL).map(CustomOpenAIClient.isLocalEndpoint) ?? false
        self._localHostInput = State(initialValue: isLocal ? savedURL : "http://localhost:11434/v1")
        let savedModel = appState.customModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        self._localModelInput = State(initialValue: isLocal && !savedModel.isEmpty ? savedModel : "qwen3.5:9b")
    }

    private var isDark: Bool { colorScheme == .dark }
    private var p: OnboardingPalette { OnboardingPalette(isDark: isDark) }

    private var selectedKeySaved: Bool {
        switch provider {
        case .anthropic: return appState.hasAnthropicKey
        case .openAI: return appState.hasOpenAIKey
        case .openRouter: return appState.hasOpenRouterKey
        case .local:
            let modelOK = !localModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let endpointOK = CustomOpenAIClient.resolvedEndpointURL(from: localHostInput).map(CustomOpenAIClient.isLocalEndpoint) ?? false
            return modelOK && endpointOK
        }
    }

    private var hasKeyOrLocalReady: Bool {
        if selectedKeySaved { return true }
        if provider == .local { return false }
        return apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).count >= 6
    }

    private var allPermsGranted: Bool {
        appState.permissions.microphone && appState.permissions.accessibility && appState.permissions.screenRecording
    }

    /// The voice pack transcribes commands in the speech language (Apple's speech recognition does otherwise).
    private var requiresParakeet: Bool {
        (appState.sttMode == .earlybird || appState.sttMode == .parakeet) && SpeechLanguagePlan.current.usesVoicePack
    }

    private func go(to next: Int) {
        keyValidationGeneration &+= 1
        isCheckingKey = false
        previewTask?.cancel()
        previewTask = nil
        previewStage = .idle
        goingForward = next >= step
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            // Reduce Motion: swap steps without the sliding spring (HIG "Motion").
            step = next
        } else {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.90)) {
                step = next
            }
        }
    }

    private func stepTransition() -> AnyTransition {
        let insertion = AnyTransition.move(edge: goingForward ? .trailing : .leading).combined(with: .opacity)
        let removal = AnyTransition.move(edge: goingForward ? .leading : .trailing).combined(with: .opacity)
        return .asymmetric(insertion: insertion, removal: removal)
    }

    var body: some View {
        ZStack {
            p.bg.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar

                ZStack {
                    switch step {
                    case 0:
                        welcomeStep.transition(stepTransition())
                    case 1:
                        apiKeyStep.transition(stepTransition())
                    case 2:
                        permissionsStep.transition(stepTransition())
                    case OnboardingStep.updates:
                        updatesStep.transition(stepTransition())
                    case OnboardingStep.voicePack:
                        voicePackStep.transition(stepTransition())
                    default:
                        doneStep.transition(stepTransition())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }
            .padding(.horizontal, 28)
            .padding(.top, 10)
            .padding(.bottom, 26)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .ignoresSafeArea()
        .onAppear {
            appState.refreshKeychainStatus()
            appState.isSileroVADInstalled = SileroVADController.isModelCachedOnDisk()
            ParakeetLocalSTT.shared.refreshInstallState()
            refreshPermissions()
        }
        .onDisappear {
            previewTask?.cancel()
        }
        .task(id: step) {
            guard step == 2 else { return }
            while !Task.isCancelled {
                refreshPermissions()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    // MARK: - Top Bar

    private var dottedSteps: [Int] {
        asksAboutUpdates ? [1, 2, OnboardingStep.updates, OnboardingStep.voicePack] : [1, 2, OnboardingStep.voicePack]
    }

    private var topBar: some View {
        HStack {
            Spacer().frame(width: 44)
            Spacer()
            if dottedSteps.contains(step) && initialStep == 0 {
                HStack(spacing: 7) {
                    ForEach(dottedSteps, id: \.self) { idx in
                        Circle()
                            .fill(idx <= step ? p.dotActive : p.dotInactive)
                            .frame(width: 5.5, height: 5.5)
                    }
                }
                .animation(.easeInOut(duration: 0.22), value: step)
                .transition(.opacity)
            }
            Spacer()
            Spacer().frame(width: 44)
        }
        .frame(height: 24)
    }

    // MARK: - Step 0: Welcome

    private var welcomeStep: some View {
        VStack(spacing: 0) {
            Spacer()

            BensonMark(size: 86, motion: .breathing)
                .accessibilityHidden(true)
                .padding(.bottom, 24)

            Text("Meet Benson")
                .font(.system(size: 27, weight: .semibold))
                .tracking(-0.5)
                .foregroundStyle(p.textPrimary)

            Text("Hands-free voice control for your Mac.\nLocal speech, your own API key.")
                .font(.system(size: 14))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .padding(.top, 9)
                .padding(.horizontal, 12)

            ZStack {
                if previewStage != .idle {
                    miniPreviewCard
                        .transition(.scale(scale: 0.96).combined(with: .opacity))
                }
            }
            .frame(height: previewStage == .idle ? 20 : 88)
            .padding(.top, 18)
            .animation(.spring(response: 0.30, dampingFraction: 0.86), value: previewStage)

            Spacer()

            VStack(spacing: 10) {
                Button { go(to: 1) } label: {
                    Text("Get Started")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(p.primaryFg)
                        .frame(maxWidth: .infinity)
                        .frame(height: 41)
                        .background(Capsule().fill(p.primaryBg))
                }
                .buttonStyle(.plain)

                Button { runMiniPreview() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: previewStage == .idle ? "play.fill" : "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                        Text(previewStage == .idle ? "Play preview" : "Replay preview")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(p.textSecondary)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var miniPreviewCard: some View {
        switch previewStage {
        case .idle:
            EmptyView()
        case .listening, .thinking, .opening:
            let label = previewStage == .listening ? "Listening" : (previewStage == .thinking ? "Thinking" : "Opening")
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text(label)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Color.white)
                    ZStack {
                        Circle().fill(Color.white).frame(width: 17, height: 17)
                        RoundedRectangle(cornerRadius: 2).fill(Color.black).frame(width: 6, height: 6)
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 5)
                .padding(.vertical, 4.5)
                .background(
                    Capsule()
                        .fill(Color.black.opacity(0.90))
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75))
                )
                .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.16), radius: 10, y: 4)

                Text(previewStage == .listening ? "\"Benson, open YouTube\"" : "Handled locally")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textTertiary)
            }
        case .replied:
            VStack(alignment: .leading, spacing: 3) {
                Text("Benson")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(p.textSecondary)
                Text("Opened YouTube. Replies stream into a small card like this.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(p.textPrimary)
                    .lineSpacing(2)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: 310, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(p.replyCardBg)
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
            )
            .shadow(color: p.replyCardShadow, radius: 12, y: 5)
        }
    }

    private func runMiniPreview() {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            previewStage = .listening
            try? await Task.sleep(nanoseconds: 950_000_000)
            guard !Task.isCancelled else { return }
            previewStage = .thinking
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            previewStage = .opening
            try? await Task.sleep(nanoseconds: 650_000_000)
            guard !Task.isCancelled else { return }
            previewStage = .replied
        }
    }

    // MARK: - Step 1: API Key

    private var apiKeyStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHeader(
                title: "Connect a model",
                subtitle: "Tuned best for Claude Haiku 5.5. Local models are experimental."
            )
            .padding(.top, 22)

            HStack(spacing: 3) {
                ForEach(OnboardingProvider.allCases) { item in
                    let selected = provider == item
                    Button {
                        withAnimation(.snappy(duration: 0.20)) {
                            keyValidationGeneration &+= 1
                            isCheckingKey = false
                            openRouterSignIn.cancel()
                            provider = item
                            apiKeyInput = ""
                            keyError = nil
                            allowContinueDespiteKeyProblem = false
                            lastRejectedKey = nil
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? p.segmentSelectedFg : p.textSecondary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(
                                Capsule()
                                    .fill(selected ? p.segmentSelectedBg : Color.clear)
                                    .overlay(Capsule().strokeBorder(selected ? p.segmentSelectedBorder : Color.clear, lineWidth: 0.6))
                                    .shadow(color: selected && !isDark ? Color.black.opacity(0.07) : Color.clear, radius: 2, y: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isCheckingKey)
                }
            }
            .padding(3)
            .background(Capsule().fill(p.segmentTrack))
            .opacity(isCheckingKey ? 0.65 : 1.0)
            .padding(.top, 24)

            if provider == .local {
                let isGemini = localHostInput.lowercased().contains("googleapis.com")
                    || localHostInput.lowercased().contains("gemini")
                    || localModelInput.lowercased().contains("gemini")
                VStack(alignment: .leading, spacing: 12) {
                    inputField(label: "Endpoint URL", placeholder: "http://localhost:11434/v1", text: $localHostInput, isSecure: false)
                    inputField(label: "Model ID", placeholder: "qwen3.5:9b", text: $localModelInput, isSecure: false)
                    inputField(label: "API Key (optional)", placeholder: "Only if your server requires one", text: $localKeyInput, isSecure: true)
                    // With three fields the page is full, so an error takes the hint's place.
                    if keyError == nil {
                        Text(isGemini
                             ? "Experimental. Gemini uses 0-1000 click coordinates automatically. Benson is tuned best for Claude Haiku 5.5."
                             : "Experimental. Ollama, LM Studio and MLX need no key. Smaller local models miss clicks more often than Haiku 5.5.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(p.textTertiary)
                    }
                }
                .padding(.top, 20)
            } else {
                let (placeholder, modelHint) = cloudKeyDetails
                let offersSignIn = provider == .openRouter && !selectedKeySaved
                VStack(alignment: .leading, spacing: 8) {
                    if offersSignIn {
                        openRouterSignInBlock
                            .padding(.bottom, 12)
                    }
                    Text(offersSignIn ? "Or paste a key" : "\(provider.rawValue) API key")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.textSecondary)

                    if selectedKeySaved && apiKeyInput.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(Color.green)
                            Text("Saved in macOS Keychain")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(p.textPrimary)
                            Spacer()
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(p.fieldBg)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.border, lineWidth: 0.85))
                        )
                    } else {
                        HStack(spacing: 8) {
                            SecureField(placeholder, text: $apiKeyInput)
                                .textFieldStyle(.plain)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(p.textPrimary)
                                .disabled(isCheckingKey)
                                .onChange(of: apiKeyInput) { _, _ in
                                    keyValidationGeneration &+= 1
                                    allowContinueDespiteKeyProblem = false
                                    lastRejectedKey = nil
                                    keyError = nil
                                }
                            if isCheckingKey {
                                ProgressView()
                                    .controlSize(.small)
                                    .accessibilityLabel("Checking key")
                            }
                        }
                        .padding(.horizontal, 12)
                        .frame(height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(p.fieldBg)
                                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.border, lineWidth: 0.85))
                        )
                        .shadow(color: p.cardShadow, radius: 1.5, y: 1)
                    }

                    Text(modelHint)
                        .font(.system(size: 12))
                        .foregroundStyle(p.textTertiary)
                        .padding(.top, 2)
                }
                .padding(.top, 22)
            }

            if let err = keyError {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.orange)
                    .padding(.top, 10)
            }

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(p.textTertiary)
                Text("Stored in macOS Keychain. Sent only to your chosen provider.")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
            }
            .padding(.bottom, 16)

            footerNav(
                backStep: 0,
                backDisabled: isCheckingKey || openRouterSignIn.isWaiting,
                primaryTitle: isCheckingKey
                    ? "Checking key…"
                    : (allowContinueDespiteKeyProblem ? "Continue anyway" : (hasKeyOrLocalReady ? "Continue" : "Skip for now")),
                primaryHighlighted: hasKeyOrLocalReady && !isCheckingKey,
                primaryDisabled: isCheckingKey || openRouterSignIn.isWaiting,
                primaryAction: { commitProviderAndContinue() }
            )
        }
    }

    /// The main way to connect: approve Benson on openrouter.ai and the key arrives by itself.
    private var openRouterSignInBlock: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button {
                startOpenRouterSignIn()
            } label: {
                HStack(spacing: 8) {
                    if openRouterSignIn.isWaiting {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(openRouterSignIn.isWaiting ? "Waiting for your browser…" : "Sign in with OpenRouter")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundStyle(openRouterSignIn.isWaiting ? p.primaryMutedFg : p.primaryFg)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(Capsule().fill(openRouterSignIn.isWaiting ? p.primaryMutedBg : p.primaryBg))
            }
            .buttonStyle(.plain)
            .disabled(openRouterSignIn.isWaiting || isCheckingKey)
            .accessibilityHint("Opens OpenRouter in your browser")

            HStack(spacing: 6) {
                if let failure = openRouterSignIn.failureMessage {
                    Text(failure)
                        .foregroundStyle(Color.orange)
                } else {
                    Text(openRouterSignIn.isWaiting
                         ? "Approve Benson in your browser, then come back here."
                         : "Opens your browser. Benson keeps the new key in your Keychain.")
                        .foregroundStyle(p.textTertiary)
                }
                Spacer(minLength: 4)
                if openRouterSignIn.isWaiting {
                    Button("Cancel") { openRouterSignIn.cancel() }
                        .buttonStyle(.plain)
                        .foregroundStyle(p.textSecondary)
                }
            }
            .font(.system(size: 11.5))
        }
    }

    private func startOpenRouterSignIn() {
        keyValidationGeneration &+= 1
        isCheckingKey = false
        keyError = nil
        allowContinueDespiteKeyProblem = false
        lastRejectedKey = nil
        apiKeyInput = ""
        openRouterSignIn.start { _ in
            appState.providerChoice = .openRouter
        }
    }

    private var cloudKeyDetails: (String, String) {
        switch provider {
        case .anthropic: return ("sk-ant-api03-...", "Benson is tuned for Claude Haiku 5.5.")
        case .openAI: return ("sk-proj-...", "Uses GPT-6 Luna. Benson is tuned best for Claude Haiku 5.5.")
        case .openRouter: return ("sk-or-v1-...", "Uses \(appState.openRouterModelID). Change models from the Benson menu.")
        case .local: return ("", "")
        }
    }

    private func commitProviderAndContinue() {
        keyError = nil
        switch provider {
        case .anthropic, .openAI, .openRouter:
            let account: KeychainStore.Account
            let choice: LLMProviderChoice
            let validatorProvider: APIKeyValidator.Provider
            switch provider {
            case .anthropic:
                account = .anthropic
                choice = .anthropic
                validatorProvider = .anthropic
            case .openAI:
                account = .openAI
                choice = .openAI
                validatorProvider = .openAI
            case .openRouter:
                account = .openRouter
                choice = .openRouter
                validatorProvider = .openRouter
            case .local:
                return
            }

            let trimmed = apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            appState.providerChoice = choice
            guard !trimmed.isEmpty else {
                go(to: 2)
                return
            }
            if allowContinueDespiteKeyProblem && lastRejectedKey == trimmed {
                // The user saw the warning for this exact key and chose to continue anyway.
                allowContinueDespiteKeyProblem = false
                lastRejectedKey = nil
                apiKeyInput = ""
                go(to: 2)
                return
            }
            let status = KeychainStore.saveWithStatus(trimmed, for: account)
            guard status == errSecSuccess else {
                keyError = KeychainStore.describeError(status)
                return
            }
            appState.refreshKeychainStatus()
            // Check the key now, so a typo shows up here instead of on the first real command.
            allowContinueDespiteKeyProblem = false
            lastRejectedKey = nil
            isCheckingKey = true
            keyValidationGeneration &+= 1
            let generation = keyValidationGeneration
            Task { @MainActor in
                let result = await APIKeyValidator.validate(provider: validatorProvider, key: trimmed)
                guard keyValidationGeneration == generation else { return }
                isCheckingKey = false
                if result.isProblem {
                    keyError = result.note
                    lastRejectedKey = trimmed
                    allowContinueDespiteKeyProblem = true
                } else {
                    apiKeyInput = ""
                    go(to: 2)
                }
            }
        case .local:
            let url = localHostInput.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = localModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !url.isEmpty {
                appState.customBaseURL = url
            }
            if !model.isEmpty {
                appState.customModelID = model
            }
            let localKey = localKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !localKey.isEmpty {
                let status = KeychainStore.saveWithStatus(localKey, for: .custom)
                guard status == errSecSuccess else {
                    keyError = KeychainStore.describeError(status)
                    return
                }
                localKeyInput = ""
                appState.refreshKeychainStatus()
            }
            if selectedKeySaved {
                appState.providerChoice = .custom
            }
            go(to: 2)
        }
    }

    // MARK: - Step 2: Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHeader(
                title: "Allow permissions",
                subtitle: "Benson runs locally and uses three macOS permissions."
            )
            .padding(.top, 22)

            VStack(spacing: 10) {
                permissionRow(
                    icon: "mic.fill",
                    title: "Microphone",
                    detail: "Listen for your wake word and voice commands locally",
                    granted: appState.permissions.microphone,
                    onAllow: { requestMicPermission() }
                )
                permissionRow(
                    icon: "hand.point.up.left.fill",
                    title: "Accessibility",
                    detail: "Click, type, scroll, and read UI labels for you",
                    granted: appState.permissions.accessibility,
                    onAllow: { requestAccessibilityPermission() }
                )
                permissionRow(
                    icon: "macwindow",
                    title: "Screen Recording",
                    detail: "View your screen only when a task needs it",
                    granted: appState.permissions.screenRecording,
                    onAllow: { requestScreenPermission() }
                )
            }
            .padding(.top, 24)

            Spacer()

            HStack(spacing: 6) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
                Text("Privacy Shield masks password managers, keys, and cards before upload.")
                    .font(.system(size: 11))
                    .foregroundStyle(p.textTertiary)
            }
            .padding(.bottom, 16)

            footerNav(
                backStep: 1,
                primaryTitle: allPermsGranted ? "Continue" : "Continue anyway",
                primaryHighlighted: allPermsGranted,
                primaryDisabled: false,
                primaryAction: { go(to: asksAboutUpdates && UpdateQuestion.isOpen ? OnboardingStep.updates : OnboardingStep.voicePack) }
            )
        }
    }

    private func requestMicPermission() {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        if status == .denied || status == .restricted {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                NSWorkspace.shared.open(url)
            }
            refreshPermissions()
        } else {
            Task { @MainActor in
                _ = await WakeAndSTTManager.shared.requestPermissions()
                refreshPermissions()
            }
        }
    }

    private func requestAccessibilityPermission() {
        _ = AccessibilityEngine.shared.isTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    private func requestScreenPermission() {
        _ = ScreenVisionEngine.shared.requestScreenRecordingPermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        refreshPermissions()
    }

    private func refreshPermissions() {
        appState.permissions.microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        appState.permissions.speechRecognition = SFSpeechRecognizer.authorizationStatus() == .authorized
        appState.permissions.accessibility = AccessibilityEngine.shared.isTrusted(prompt: false)
        appState.permissions.screenRecording = ScreenVisionEngine.shared.hasScreenRecordingPermission()
        if appState.permissions.accessibility {
            InputInjector.shared.startHardwareMonitor()
        }
        let canEarlybird = EarlybirdLocalSTT.isAvailableOnDisk() && appState.sttMode.usesEarlybirdTriggerWhenAvailable
        if appState.permissions.microphone && (appState.permissions.speechRecognition || canEarlybird)
            && appState.isWakeListeningEnabled && !WakeAndSTTManager.shared.isRunning {
            WakeAndSTTManager.shared.startListening()
        }
    }

    // MARK: - Step 3: Voice (the offline voice pack downloads in the background; setup never waits for it)

    private var areRequiredVoiceModelsReady: Bool {
        !OnboardingWindowController.needsVoicePack(
            sttMode: appState.sttMode,
            isParakeetInstalled: appState.isParakeetInstalled,
            isSileroVADInstalled: appState.isSileroVADInstalled
        )
    }

    private var isVoicePackBusy: Bool {
        appState.isSileroVADDownloading || (requiresParakeet && appState.isParakeetDownloading)
    }

    private var updatesStep: some View {
        UpdateQuestionView(markSize: 86) { yes in
            appState.updatesAutomatically = yes
            go(to: OnboardingStep.voicePack)
        }
        // Shown counts as asked: closing setup here is a no.
        .onAppear { UpdateQuestion.markAsked() }
    }

    private var voicePackStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            stepHeader(
                title: "Set up your voice",
                subtitle: "Benson uses a one-time offline voice pack (Silero VAD + Parakeet, $0) for fast, accurate speech recognition."
            )
            .padding(.top, 16)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 10) {
                    if requiresParakeet {
                        voicePackRow
                    } else {
                        appleSpeechRow
                    }

                    wakePhraseRow

                    optionalVoiceSafetySection

                    if initialStep == 0 {
                        launchAtLoginRow
                    }

                    if let err = downloadError {
                        Text(err)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.orange)
                            .lineLimit(3)
                    }
                }
                .padding(.top, 14)
                .padding(.bottom, 8)
            }

            footerNav(
                backStep: initialStep == 0 ? 2 : nil,
                primaryTitle: OnboardingWindowController.voiceStepPrimaryTitle,
                primaryHighlighted: true,
                primaryDisabled: false,
                primaryAction: { finishVoiceSetup() }
            )
            .padding(.top, 6)
        }
        .onChange(of: appState.isParakeetDownloading) { _, downloading in
            if !downloading && requiresParakeet && !appState.isParakeetInstalled {
                let note = appState.parakeetStatusNote.trimmingCharacters(in: .whitespacesAndNewlines)
                downloadError = note.isEmpty ? "Download did not finish. Check your connection and try again." : note
            }
        }
    }

    /// The on-device voice pack, with real download progress. It keeps downloading after setup closes.
    private var voicePackRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Voice pack (\(appState.parakeetModelChoice.shortName))")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(p.textPrimary)
                    Text(parakeetDetailLine)
                        .font(.system(size: 11.5))
                        .foregroundStyle(p.textSecondary)
                        .lineLimit(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if areRequiredVoiceModelsReady {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.green)
                        .accessibilityLabel("Installed")
                } else {
                    Text(isVoicePackBusy ? "Downloading…" : "~630 MB")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(p.badgeFg)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(p.badgeBg))
                }
            }
            if isVoicePackBusy {
                if let fraction = appState.parakeetDownloadFraction {
                    ProgressView(value: fraction)
                        .controlSize(.small)
                        .accessibilityLabel("Voice pack download")
                } else {
                    ProgressView()
                        .controlSize(.small)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 2, y: 1)
    }

    /// Speech in a language the voice pack does not cover goes to Apple's on-device speech recognition.
    private var appleSpeechRow: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Apple speech recognition")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                Text(areRequiredVoiceModelsReady
                    ? "Understands \(SpeechLanguagePlan.current.languageName) on this Mac. No voice pack needed."
                    : "Understands \(SpeechLanguagePlan.current.languageName) on this Mac. Downloading speech detection (~2 MB).")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if areRequiredVoiceModelsReady {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.green)
                    .accessibilityLabel("Ready")
            } else {
                Text(isVoicePackBusy ? "Downloading…" : "~2 MB")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(p.badgeFg)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(p.badgeBg))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 2, y: 1)
    }

    /// "Hey Benson" is harder to trigger by accident than the name alone.
    private var wakePhraseRow: some View {
        let presets = VoiceLexicon.active.wake.selectablePhrases
        let current = WakePhraseChoice.from(wakeWord: appState.wakeWord, presets: presets)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Wake phrase")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(p.textPrimary)
                Text("\"Hey Benson\" is harder to trigger by accident")
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                ForEach(presets, id: \.self) { preset in
                    let selected = current == .preset(preset)
                    Button {
                        appState.wakeWord = preset
                    } label: {
                        Text(WakePhraseChoice.displayName(forPreset: preset))
                            .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? p.segmentSelectedFg : p.textSecondary)
                            .padding(.horizontal, 10)
                            .frame(height: 26)
                            .background(Capsule().fill(selected ? p.segmentSelectedBg : Color.clear))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(Capsule().fill(p.segmentTrack))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
    }

    /// Voice ID is Beta and stays off unless chosen here or in Settings. Echo cancellation is under Show advanced
    /// on the Voice page.
    private var optionalVoiceSafetySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Optional (Beta)")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(p.textSecondary)
            betaToggleRow(
                title: "Voice ID",
                detail: SpeakerVerifierController.isSupportedOnThisOS
                    ? "Only act on your voice (~8 MB). Record three short phrases in Settings to finish."
                    : "Only act on your voice. Needs macOS 15 or later.",
                isOn: Binding(
                    get: { appState.useSpeakerVerification },
                    set: { enabled in
                        appState.useSpeakerVerification = enabled
                        if enabled && !appState.isSpeakerModelInstalled {
                            Task { @MainActor in
                                _ = await SpeakerVerifierController.shared.downloadModelIfNeeded { _ in }
                                appState.isSpeakerModelInstalled = SpeakerVerifierController.shared.isModelInstalled
                            }
                        }
                    }
                ),
                enabled: SpeakerVerifierController.isSupportedOnThisOS
            )
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
    }

    private func betaToggleRow(title: String, detail: String, isOn: Binding<Bool>, enabled: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(p.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .disabled(!enabled)
                .accessibilityLabel(title)
        }
    }

    private var launchAtLoginRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Launch at login")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(p.textPrimary)
                Text(launchAtLoginNote ?? "Keep Benson ready in your menu bar")
                    .font(.system(size: 11.5))
                    .foregroundStyle(launchAtLoginNote == nil ? p.textSecondary : Color.orange)
                    .lineLimit(2)
            }
            Spacer()
            Toggle("Launch at login", isOn: Binding(
                get: { launchAtLogin },
                set: { enabled in toggleLaunchAtLogin(enabled) }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
            .controlSize(.small)
            .accessibilityLabel("Launch at login")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
    }

    private var parakeetDetailLine: String {
        OnboardingWindowController.voicePackDetail(
            isInstalled: areRequiredVoiceModelsReady,
            isDownloading: isVoicePackBusy,
            progress: appState.parakeetDownloadFraction,
            statusNote: appState.parakeetStatusNote,
            packName: appState.parakeetModelChoice.shortName
        )
    }

    /// Finishes setup at once. Any missing voice-pack models start (or keep) downloading in the
    /// background; voice uses the built-in engine until they are ready, and typed commands never wait.
    private func finishVoiceSetup() {
        downloadError = nil
        OnboardingWindowController.startMissingVoicePackDownloads(appState)
        appState.hasCompletedOnboarding = true
        go(to: OnboardingStep.done)
    }

    private func toggleLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginNote = nil
        } catch {
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
            launchAtLoginNote = "Requires running Benson.app (enable in System Settings > Login Items)."
        }
    }

    // MARK: - Done

    private var doneStep: some View {
        VStack(spacing: 0) {
            BensonMark(size: 62, showsPointer: false)
                .overlay {
                    Image(systemName: "checkmark")
                        .font(.system(size: 24, weight: .bold))
                        .foregroundStyle(.white)
                }
                .accessibilityHidden(true)
                .padding(.top, 10)
                .padding(.bottom, 12)

            Text("You're all set")
                .font(.system(size: 23, weight: .semibold))
                .tracking(-0.4)
                .foregroundStyle(p.textPrimary)

            Text("Benson lives in your menu bar. Things to try:")
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.top, 5)

            if requiresParakeet, let pending = OnboardingWindowController.voicePackPendingNote(
                isInstalled: areRequiredVoiceModelsReady,
                isDownloading: isVoicePackBusy,
                progress: appState.parakeetDownloadFraction
            ) {
                Text(pending)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textTertiary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 6)
                    .padding(.horizontal, 6)
                    .accessibilityLabel(pending)
            }

            VStack(spacing: 7) {
                tipRow(
                    icon: "waveform",
                    headline: "\"\(WakePhraseChoice.displayName(forPreset: appState.wakeWord.lowercased())), open YouTube\"",
                    detail: "Say it once, then keep talking naturally"
                )
                tipRow(
                    icon: "cursorarrow.rays",
                    headline: "\"What is this?\"",
                    detail: "Explains what is under your cursor"
                )
                tipRow(
                    icon: "repeat",
                    headline: "\"Save that as a skill\"",
                    detail: "After a task, so you can run it again by name"
                )
                tipRow(
                    icon: "command",
                    headline: appState.commandShortcut.name ?? "Open the command bar from Benson’s menu",
                    detail: "Type silently from the notch anytime"
                )
                tipRow(
                    icon: "stop.circle",
                    headline: "To stop Benson",
                    detail: "Press Esc twice, say \"stop\", or click the square on the pill"
                )
            }
            .padding(.top, 14)

            Spacer(minLength: 8)

            Button(action: onClose) {
                Text("Start Using Benson")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(p.primaryFg)
                    .frame(maxWidth: .infinity)
                    .frame(height: 41)
                    .background(Capsule().fill(p.primaryBg))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Shared Helpers

    private func stepHeader(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.35)
                .foregroundStyle(p.textPrimary)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(p.textSecondary)
                .lineSpacing(2)
        }
    }

    private func inputField(label: String, placeholder: String, text: Binding<String>, isSecure: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(p.textSecondary)
            Group {
                if isSecure {
                    SecureField(placeholder, text: text)
                } else {
                    TextField(placeholder, text: text)
                }
            }
            .textFieldStyle(.plain)
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(p.textPrimary)
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(p.fieldBg)
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(p.border, lineWidth: 0.85))
            )
            .shadow(color: p.cardShadow, radius: 1.5, y: 1)
        }
    }

    private func permissionRow(icon: String, title: String, detail: String, granted: Bool, onAllow: @escaping () -> Void) -> some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(p.iconTileBg)
                    .frame(width: 36, height: 36)
                Image(systemName: icon)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(p.iconTileFg)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if granted {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(Color.green)
            } else {
                Button(action: onAllow) {
                    Text("Allow")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p.secondaryFg)
                        .frame(width: 56, height: 27)
                        .background(
                            Capsule()
                                .fill(p.secondaryBg)
                                .overlay(Capsule().strokeBorder(p.border, lineWidth: 0.6))
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 2, y: 1)
    }

    private func tipRow(icon: String, headline: String, detail: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(p.iconTileFg)
                .frame(width: 32, height: 32)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(p.iconTileBg))
            VStack(alignment: .leading, spacing: 1.5) {
                Text(headline)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(p.textPrimary)
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(p.textSecondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(p.surface)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(p.border, lineWidth: 0.8))
        )
        .shadow(color: p.cardShadow, radius: 1.5, y: 1)
    }

    private func footerNav(
        backStep: Int?,
        backDisabled: Bool = false,
        primaryTitle: String,
        primaryHighlighted: Bool,
        primaryDisabled: Bool,
        primaryAction: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            if let backStep {
                Button { go(to: backStep) } label: {
                    Text("Back")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(p.secondaryFg)
                        .frame(width: 82, height: 40)
                        .background(
                            Capsule()
                                .fill(p.secondaryBg)
                                .overlay(Capsule().strokeBorder(p.border, lineWidth: 0.7))
                        )
                }
                .buttonStyle(.plain)
                .disabled(backDisabled)
                .opacity(backDisabled ? 0.55 : 1.0)
            }

            Button(action: primaryAction) {
                Text(primaryTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryHighlighted ? p.primaryFg : p.primaryMutedFg)
                    .frame(maxWidth: .infinity)
                    .frame(height: 40)
                    .background(Capsule().fill(primaryHighlighted ? p.primaryBg : p.primaryMutedBg))
            }
            .buttonStyle(.plain)
            .disabled(primaryDisabled)
            .opacity(primaryDisabled ? 0.65 : 1.0)
        }
    }
}
