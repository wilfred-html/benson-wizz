import Foundation

/// The model says it is done. Did its last step do anything?
///
/// Judged from what this Mac reports, never from the model's word or from a page that happens to be moving. When the
/// step plainly did nothing, the task goes on for one more turn: the model is told, sees the screen again and can try
/// another way. A step that visibly worked ends the task at once, as before.
public enum TurnEffectPolicy {

    /// What the screen did after the step.
    public enum Screen: String, Equatable, Sendable {
        case changed
        case nothingChanged
        /// It was already moving before the step (a video, a page streaming in), or could not be watched: a change
        /// proves nothing.
        case unclear
    }

    /// The text the model said would prove it worked.
    public enum Expectation: String, Equatable, Sendable {
        case none
        /// On screen now, and it was not before.
        case appeared
        /// It was there before the step, so it proves nothing ("Desktop" on a page about desktops).
        case wasAlreadyThere
        case notSeen
    }

    public struct Evidence: Equatable, Sendable {
        /// The last step that acts on the screen.
        public var op: String
        /// Its keys, for a key press ("cmd+c").
        public var keys: String
        /// The app in front, its window, the page address, the focused control or the Space is different now.
        public var stateChanged: Bool
        public var screen: Screen
        public var expectation: Expectation
        /// Something was typed and sent: the check after done looks at the input box.
        public var sent: Bool
        /// A text field has the keyboard: clicking a field that already has it changes nothing.
        public var textFieldHasFocus: Bool

        public init(op: String, keys: String = "", stateChanged: Bool = false, screen: Screen, expectation: Expectation = .none,
                    sent: Bool = false, textFieldHasFocus: Bool = false) {
            self.op = op
            self.keys = keys
            self.stateChanged = stateChanged
            self.screen = screen
            self.expectation = expectation
            self.sent = sent
            self.textFieldHasFocus = textFieldHasFocus
        }
    }

    public enum Verdict: Equatable, Sendable {
        case finish
        case tryAnotherWay
    }

    static let clickOps: Set<String> = ["click", "double_click", "ocr_click", "press", "ax_press"]
    static let keyOps: Set<String> = ["key", "hotkey", "ax_menu"]

    /// Only these steps are judged. Opening an app or a page reports its own result, a script's output is always read
    /// by the model, and typing and scrolling often end where nothing more can move.
    public static func isJudged(op: String) -> Bool { clickOps.contains(op) || keyOps.contains(op) }

    /// Key presses that work without anything to see.
    private static let silentKeys: Set<String> = [
        "cmd+c", "ctrl+c", "cmd+s", "cmd+shift+3", "cmd+shift+4", "cmd+shift+5", "ctrl+cmd+q", "cmd+ctrl+q"
    ]
    /// Keys that do nothing at the end of a page or a list, and the media keys.
    private static let silentSingleKeys: Set<String> = [
        "up", "down", "left", "right", "pageup", "pagedown", "home", "end", "volumeup", "volumedown", "mute", "play",
        "pause", "playpause", "next", "previous", "brightnessup", "brightnessdown", "shift", "cmd", "ctrl", "option", "alt"
    ]

    public static func worksUnseen(keys: String) -> Bool {
        let combo = keys.lowercased().replacingOccurrences(of: "command", with: "cmd").replacingOccurrences(of: "control", with: "ctrl")
            .filter { !$0.isWhitespace && $0 != "_" }
        if silentKeys.contains(combo) { return true }
        guard let last = combo.split(separator: "+").last.map(String.init) else { return false }
        return silentSingleKeys.contains(last)
    }

    public static func verdict(_ e: Evidence) -> Verdict {
        guard isJudged(op: e.op), !e.sent, !e.stateChanged, e.screen != .changed else { return .finish }
        if clickOps.contains(e.op) {
            return e.screen == .nothingChanged && !e.textFieldHasFocus && e.expectation != .appeared ? .tryAnotherWay : .finish
        }
        if worksUnseen(keys: e.keys) { return .finish }
        switch e.expectation {
        case .appeared: return .finish
        case .notSeen, .wasAlreadyThere: return .tryAnotherWay
        // On a moving page with nothing to look for there is no evidence either way.
        case .none: return e.screen == .nothingChanged ? .tryAnotherWay : .finish
        }
    }

    /// Whether the expected text has to be looked for: only when nothing else has settled it, so a step that visibly
    /// worked costs no extra time.
    public static func needsLook(op: String, keys: String, stateChanged: Bool, screen: Screen, sent: Bool) -> Bool {
        isJudged(op: op) && !stateChanged && !sent && screen != .changed && !(keyOps.contains(op) && worksUnseen(keys: keys))
    }

    /// True when `expected` (or its opening words) was already readable in `texts` before the step.
    public static func wasShown(_ expected: String, in texts: [String]) -> Bool {
        func padded(_ s: String) -> String {
            " " + s.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        }
        let terms = CompletionCheck.searchTerms(for: expected).map(padded).filter { $0.count > 2 }
        guard !terms.isEmpty else { return false }
        return texts.contains { text in
            let line = padded(text)
            return terms.contains { line.contains($0) }
        }
    }

    /// How long to look for the expected text. Shorter than the check after done: the model is waiting.
    static let lookMs = 600

    /// Told to the model in place of ending the turn. Benson's own words, so they go outside the untrusted block.
    public static let tryAnotherWayNote =
        "NOTE: you said done, but nothing visible changed after your last step. If the screen shows the goal is met, finish without acting. Otherwise do it a different way, not the same step again. If nothing can do it, say so."
}
