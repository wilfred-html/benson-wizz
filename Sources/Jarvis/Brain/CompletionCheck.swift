import Foundation

/// Checking a finished task after the fact. "Done" is shown immediately, then one settled look at the screen
/// decides whether to say anything more: a local text match when the model named what should be visible,
/// or (behind a setting) one small model call with a fresh screenshot and the goal.
public enum CompletionCheck {
    public enum Mode: Equatable, Sendable {
        case none
        /// Look for this text on screen locally (no model call).
        case local(String)
        /// Ask the model once with a fresh screenshot.
        case model
    }

    /// What Retry sends. It is a normal command, so the session history tells the model what was attempted.
    public static let retryCommand = "Check whether the last task actually finished, and finish it if it did not."

    public static let localTimeoutMs = 2500

    /// Only tasks that changed something are checked. A local match is preferred because it is free; the model
    /// check runs only when it is enabled and the model gave nothing to look for.
    public static func mode(
        planDone: Bool,
        expect: String?,
        taskChangedSomething: Bool,
        localEnabled: Bool,
        modelEnabled: Bool
    ) -> Mode {
        guard planDone, taskChangedSomething else { return .none }
        let expected = (expect ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if localEnabled, !expected.isEmpty { return .local(expected) }
        if modelEnabled { return .model }
        return .none
    }

    /// Text to look for, most specific first. On-screen text is matched within one line, so a long expectation
    /// is also tried by its opening words.
    public static func searchTerms(for expected: String) -> [String] {
        let flat = expected
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !flat.isEmpty else { return [] }
        var terms: [String] = []
        let full = flat.joined(separator: " ")
        if full.count <= 60 { terms.append(full) }
        if flat.count > 4 {
            terms.append(flat.prefix(4).joined(separator: " "))
        }
        if terms.isEmpty { terms.append(String(full.prefix(60))) }
        return terms
    }

    // MARK: - Local verdict

    /// What the local look found. Only a confident failure is told to the user; when unsure, Benson logs it.
    public enum LocalVerdict: Equatable, Sendable {
        case confirmed(String)
        case unsure(String)
        case failed(String)

        public var reason: String {
            switch self {
            case .confirmed(let why), .unsure(let why), .failed(let why): return why
            }
        }
    }

    public struct LocalEvidence: Equatable, Sendable {
        /// The expected text, or its opening words, is on screen.
        public var expectedSeen: Bool
        /// How many of the expectation's key words are on screen, out of how many it has.
        public var keyWordsSeen: Int
        public var keyWordsTotal: Int
        /// The screen kept changing through the settle wait (a reply streaming in, a page loading).
        public var screenStillChanging: Bool
        /// The text Benson typed is still in the focused input, so it was not sent. Nil when not known.
        public var typedTextStillInInput: Bool?
        /// The focused input that held the typed text is empty now, so it was sent. Nil when not known.
        public var inputEmptied: Bool?
        /// The task typed something and sent it.
        public var sent: Bool
        /// The expected text was already on screen before the last step.
        public var expectedSeenBefore: Bool
        /// The app in front, its window, the page address or the Space changed during the task.
        public var stateChanged: Bool

        public init(
            expectedSeen: Bool = false,
            keyWordsSeen: Int = 0,
            keyWordsTotal: Int = 0,
            screenStillChanging: Bool = false,
            typedTextStillInInput: Bool? = nil,
            inputEmptied: Bool? = nil,
            sent: Bool = false,
            expectedSeenBefore: Bool = false,
            stateChanged: Bool = false
        ) {
            self.expectedSeen = expectedSeen
            self.keyWordsSeen = keyWordsSeen
            self.keyWordsTotal = keyWordsTotal
            self.screenStillChanging = screenStillChanging
            self.typedTextStillInInput = typedTextStillInInput
            self.inputEmptied = inputEmptied
            self.sent = sent
            self.expectedSeenBefore = expectedSeenBefore
            self.stateChanged = stateChanged
        }
    }

    /// A sent message shows differently on every site (a chat app restyles it, an assistant starts answering),
    /// so the check is fuzzy: the text or most of its key words on screen, the input emptied, or a reply still
    /// streaming in all count as success. The one confident failure is the typed text still sitting in the
    /// input. Anything else is unsure, which Benson only logs.
    ///
    /// Without a send, a page that keeps changing says nothing (it may be a video), and neither do words that were on
    /// screen before the step, unless something else changed with them.
    public static func localVerdict(_ e: LocalEvidence) -> LocalVerdict {
        if e.typedTextStillInInput == true {
            return .failed("the typed text is still in the box, so it was not sent")
        }
        let wordsCount = e.sent || e.stateChanged || !e.expectedSeenBefore
        if e.expectedSeen, wordsCount { return .confirmed("the expected text is on screen") }
        if e.keyWordsTotal > 0, e.keyWordsSeen >= min(2, e.keyWordsTotal), wordsCount {
            return .confirmed("\(e.keyWordsSeen) of its \(e.keyWordsTotal) key words are on screen")
        }
        if e.inputEmptied == true { return .confirmed("the input emptied after sending") }
        if e.screenStillChanging, e.sent { return .confirmed("the page is still changing, likely a reply streaming in") }
        if e.expectedSeen { return .unsure("the expected text was there before") }
        return .unsure("the expected text is not visible")
    }

    /// Only a confident failure is said out loud and remembered; confirmed and unsure results stay in the log,
    /// so a doubt never becomes something the model feels it has to report on next turn.
    public static func shouldTellUser(_ verdict: LocalVerdict) -> Bool {
        if case .failed = verdict { return true }
        return false
    }

    private static let keyWordStopWords: Set<String> = [
        "about", "after", "again", "also", "because", "been", "being", "could", "does", "doing", "from", "have",
        "into", "just", "like", "more", "most", "much", "must", "only", "other", "over", "should", "some", "such",
        "than", "that", "their", "them", "then", "there", "these", "they", "this", "those", "very", "were", "what",
        "when", "where", "which", "while", "will", "with", "would", "your", "yours", "please", "thanks"
    ]

    /// The words that carry an expectation, longest first (at most four), for the fuzzy look.
    public static func keyWords(for expected: String) -> [String] {
        let words = expected.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 4 && !keyWordStopWords.contains($0) }
        var seen = Set<String>()
        let unique = words.filter { seen.insert($0).inserted }
        return Array(unique.sorted { $0.count > $1.count }.prefix(4))
    }

    /// True when the input's text still holds what was typed (its opening, ignoring case and spacing).
    public static func inputStillHolds(typed: String, inputValue: String) -> Bool {
        func squash(_ s: String) -> String {
            s.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        let t = squash(typed)
        let v = squash(inputValue)
        guard t.count >= 4, !v.isEmpty else { return false }
        return v.contains(String(t.prefix(24)))
    }

    /// Said when the typed text is still in the box after the send.
    public static let notSentReply = "That does not look sent: the text is still in the box. Check it, or have me retry."

    public static func unconfirmedReply(expected: String) -> String {
        let shown = expected.trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)
        return "I could not confirm that worked: I do not see \"\(shown)\" on screen. Check it, or have me retry."
    }

    /// One-off user message for the model check. It is never added to the session history.
    public static func modelCheckPrompt(goal: String) -> String {
        let flatGoal = goal
            .split(whereSeparator: { $0.isNewline })
            .joined(separator: " ; ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return """
        COMPLETION CHECK (do not act, send no actions).
        USER GOAL: \(flatGoal.prefix(480))
        Benson just reported this goal as done. Look at the attached screenshot.
        If the goal is visibly met, reply with done:true and an empty `say`.
        If it is not, reply with done:true and one short sentence in `say` that names what is missing.
        """
    }

    /// Reads the model's answer to `modelCheckPrompt`: an empty `say` means the goal looks met.
    public static func modelVerdict(_ plan: ModelPlanResponse) -> (confirmed: Bool, missing: String) {
        let said = (plan.say ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (said.isEmpty, said)
    }

    public static func modelUnconfirmedReply(missing: String) -> String {
        let trimmed = missing.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160)
        return "That may not have finished: \(trimmed)"
    }
}
