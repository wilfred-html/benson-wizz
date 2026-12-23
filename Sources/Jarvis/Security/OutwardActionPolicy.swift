import Foundation

/// Rules for steps other people see: publishing, inviting, booking and sending (pure, testable).
public enum OutwardActionPolicy {
    private static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.replacingOccurrences(of: "'", with: "") }
            .filter { !$0.isEmpty }
    }

    private static func contains(_ phrase: [String], in ws: [String]) -> Bool {
        guard !phrase.isEmpty, phrase.count <= ws.count else { return false }
        return (0...(ws.count - phrase.count)).contains { Array(ws[$0..<($0 + phrase.count)]) == phrase }
    }

    // MARK: Draft only

    private static let holdPhrases: [[String]] = [
        "but wait", "actually wait", "maybe send", "maybe post", "maybe publish", "maybe share", "maybe invite",
        "might send", "might post", "might publish", "dont send", "do not send", "dont post", "do not post",
        "dont publish", "do not publish", "dont submit", "do not submit", "dont share", "do not share",
        "dont invite", "do not invite", "dont book", "do not book", "without sending", "without posting",
        "without publishing", "not yet", "hold off", "just a draft", "just draft", "only draft", "draft only",
        "only a draft", "as a draft", "before sending", "before you send", "before you post", "before you publish",
        "before it goes out", "let me review", "for my review", "ill send it myself", "i will send it myself",
        "ill post it myself", "ill publish it myself", "on second thought"
    ].map { $0.split(separator: " ").map(String.init) }

    /// Words that begin what a message should say. "Tell Sam to wait" is not a hold on sending.
    private static let quoteLeads: Set<String> = ["saying", "says", "say", "tell", "telling", "asking"]

    /// True when the user wants the thing prepared but not sent, or is not sure: "prepare the invite, but wait",
    /// "maybe send it as a test". Not sure counts as no.
    public static func asksForDraftOnly(_ command: String) -> Bool {
        for sentence in command.split(whereSeparator: { ".!?;\n".contains($0) }) {
            let ws = Array(words(String(sentence)).prefix { !quoteLeads.contains($0) })
            if ws.first == "wait" || holdPhrases.contains(where: { contains($0, in: ws) }) { return true }
        }
        return false
    }

    /// The user's standing answer after everything said in this task: a later clear "send it" lifts an earlier hold.
    public static func isDraftOnly(utterances: [String]) -> Bool {
        var held = false
        for text in utterances {
            if asksForDraftOnly(text) {
                held = true
            } else if OutboundSendPolicy.commandAsksToSend(text) || !verbs(in: text).isEmpty {
                held = false
            }
        }
        return held
    }

    // MARK: Buttons that publish

    private static let verbForms: [String: String] = [
        "publish": "publish", "post": "post", "tweet": "post", "invite": "invite", "book": "book", "reserve": "book"
    ]
    private static let inviteNouns: Set<String> = ["invite", "invites", "invitation", "invitations"]
    /// Words an instruction follows: "write it and publish it", "I want you to post this".
    private static let instructionLeads: Set<String> = ["and", "then", "please", "now", "just", "to", "you", "ok", "okay", "yes"]

    /// What the command tells Benson to do, as opposed to what it only mentions: "publish the post" asks to publish,
    /// "draft an invite" asks for nothing to go out.
    private static func verbs(in command: String) -> Set<String> {
        var found: Set<String> = []
        for sentence in command.split(whereSeparator: { ".!?;,\n".contains($0) }) {
            let ws = words(String(sentence))
            for (i, word) in ws.enumerated() where i == 0 || instructionLeads.contains(ws[i - 1]) {
                if let verb = verbForms[word] { found.insert(verb) }
                if word == "send", ws[(i + 1)...].contains(where: inviteNouns.contains) { found.insert("invite") }
                if word == "confirm", ws[(i + 1)...].contains(where: { $0 == "booking" || $0 == "reservation" }) { found.insert("book") }
            }
        }
        return found
    }

    /// True when the user's command itself asks for `verb` and does not hold it back.
    public static func commandAsks(for verb: String, in command: String) -> Bool {
        !asksForDraftOnly(command) && verbs(in: command).contains(verb)
    }

    private static let publishButtons: [(verb: String, labels: Set<String>)] = [
        ("publish", ["publish", "publish now", "publish post", "publish changes", "publish video", "publish site",
                     "publish page", "publish article", "schedule post", "go live"]),
        ("invite", ["send invite", "send invites", "send invitation", "send invitations", "send update", "save and send",
                    "save send", "invite and send"]),
        ("book", ["book now", "confirm booking", "confirm and book", "complete booking", "complete reservation",
                  "confirm reservation", "reserve now"]),
        ("post", ["post", "post all", "tweet", "post now", "share now"])
    ]

    /// What a button puts in front of other people, or nil. Only the whole label counts, so an article called
    /// "How to publish a book" is just a link.
    public static func verb(forButton label: String) -> String? {
        var ws = words(label)
        if ws.last == "button" { ws.removeLast() }
        guard !ws.isEmpty, ws.count <= 4 else { return nil }
        let clean = ws.joined(separator: " ")
        return publishButtons.first { $0.labels.contains(clean) }?.verb
    }

    // MARK: Recipient

    /// Words in a window title that name the app or the kind of window, never a person or channel.
    private static let titleNoise: Set<String> = [
        "gmail", "inbox", "outlook", "whatsapp", "messenger", "slack", "discord", "telegram", "signal", "messages",
        "message", "imessage", "direct", "linkedin", "microsoft", "teams", "proton", "mail", "yahoo", "icloud", "google",
        "chat", "chats", "new", "web", "chrome", "safari", "brave", "arc", "firefox", "edge", "browser", "channel",
        "conversation", "compose", "group", "home", "the", "and", "for", "you", "com", "workspace", "work", "personal",
        "send", "reply", "re", "fwd", "unread", "desktop", "app"
    ]

    /// Whether the open conversation is the one the user named: a word of the window title, other than the app's own
    /// name, is something they said. A title that names nobody does not count.
    public static func windowNamesRecipient(_ windowTitle: String, dictated: String) -> Bool {
        let said = Set(words(dictated))
        return words(windowTitle).contains { $0.count >= 2 && !titleNoise.contains($0) && said.contains($0) }
    }

    // MARK: Checks a site puts up for people

    private static let humanChecks: Set<String> = [
        "im not a robot", "i am not a robot", "verify you are human", "verify youre human", "verify that you are human",
        "confirm you are human", "press and hold", "press hold", "i am human", "im human"
    ]

    /// A control that asks for a person. Benson never presses it.
    public static func isHumanCheck(_ label: String) -> Bool {
        humanChecks.contains(words(label).joined(separator: " "))
    }
}

/// Messages that already went out, so a retry after a hiccup cannot deliver one twice.
public struct SentLedger: Sendable {
    public struct Entry: Equatable, Sendable {
        public let text: String
        public let place: String
        public let bundleID: String
        public let at: Date
    }

    public static let lifetime: TimeInterval = 900
    private static let limit = 40

    public private(set) var entries: [Entry] = []

    public init() {}

    private static func key(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    public mutating func note(text: String, place: String, bundleID: String, at: Date = Date()) {
        let clean = Self.key(text)
        guard !clean.isEmpty else { return }
        entries.removeAll { at.timeIntervalSince($0.at) > Self.lifetime }
        entries.append(Entry(text: clean, place: ApprovalTarget.normalizedTitle(place), bundleID: bundleID, at: at))
        if entries.count > Self.limit { entries.removeFirst(entries.count - Self.limit) }
    }

    /// True when the same words already went to the same place.
    public func alreadySent(text: String, place: String, bundleID: String, now: Date = Date()) -> Bool {
        let clean = Self.key(text), there = ApprovalTarget.normalizedTitle(place)
        return !clean.isEmpty && entries.contains {
            now.timeIntervalSince($0.at) <= Self.lifetime && $0.bundleID == bundleID && $0.place == there && $0.text == clean
        }
    }
}
