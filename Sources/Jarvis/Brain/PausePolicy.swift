import Foundation
import SwiftUI

/// Pausing instead of stopping when the user takes the mouse mid-task.
///
/// The task, its steering queue and the session history are kept. Benson stops acting at once, shows
/// "Paused" with a Resume button, and carries on from a fresh look at the screen when the user clicks Resume, types
/// "continue", or says its name and "continue". Anything else said meanwhile is kept for later and never resumes it.
/// Esc twice and the abort hotkey remain hard stops.
public enum PausePolicy {
    /// Shown in the bar while paused (it is in the bar's fixed vocabulary). Short, so it fits beside Resume.
    public static let pausedStatusLabel = "Paused"

    /// A paused task that nobody resumes is ended quietly after this long.
    public static let expirySeconds: TimeInterval = 300

    public static let notExecutedReason = "not executed: paused because the user took the mouse"

    /// Trusted note for the first turn after resuming.
    public static let resumeNote =
        "NOTE: The user took over the mouse, then asked you to continue. The screen may have changed and some planned steps did not run: re-check before acting."

    private static let resumePhrases: Set<String> = [
        "continue", "resume", "proceed", "keep going", "go on", "go ahead", "carry on",
        "continue on", "you can continue", "you may continue", "continue the task", "resume the task",
        "continue what you were doing", "keep going with that", "pick up where you left off",
        "continue where you left off"
    ]

    private static func tokenize(_ raw: String) -> [String] {
        raw
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
    }

    private static func removingSubsequence(_ sub: [String], from tokens: [String]) -> [String] {
        guard !sub.isEmpty, tokens.count >= sub.count else { return tokens }
        var out: [String] = []
        out.reserveCapacity(tokens.count)
        var i = 0
        while i < tokens.count {
            if i + sub.count <= tokens.count, Array(tokens[i..<(i + sub.count)]) == sub {
                i += sub.count
            } else {
                out.append(tokens[i])
                i += 1
            }
        }
        return out
    }

    /// True for a bare "continue" style command (optionally with the wake word or a polite filler).
    public static func isResumeCommand(_ raw: String, wakeWord: String = "") -> Bool {
        let fillers: Set<String> = ["ok", "okay", "please", "now", "yes", "yeah", "alright", "hey", "so", "and", "then", "benson", "jarvis"]
        let wakeTokens = tokenize(wakeWord)
        var tokens = removingSubsequence(wakeTokens, from: tokenize(raw))
            .filter { !fillers.contains($0) }
        if !tokens.isEmpty, tokens.count <= 7, resumePhrases.contains(tokens.joined(separator: " ")) {
            return true
        }
        let nonFillerWakeTokens = wakeTokens.filter { !fillers.contains($0) }
        if !nonFillerWakeTokens.isEmpty && nonFillerWakeTokens != wakeTokens {
            tokens = removingSubsequence(nonFillerWakeTokens, from: tokens)
            if !tokens.isEmpty, tokens.count <= 7, resumePhrases.contains(tokens.joined(separator: " ")) {
                return true
            }
        }
        return false
    }

    /// What paused a task, for the log and the note on screen.
    public enum Reason: Sendable {
        case mouse
        case switchedApp
        case privacy
        case signIn

        var logLine: String {
            switch self {
            case .mouse: return "Paused: you moved the mouse. Click Resume or say \"Benson, continue\"."
            case .switchedApp: return "Paused: you switched to another app. Click Resume or say \"Benson, continue\"."
            case .privacy: return "Paused: press Resume or Control+Option+P to carry on."
            case .signIn: return "Paused for you to sign in. Press Resume or Control+Option+P when you are done."
            }
        }
    }

    public static let signInReply = "Please sign in yourself. I am not looking, listening or typing. Press Resume when you are done."
    public static let stillPausedReply = "Still paused. Press Resume when you want me to carry on."

    /// Whether these words resume a paused task. Typed or said with Benson's name they do; from the open microphone
    /// "go ahead" may be meant for anyone in the room, so there the name has to be in it.
    public static func resumes(_ raw: String, fromOpenMic: Bool, wakeWord: String) -> Bool {
        guard isResumeCommand(raw, wakeWord: wakeWord) else { return false }
        guard fromOpenMic else { return true }
        let name = tokenize(wakeWord).filter { $0 != "hey" }
        let said = tokenize(raw)
        return !name.isEmpty && removingSubsequence(name, from: said).count < said.count
    }

    private static let pausePhrases: Set<String> = [
        "pause yourself", "pause listening", "stop listening and looking", "stop watching", "stop watching me",
        "stop looking", "stop looking at my screen", "stop watching my screen", "privacy mode", "private mode",
        "go private", "go into privacy mode", "turn on privacy mode", "take a break"
    ]

    /// True for a request to pause everything. A bare "pause" only counts during a task, because otherwise it is
    /// meant for the music.
    public static func isPauseCommand(_ raw: String, duringTask: Bool, wakeWord: String = "") -> Bool {
        let fillers: Set<String> = ["ok", "okay", "please", "now", "hey", "benson", "jarvis"]
        let phrase = removingSubsequence(tokenize(wakeWord), from: tokenize(raw))
            .filter { !fillers.contains($0) }
            .joined(separator: " ")
        return pausePhrases.contains(phrase) || (duringTask && ["pause", "pause that", "pause it"].contains(phrase))
    }

    public static func notExecutedLines(for actions: [ActionStep]) -> [String] {
        actions.map { "ERR \($0.op): \(notExecutedReason)" }
    }
}

/// The Resume button inside the status pill. It draws nothing unless a task is paused.
public struct PauseResumeButton: View {
    @ObservedObject private var appState: AppState

    public init(appState: AppState) {
        self.appState = appState
    }

    public var body: some View {
        if appState.pausedByUserTakeover {
            Button {
                if appState.isPrivacyPaused {
                    PrivacyPause.shared.resume()
                } else {
                    JarvisOrchestrator.shared.resumeFromUserPause()
                }
            } label: {
                Text("Resume")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.06, green: 0.07, blue: 0.09))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white.opacity(0.94), in: Capsule())
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Resume Benson")
            .help(appState.isPrivacyPaused
                ? "Let Benson see, hear and act again (Control+Option+P)"
                : "Resume where Benson left off (or say \"Benson, continue\")")
        }
    }
}
