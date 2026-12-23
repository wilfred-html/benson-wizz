import Foundation

/// A full pause: Benson does not look, listen, speak or act until the user resumes it.
///
/// Started with Control+Option+P, by voice, or by Benson itself when a password is being typed. It outlasts the task
/// it interrupts and is only ever lifted on purpose: the Resume button, the same shortcut, or a typed "continue".
@MainActor
public final class PrivacyPause {
    public static let shared = PrivacyPause()

    public enum Reason: Sendable {
        case user
        case signIn
    }

    private init() {}

    public func toggle() {
        AppState.shared.isPrivacyPaused ? resume() : pause()
    }

    public func pause(_ reason: Reason = .user) {
        let state = AppState.shared
        guard !state.isPrivacyPaused else { return }
        // First, so nothing that is already on its way gets through.
        ControlGate.shared.pause(.privacy)
        state.isPrivacyPaused = true
        SafetyGate.shared.invalidatePendingConfirmation("Benson was paused")
        JarvisOrchestrator.shared.pauseForUserTakeover(reason == .signIn ? .signIn : .privacy)

        let ears = WakeAndSTTManager.shared
        ears.cancelPendingCloudSTT()
        ears.cancelPendingCaptureForExternalCommand()
        if ears.isRunning { ears.stopListening() }
        state.isSessionAwake = false
        DarianTTSPlayer.shared.stop()

        let eyes = ScreenVisionEngine.shared
        eyes.setBackgroundFramePreparation(false)
        eyes.stopLiveBuffer()
        state.clearBackgroundPiP()
        state.hideAgentCursor()
        state.pausedByUserTakeover = true
        state.liveStatusText = PausePolicy.pausedStatusLabel
        StatusPillController.shared.syncNow(appState: state)
        state.appendLog("Paused: screen, microphone and actions are off until you resume")
    }

    public func resume() {
        let state = AppState.shared
        guard state.isPrivacyPaused else { return }
        ControlGate.shared.resume(.privacy)
        state.isPrivacyPaused = false
        state.pausedByUserTakeover = JarvisOrchestrator.shared.isPausedByUser
        if state.isWakeListeningEnabled, !state.isListeningPausedForLock {
            WakeAndSTTManager.shared.startListening()
        }
        if JarvisOrchestrator.shared.isPausedByUser {
            JarvisOrchestrator.shared.resumeFromUserPause()
        } else {
            state.liveStatusText = ""
            StatusPillController.shared.syncNow(appState: state)
            state.appendLog("Resumed after pause")
        }
    }
}
