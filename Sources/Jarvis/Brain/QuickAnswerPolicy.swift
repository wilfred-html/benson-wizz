import Foundation

/// Recognises a general knowledge, advice or chat question before the first model call, so it can be sent the
/// fast way (pure, unit-tested): no screenshot, a short accessibility list, the lowest effort (so no thinking),
/// and the answer shown and spoken from its first word.
///
/// The rule is cheap and conservative: a question form ("what", "how", "is", "should", "tell me", "explain")
/// with no reference to the screen ("this", "here", "on my screen", the selection, the clipboard) and no request
/// to act ("open", "play", "send", "search") or to read the user's own data ("my calendar", "do I have"). Anything
/// it cannot place keeps the normal path. The model still decides: it can ask for a screenshot
/// (`need_screenshot`), search for a current fact, or act.
public enum QuickAnswerPolicy {
    public enum Kind: String, Sendable, Equatable {
        /// General knowledge, advice or chat: answered from the model's own knowledge.
        case answer
        /// A question about what is on screen, the selection, the clipboard or something just shown.
        case screenQuestion
        /// A request to do something, a question about the user's own data, or anything unclear.
        case task
    }

    /// Accessibility elements listed for an answer turn: enough to name the app in front, no more.
    public static let accessibilityElements = 8

    /// Reason logged with the request when an answer goes without a screenshot.
    public static let screenshotSkipReason = "a question answered from knowledge"

    /// Steps whose results come back as text: after only these, an answer still needs no screenshot.
    public static let textOnlyOps: Set<String> = ["web_search", "fetch_url"]

    public static func isQuickAnswer(_ command: String, wakeWord: String = "") -> Bool {
        classify(command, wakeWord: wakeWord) == .answer
    }

    /// True while an answer task has only run steps that return text (a search), so the next turn needs no
    /// screenshot either.
    public static func continuesTextOnly(afterOps ops: [String]) -> Bool {
        ops.allSatisfy { textOnlyOps.contains($0) }
    }

    /// For an answer, the reply card shows the first word as soon as it is complete (the usual gate waits for
    /// about 28 characters so short action notes like "Done." never flash).
    public static func shouldPublishAnswerText(_ accumulated: String) -> Bool {
        let trimmed = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.count >= 12 || trimmed.contains(where: \.isWhitespace) { return true }
        // A single first word is complete once something follows it.
        guard let last = accumulated.last else { return false }
        return last.isWhitespace || ",.;:!?".contains(last)
    }

    // MARK: - Classification

    private static let fillers: Set<String> = [
        "um", "umm", "uh", "uhh", "uhm", "er", "erm", "ah", "hmm", "hm", "so", "okay", "ok", "well", "oh",
        "alright", "yo", "benson", "jarvis", "please", "quick", "question"
    ]

    /// Leads that only soften a request; what follows decides.
    private static let politeLeads: [[String]] = [
        ["can", "you", "please"], ["could", "you", "please"], ["would", "you", "please"],
        ["can", "you"], ["could", "you"], ["would", "you"], ["will", "you"], ["can", "u"],
        ["i", "want", "you", "to"], ["i", "need", "you", "to"], ["i'd", "like", "you", "to"],
        ["go", "ahead", "and"], ["do", "you", "know"], ["i", "wonder"], ["i'm", "curious"], ["im", "curious"],
        ["i", "was", "wondering"], ["tell", "me", "quickly"]
    ]

    private static let whWords: Set<String> = [
        "what", "what's", "whats", "who", "who's", "whos", "whom", "whose", "when", "when's", "where", "where's",
        "why", "how", "how's", "hows", "which"
    ]

    private static let auxiliaries: Set<String> = [
        "is", "isn't", "isnt", "are", "aren't", "arent", "was", "wasn't", "were", "do", "does", "did", "don't",
        "dont", "doesn't", "doesnt", "didn't", "can", "can't", "cant", "could", "couldn't", "should", "shouldn't",
        "would", "wouldn't", "will", "won't", "shall", "may", "might", "must", "has", "have", "had", "am"
    ]

    /// Leads that ask for an answer rather than an action.
    private static let answerLeads: Set<String> = [
        "explain", "describe", "define", "list", "name", "suggest", "recommend", "compare", "summarize",
        "summarise", "translate", "convert", "calculate", "compute", "spell", "teach", "brainstorm", "rank"
    ]

    /// Leads that ask Benson to do something on the Mac or the web.
    private static let actionLeads: Set<String> = [
        "open", "close", "quit", "exit", "launch", "start", "go", "goto", "take", "navigate", "visit", "switch",
        "pull", "bring", "click", "tap", "press", "hit", "select", "choose", "pick", "check", "uncheck", "type",
        "enter", "fill", "send", "text", "message", "email", "call", "dial", "facetime", "reply", "respond",
        "forward", "post", "tweet", "share", "upload", "download", "install", "uninstall", "update", "search",
        "find", "look", "google", "browse", "play", "pause", "resume", "stop", "skip", "next", "previous",
        "rewind", "mute", "unmute", "turn", "set", "change", "adjust", "increase", "decrease", "raise", "lower",
        "enable", "disable", "toggle", "remind", "schedule", "book", "reserve", "buy", "order", "add", "create",
        "make", "new", "delete", "remove", "erase", "clear", "move", "copy", "paste", "cut", "undo", "redo",
        "save", "rename", "print", "scroll", "zoom", "draw", "circle", "highlight", "underline", "annotate",
        "point", "show", "display", "read", "compose", "draft", "edit", "fix", "record", "capture", "screenshot",
        "watch", "listen", "subscribe", "like", "follow", "unfollow", "log", "sign", "lock", "sleep", "restart",
        "shut", "wake", "connect", "disconnect", "pair", "run", "execute", "dictate", "keep", "let", "put",
        "drag", "drop", "resize", "maximize", "minimize", "hide", "refresh", "reload", "pin", "unpin", "mark",
        "archive", "accept", "decline", "join", "leave", "invite", "use", "try", "get"
    ]

    /// Short things said to an assistant that are answered, not acted on.
    private static let chatPhrases: [String] = [
        "hi", "hello", "hey there", "good morning", "good afternoon", "good evening", "good night", "thanks",
        "thank you", "thank you so much", "thanks a lot", "you're welcome", "nice", "cool", "awesome", "great",
        "lol", "haha", "i love you", "you're awesome", "you are awesome", "good job", "well done", "i'm bored",
        "im bored", "i'm tired", "im tired", "i'm hungry", "tell me a joke", "who are you", "what are you",
        "what can you do", "are you there", "can you hear me"
    ]

    /// Things that point at the screen, the selection or the clipboard.
    private static let screenPhrases: [String] = [
        "on my screen", "on the screen", "on screen", "my screen", "the screen", "in front of me", "looking at",
        "you see", "see here", "under my cursor", "under the cursor", "my cursor", "the cursor", "my mouse",
        "pointing at", "hovering", "selected", "selection", "highlighted", "clipboard", "copied", "the page",
        "the tab", "the window", "the error", "the code", "my code", "my project", "my app", "my website",
        "doing wrong", "i'm doing", "i am doing", "just happened", "just popped up", "popped up", "just now"
    ]

    /// After "the": things on screen ("summarize the article", "what does the email say").
    private static let documentNouns: Set<String> = [
        "article", "email", "page", "document", "doc", "pdf", "video", "post", "thread", "message", "paragraph",
        "chat", "conversation", "comments", "tweet", "screenshot", "image", "picture", "photo", "chart", "graph",
        "table", "spreadsheet", "slide", "slides", "form", "error", "code", "file", "window", "tab", "site",
        "website", "link", "button", "selection"
    ]

    /// After "this": time words, which do not point at the screen ("this weekend", "this year's").
    private static let timeWords: Set<String> = [
        "morning", "afternoon", "evening", "night", "week", "weekend", "month", "year", "year's", "week's",
        "season", "time", "summer", "winter", "spring", "fall", "autumn", "monday", "tuesday", "wednesday",
        "thursday", "friday", "saturday", "sunday", "century", "decade", "quarter"
    ]

    /// After "that": nouns that make it point at something ("that guy", "that button").
    private static let deicticNouns: Set<String> = [
        "one", "thing", "button", "link", "word", "page", "picture", "image", "photo", "video", "song", "guy",
        "girl", "man", "woman", "person", "email", "message", "error", "code", "text", "sentence", "paragraph",
        "tab", "window", "app", "icon", "chart", "graph", "number", "file", "site", "website", "show", "movie"
    ]

    /// The user's own data or the Mac's state: answering needs a tool or the screen.
    private static let personalPhrases: [String] = [
        "my calendar", "my schedule", "my agenda", "my meeting", "my email", "my mail", "my inbox", "my message",
        "my text", "my notification", "my file", "my download", "my desktop", "my document", "my photo",
        "my contact", "my reminder", "my note", "my task", "my todo", "my to do", "my battery", "my wifi",
        "my wi-fi", "my internet", "my ip", "my mac", "my computer", "my laptop", "my storage", "my disk",
        "my account", "my order", "my package", "my history", "my tab", "my bookmark", "my playlist",
        "my music", "my cart", "my password", "my settings", "this mac", "ip address", "disk space",
        "do i have", "did i get", "did anyone", "has anyone", "who emailed", "who texted", "who messaged",
        "who called", "when is my", "where is my", "where's my", "where did i", "what did i", "what was i",
        "what's my", "whats my", "what is my", "how much battery", "screen time"
    ]

    /// Words for the Mac's own state.
    private static let deviceWords: Set<String> = [
        "battery", "bluetooth", "wifi", "volume", "brightness", "unread", "notifications", "tabs", "downloads",
        "playing", "running", "airdrop", "hotspot", "vpn"
    ]

    /// Personal nouns that need a tool when paired with a cue like "last" or "new" ("his last email").
    private static let personalNouns: Set<String> = [
        "email", "emails", "inbox", "message", "messages", "texts", "slack", "calendar", "meeting", "meetings",
        "notification", "notifications", "reminder", "reminders", "file", "files", "folder", "folders",
        "download", "document", "documents", "photos", "contacts"
    ]
    private static let personalCues: Set<String> = [
        "my", "last", "latest", "recent", "new", "unread", "today's", "yesterday's", "his", "her", "their", "our"
    ]

    private static let creativeObjects: Set<String> = [
        "poem", "haiku", "joke", "limerick", "riddle", "rhyme", "pun", "sentence", "slogan", "tagline", "toast"
    ]
    private static let thinkingVerbs: Set<String> = [
        "understand", "learn", "remember", "decide", "think", "choose", "brainstorm", "plan", "figure", "come"
    ]

    static func tokens(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "-" }
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "'-")) }
            .filter { !$0.isEmpty }
    }

    private static func strippedLead(_ words: [String], wakeWord: String) -> [String] {
        var ws = words[...]
        let wake = Set(tokens(wakeWord))
        // A trailing wake word or "please" ("thank you Benson", "what's 2 plus 2 please").
        while ws.count > 1, let last = ws.last, wake.contains(last) || ["benson", "jarvis", "please"].contains(last) {
            ws = ws.dropLast()
        }
        var changed = true
        while changed, !ws.isEmpty {
            changed = false
            if let first = ws.first, fillers.contains(first) || wake.contains(first) || (first == "hey" && ws.count > 1) {
                ws = ws.dropFirst()
                changed = true
                continue
            }
            for lead in politeLeads where ws.count > lead.count && Array(ws.prefix(lead.count)) == lead {
                ws = ws.dropFirst(lead.count)
                changed = true
                break
            }
        }
        return Array(ws)
    }

    private static func containsPhrase(_ phrase: String, in padded: String) -> Bool {
        padded.contains(" \(phrase) ")
    }

    /// True when the words point at the screen, the selection, the clipboard or something just shown.
    static func refersToScreen(_ words: [String], raw: String) -> Bool {
        let padded = " " + words.joined(separator: " ") + " "
        if screenPhrases.contains(where: { containsPhrase($0, in: padded) }) { return true }
        if JarvisOrchestrator.looksLikeCursorThisCommand(raw)
            || JarvisOrchestrator.shouldReadClipboardContext(for: raw)
            || ScreenHistoryPolicy.shouldAutoAttachFilmstripOnTurn1(command: raw) {
            return true
        }
        for (i, w) in words.enumerated() {
            let next = i + 1 < words.count ? words[i + 1] : nil
            let prev = i > 0 ? words[i - 1] : nil
            switch w {
            case "these", "those", "here":
                return true
            case "this":
                if let next, timeWords.contains(next) { continue }
                return true
            case "that":
                if next == nil { return true }
                if let next, deicticNouns.contains(next) { return true }
                if let prev, ["does", "did", "is", "was", "about", "read", "explain", "translate", "summarize"].contains(prev),
                   let next, ["mean", "say", "says", "said"].contains(next) {
                    return true
                }
            case "the":
                if let next, documentNouns.contains(next) { return true }
            case "it":
                // "what does it say", or a short question ending on "it" ("what is it", "how do I fix it"), but
                // not the time or the weather ("what time is it", "how cold is it").
                if let next, ["say", "says", "mean", "means"].contains(next) { return true }
                if next == nil, words.count <= 7,
                   let prev, prev == "is" || prev == "fix" || prev == "explain" || prev == "read" || prev == "translate",
                   !(i >= 2 && ["time", "day", "date", "year", "month", "late", "early", "hot", "cold", "warm", "outside"].contains(words[i - 2])) {
                    return true
                }
            default:
                continue
            }
        }
        return false
    }

    /// True when answering needs the user's own data or the Mac's state.
    static func needsUserData(_ words: [String]) -> Bool {
        let padded = " " + words.joined(separator: " ") + " "
        if personalPhrases.contains(where: { containsPhrase($0, in: padded) }) { return true }
        if words.contains(where: { deviceWords.contains($0) }) { return true }
        let set = Set(words)
        return !set.isDisjoint(with: personalNouns) && !set.isDisjoint(with: personalCues)
    }

    /// True when a later clause asks for an action ("what's the capital and open its page").
    static func laterClauseActs(_ words: [String]) -> Bool {
        for (i, w) in words.enumerated() where (w == "and" || w == "then") && i + 1 < words.count {
            var j = i + 1
            if words[j] == "then", j + 1 < words.count { j += 1 }
            if actionLeads.contains(words[j]) && !["make", "like", "use", "try", "get", "keep", "let"].contains(words[j]) {
                return true
            }
        }
        return false
    }

    public static func classify(_ command: String, wakeWord: String = "") -> Kind {
        let raw = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 400 else { return .task }
        let all = tokens(raw)
        guard !all.isEmpty else { return .task }
        if WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(raw.lowercased()) { return .task }
        let words = strippedLead(all, wakeWord: wakeWord)
        guard let first = words.first else { return .task }
        let padded = " " + words.joined(separator: " ") + " "

        if refersToScreen(words, raw: raw) { return .screenQuestion }
        let fullPadded = " " + all.joined(separator: " ") + " "
        if chatPhrases.contains(where: { padded == " \($0) " || fullPadded == " \($0) " }) { return .answer }
        if needsUserData(words) { return .task }
        if laterClauseActs(words) { return .task }

        let second = words.count > 1 ? words[1] : ""
        if first == "tell" || first == "give" {
            return second == "me" || second == "us" ? .answer : .task
        }
        if first == "write" {
            let object = words.dropFirst().first { !["me", "us", "a", "an", "short", "quick", "funny", "little"].contains($0) }
            return object.map { creativeObjects.contains($0) } == true ? .answer : .task
        }
        if first == "help" {
            return second == "me" && words.count > 2 && thinkingVerbs.contains(words[2]) ? .answer : .task
        }
        if first == "why", words.count >= 3, ["don't", "dont"].contains(second), words[2] == "you" { return .task }
        if answerLeads.contains(first) { return .answer }
        if actionLeads.contains(first) { return .task }
        if whWords.contains(first) || auxiliaries.contains(first) { return .answer }
        if ["i", "i'm", "im"].contains(first), words.count >= 3,
           ["know", "learn", "understand"].contains(words[min(3, words.count - 1)]) || words[1] == "wonder" {
            return .answer
        }
        if raw.hasSuffix("?") { return .answer }
        return .task
    }
}

extension DesktopContextSnapshot {
    /// The same snapshot listing at most `limit` elements: the focused one first, then the rest in their order.
    /// Element ids are unchanged, so any listed id still resolves.
    func listing(atMost limit: Int) -> DesktopContextSnapshot {
        guard elements.count > limit else { return self }
        var kept = Array(elements.filter(\.isFocused).prefix(1))
        for el in elements where kept.count < limit && !el.isFocused {
            kept.append(el)
        }
        return DesktopContextSnapshot(
            appName: appName,
            bundleID: bundleID,
            pid: pid,
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            screenSize: screenSize,
            elements: kept,
            secureFieldRects: secureFieldRects,
            elapsedMs: elapsedMs
        )
    }
}
