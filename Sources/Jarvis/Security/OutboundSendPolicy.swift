import Foundation

/// When a send needs no confirmation (pure, testable).
///
/// Benson asks before it sends a message, and always after web or message content was on screen, because an
/// injected instruction could make it send data away. The ask is skipped only when the send is plainly the
/// user's own:
/// - the text being sent is the user's own words (dictated in this command or a recent one), so nothing Benson
///   read from a page or the screen leaves the Mac; and
/// - the site or app is one the user asked for; and
/// - for a message to a person, the user's command explicitly asks to send, submit or post. A prompt to an AI
///   assistant (Gemini, ChatGPT, Claude and the like) is not a message to a person, so asking it something is
///   enough.
/// Everything else keeps its confirmation, and the hard-block list is never affected.
public enum OutboundSendPolicy {
    /// AI assistant sites: a prompt sent there is not a message to a person. One list for the whole app.
    public static let assistantHosts: [String] = [
        "gemini.google.com", "aistudio.google.com", "notebooklm.google.com", "chatgpt.com", "chat.openai.com",
        "claude.ai", "perplexity.ai", "copilot.microsoft.com", "copilot.cloud.microsoft", "grok.com",
        "chat.deepseek.com", "poe.com", "chat.mistral.ai", "meta.ai", "chat.qwen.ai", "kimi.com", "kimi.ai",
        "huggingface.co", "you.com", "pi.ai", "phind.com", "duck.ai"
    ]

    /// Names of the same assistants as they appear in window titles and native app names.
    public static let assistantNames: [String] = [
        "gemini", "ai studio", "notebooklm", "chatgpt", "claude", "perplexity", "copilot", "grok", "deepseek",
        "poe", "le chat", "mistral", "meta ai", "qwen", "kimi", "huggingchat", "phind", "duck.ai"
    ]

    private static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.replacingOccurrences(of: "'", with: "") }
            .filter { !$0.isEmpty }
    }

    private static func containsPhrase(_ phrase: String, inWords ws: [String]) -> Bool {
        let p = words(phrase)
        guard !p.isEmpty, p.count <= ws.count else { return false }
        for start in 0...(ws.count - p.count) where Array(ws[start..<(start + p.count)]) == p {
            return true
        }
        return false
    }

    /// True when the destination is an AI assistant: its host when known, otherwise its window title or app name.
    public static func isAssistantDestination(app: String, windowTitle: String, pageHost: String) -> Bool {
        let host = pageHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "www.", with: "")
        if !host.isEmpty {
            return assistantHosts.contains { host == $0 || host.hasSuffix(".\($0)") }
        }
        let ws = words(app + " " + windowTitle)
        return assistantNames.contains { containsPhrase($0, inWords: ws) }
    }

    private static let sendWords: Set<String> = ["send", "submit", "post", "tweet"]
    /// Verbs that send a message when they lead the command ("text mom I'm late", "email John that ...").
    private static let sendLeads: Set<String> = ["text", "message", "email", "dm", "reply", "tweet", "post"]
    private static let negations: [String] = [
        "dont send", "do not send", "don't send", "not send", "without sending", "never send", "dont post",
        "do not post", "don't post", "dont submit", "do not submit", "don't submit", "hold off", "not yet"
    ]
    private static let leadFillers: Set<String> = [
        "um", "uh", "so", "ok", "okay", "hey", "please", "now", "and", "then", "benson", "jarvis", "can", "could",
        "would", "you", "just", "go", "ahead"
    ]

    /// True when the user's command explicitly asks to send, submit or post (and does not say not to).
    public static func commandAsksToSend(_ command: String) -> Bool {
        let low = command.replacingOccurrences(of: "\u{2019}", with: "'").lowercased()
        let flat = words(low).joined(separator: " ")
        if negations.contains(where: { flat.contains($0.replacingOccurrences(of: "'", with: "")) || low.contains($0) }) {
            return false
        }
        let ws = words(low)
        let sends = ws.indices.filter { sendWords.contains(ws[$0]) }
        if sends.contains(where: { isHeldBack(ws, at: $0) }) { return false }
        if !sends.isEmpty { return true }
        if containsPhrase("hit enter", inWords: ws) || containsPhrase("press enter", inWords: ws)
            || containsPhrase("hit return", inWords: ws) || containsPhrase("press return", inWords: ws) {
            return true
        }
        // Each line is one command or correction; a send verb may lead any of them.
        for line in command.split(whereSeparator: \.isNewline) {
            let lw = words(String(line)).drop(while: { leadFillers.contains($0) })
            if let first = lw.first, sendLeads.contains(first) { return true }
        }
        return false
    }

    private static let holdWords: Set<String> = [
        "not", "never", "without", "before", "until", "unless", "avoid", "hold", "wait", "cannot", "dont", "doesnt",
        "didnt", "cant", "couldnt", "wont", "wouldnt", "shouldnt", "isnt", "arent", "havent", "hasnt", "neednt"
    ]

    /// True when the user holds back the word at `index`: "don't press submit", "stop before you submit it", "so I can
    /// submit it", "let me check, then submit", "get it ready to submit". Getting this wrong only means Benson asks.
    private static func isHeldBack(_ ws: [String], at index: Int) -> Bool {
        let before = Array(ws[max(0, index - 5)..<index])
        if before.contains(where: { holdWords.contains($0) }) || containsPhrase("let me", inWords: before) { return true }
        if before.suffix(2).contains(where: { ["i", "ill", "id", "we", "well"].contains($0) }) { return true }
        return before.last == "to" && ["ready", "how", "where", "when"].contains(before.dropLast().last ?? "")
    }

    /// What people call the thing they fill in, after "send the ...".
    private static let formNouns: Set<String> = [
        "form", "application", "request", "order", "booking", "registration", "entry", "response", "answers", "survey",
        "feedback", "report", "claim", "ticket", "enquiry", "inquiry", "quote", "review"
    ]

    /// True when the user's command explicitly asks to submit what is being filled in on a page: "fill this in and
    /// submit it", "click submit", "send the form off". "Send Anna a message" is not about a form.
    public static func commandAsksToSubmit(_ command: String) -> Bool {
        let ws = words(command)
        let submits = ws.indices.filter { i in
            if ["submit", "submits", "submitting"].contains(ws[i]) { return true }
            guard ws[i] == "send" else { return false }
            let next = ws[(i + 1)...].prefix(4)
            return ["it", "this", "that", "off"].contains(next.first ?? "") || next.contains { formNouns.contains($0) }
        }
        return !submits.isEmpty && !submits.contains { isHeldBack(ws, at: $0) }
    }

    /// Function words the model may add or drop when it types the user's words.
    private static let ignoredWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "about", "from",
        "is", "are", "was", "were", "be", "been", "being", "am", "do", "does", "did", "what", "why", "how", "who",
        "when", "where", "which", "that", "this", "these", "those", "it", "its", "i", "you", "your", "me", "my",
        "we", "our", "they", "them", "their", "he", "she", "his", "her", "please", "can", "could", "would", "will",
        "should", "um", "uh", "hey", "hi", "ok", "okay", "yes", "no", "not", "also", "just", "some", "any",
        "there", "here", "if", "then", "than", "as", "by", "up", "out", "into", "doing", "done"
    ]

    private static func stem(_ word: String) -> String {
        var w = word
        for suffix in ["ing", "ed", "es", "s", "ly"] where w.count > suffix.count + 3 && w.hasSuffix(suffix) {
            w = String(w.dropLast(suffix.count))
            break
        }
        return w
    }

    /// True when `typed` is made of the user's own words: every word in it that carries meaning was said in
    /// `dictated` (case, punctuation and simple word endings aside), and every number in it was said exactly.
    /// Text with nothing the user said, or with words taken from somewhere else, is not.
    public static func textIsUserDictation(_ typed: String, dictated: String) -> Bool {
        let typedWords = words(typed)
        let said = words(dictated)
        guard !typedWords.isEmpty, !said.isEmpty else { return false }
        let saidExact = Set(said)
        let saidStems = Set(said.map(stem))
        var contentWords = 0
        for word in typedWords {
            let hasDigit = word.contains(where: \.isNumber)
            if hasDigit {
                guard saidExact.contains(word) else { return false }
                contentWords += 1
                continue
            }
            if ignoredWords.contains(word) { continue }
            contentWords += 1
            if saidExact.contains(word) || saidStems.contains(stem(word)) { continue }
            return false
        }
        return contentWords > 0
    }

    /// True when this send is plainly the user's own (see the type doc), so it needs no confirmation.
    public static func isUserRequestedSend(
        typedText: String,
        userDictation: String,
        userAskedToSend: Bool,
        destinationRequested: Bool,
        toAssistant: Bool
    ) -> Bool {
        guard destinationRequested, textIsUserDictation(typedText, dictated: userDictation) else { return false }
        return toAssistant || userAskedToSend
    }
}
