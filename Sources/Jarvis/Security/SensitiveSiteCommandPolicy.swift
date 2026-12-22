import Foundation

/// What Benson still does while a bank, payment or password manager site (or a site the user hides) is in the front
/// browser tab. It never looks at, reads or acts on that tab, so only commands that need none of that run (pure,
/// unit-tested):
/// - a question answered from knowledge (`QuickAnswerPolicy`), which goes without a screenshot;
/// - opening or switching to another app, site or tab ("open Notes", "take me to youtube.com", "switch to Slack",
///   "next tab", "open a new tab"), which leaves the tab alone.
/// Anything else (reading, summarizing, clicking, typing, scrolling, closing or going back in that tab, or a
/// command it cannot place) gets the short line instead (`SensitiveSites.refusal`). Even when a command is let
/// through, the hidden browser stays out of screenshots and its page is not read (`SensitiveSiteGuard`).
public enum SensitiveSiteCommandPolicy {
    public enum Verdict: String, Sendable, Equatable {
        /// A question answered from knowledge.
        case answer
        /// Opens or switches to another app, site or tab.
        case leave
        /// Would look at, read or act on the tab: refused.
        case refuse
    }

    public static func verdict(for command: String, wakeWord: String = "") -> Verdict {
        if QuickAnswerPolicy.isQuickAnswer(command, wakeWord: wakeWord) { return .answer }
        if leavesTheTab(command, wakeWord: wakeWord) { return .leave }
        return .refuse
    }

    /// True when the command may run with a hidden site in the front tab.
    public static func allowsWhileHidden(_ command: String, wakeWord: String = "") -> Bool {
        verdict(for: command, wakeWord: wakeWord) != .refuse
    }

    // MARK: - Leaving the tab

    /// Leads that open or bring forward something else. "go back", "close", "reload" and the like act on the tab
    /// itself and are not here.
    private static let leaveLeads: [String] = [
        "open up ", "open ", "launch ", "start up ", "go to ", "go onto ", "go over to ", "head to ", "head over to ",
        "navigate to ", "take me to ", "bring me to ", "pull up ", "bring up ", "visit ", "switch over to ",
        "switch to ", "change to ", "jump to ", "get me to ", "load up "
    ]

    /// Whole commands that move to another tab or open a fresh one.
    private static let tabMoves: Set<String> = [
        "new tab", "a new tab", "open a new tab", "open new tab", "open another tab", "new window",
        "open a new window", "open new window", "next tab", "the next tab", "previous tab", "the previous tab",
        "last tab", "the last tab", "first tab", "the first tab", "go to the next tab", "go to the previous tab",
        "switch tabs", "switch tab", "change tabs", "other tab", "the other tab", "another tab"
    ]

    /// Words that point at the tab in front, what is on it or Benson's own screen view: such a target is the
    /// hidden page, not somewhere else.
    private static let selfReferences: Set<String> = [
        "this", "that", "it", "here", "there", "current", "same", "page", "site", "website", "webpage", "screen",
        "account", "accounts", "balance", "balances", "statement", "statements", "transaction", "transactions",
        "transfer", "payment", "payments", "password", "passwords", "login", "log", "sign", "vault", "card",
        "cards", "link", "button", "menu", "form", "field", "box", "dropdown", "popup", "dialog", "message",
        "notification", "selection", "selected", "cursor", "details", "summary", "profile"
    ]

    /// Where a target ends and the rest of the command begins ("open Notes and write ...").
    private static let targetEnds: [String] = [" and ", " then ", ", ", "; ", " so ", " to ", " for ", " with ", " in "]

    private static let fillers: Set<String> = [
        "um", "umm", "uh", "uhh", "er", "erm", "ah", "oh", "hmm", "okay", "ok", "so", "well", "hey", "yo", "now",
        "please", "quickly", "just", "benson", "jarvis"
    ]

    private static let politeLeads: [String] = [
        "can you please ", "could you please ", "would you please ", "can you ", "could you ", "would you ",
        "will you ", "i want you to ", "i need you to ", "i'd like you to ", "go ahead and ", "let's ", "lets "
    ]

    /// True when the command only opens or switches to another app, site or tab.
    public static func leavesTheTab(_ command: String, wakeWord: String = "") -> Bool {
        var work = normalized(command, wakeWord: wakeWord)
        guard !work.isEmpty, work.count <= 160 else { return false }
        if tabMoves.contains(work) { return true }
        guard let lead = leaveLeads.first(where: { work.hasPrefix($0) }) else { return false }
        work = String(work.dropFirst(lead.count)).trimmingCharacters(in: .whitespaces)
        // The thing opened: up to where the rest of the command starts.
        var target = work
        for end in targetEnds {
            if let range = target.range(of: end) {
                target = String(target[..<range.lowerBound])
            }
        }
        target = target.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
        for article in ["the ", "a ", "an ", "my "] where target.hasPrefix(article) {
            target = String(target.dropFirst(article.count))
            break
        }
        guard !target.isEmpty else { return false }
        let words = target.split(whereSeparator: { $0 == " " }).map(String.init)
        guard words.count <= 4 else { return false }
        // Another tab: "tab 3", "the second tab", "the YouTube tab".
        if words.contains("tab") || words.contains("tabs") {
            return !words.contains(where: { ["this", "that", "it", "current", "same"].contains($0) })
        }
        if WakeAndSTTManager.resolveSiteOrAppTarget(for: target) != nil { return true }
        // An app or site by name ("Notes", "Slack", "my email", "example.org"), never the page in front.
        let tokens = target.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") })
            .map { String($0) }
        guard !tokens.isEmpty else { return false }
        return tokens.allSatisfy { !selfReferences.contains($0) }
    }

    /// Lowercase, without the wake word, fillers, polite leads or trailing punctuation.
    static func normalized(_ command: String, wakeWord: String) -> String {
        var work = command
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:")))
        let wake = wakeWord.lowercased().trimmingCharacters(in: .whitespaces)
        var changed = true
        while changed {
            changed = false
            let firstWord = work.split(separator: " ").first.map {
                String($0).trimmingCharacters(in: .punctuationCharacters)
            } ?? ""
            if !firstWord.isEmpty, fillers.contains(firstWord) || (!wake.isEmpty && firstWord == wake) {
                work = String(work.dropFirst(work.split(separator: " ").first?.count ?? 0))
                    .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",")))
                changed = true
                continue
            }
            for lead in politeLeads where work.hasPrefix(lead) {
                work = String(work.dropFirst(lead.count))
                changed = true
                break
            }
        }
        return work.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:")))
    }
}
