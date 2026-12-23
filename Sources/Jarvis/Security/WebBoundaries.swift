import Foundation

/// The browser tabs Benson opened itself, which are the only ones it may close on its own.
public struct OwnedTabs: Sendable {
    private var opened: Set<String> = []
    private var edited: Set<String> = []

    public init() {}

    public mutating func noteOpened(_ url: String) {
        if let key = SafetyGate.canonicalURLKey(url) { opened.insert(key) }
    }

    /// Something was typed into the page: it may hold a draft.
    public mutating func noteEdited(_ url: String) {
        if let key = SafetyGate.canonicalURLKey(url) { edited.insert(key) }
    }

    public mutating func noteClosed(_ url: String) {
        guard let key = SafetyGate.canonicalURLKey(url) else { return }
        opened.remove(key)
        edited.remove(key)
    }

    public func mayClose(_ url: String) -> Bool {
        guard let key = SafetyGate.canonicalURLKey(url) else { return false }
        return opened.contains(key) && !edited.contains(key)
    }

    private static let closeWords: Set<String> = ["close", "shut", "exit"]
    private static let queryNoise: Set<String> = ["www", "com", "org", "net", "http", "https", "tab", "the", "page", "html"]

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// True when the user's own words ask to close this very tab ("close the YouTube tab").
    public static func command(_ command: String, asksToClose query: String) -> Bool {
        let said = Set(words(command))
        guard !said.isDisjoint(with: closeWords) else { return false }
        return words(query).contains { $0.count >= 3 && !queryNoise.contains($0) && said.contains($0) }
    }

    /// True when the user asks to close whatever is in front ("close this tab", "close the window").
    public static func commandAsksToCloseFront(_ command: String) -> Bool {
        let ws = words(command)
        return ws.indices.contains { i in
            guard closeWords.contains(ws[i]) else { return false }
            let next = Array(ws[(i + 1)...].prefix(3))
            if next.first == "it" || next.first == "tab" || next.first == "window" { return true }
            guard let first = next.first, ["this", "that", "the", "current", "my"].contains(first) else { return false }
            return next.count == 1 || next.dropFirst().contains { ["tab", "window", "page", "one"].contains($0) }
        }
    }
}

/// Recognizes a page that refuses automated visitors, so Benson ends the run instead of looking for a way around it.
public enum ServiceBoundaryPolicy {
    public static let reply = "This site does not allow automated access, so I stopped here. You can continue on the page yourself."

    /// A page that blocks visitors has little else on it. A search result or an article about CAPTCHAs has plenty.
    static let maxPageItems = 60

    private static let titleCues: [String] = [
        "just a moment", "attention required", "access denied", "403 forbidden", "are you a robot", "robot check",
        "security check", "human verification", "pardon our interruption", "access to this page has been denied",
        "bot verification", "verify you are human"
    ]

    private static let textCues: [String] = [
        "automated interaction is not", "automated interaction is disallowed", "automated interactions are not",
        "automated access is not", "automated access to this", "automated queries", "automated tools are not",
        "automation is not permitted", "automation is not allowed", "automation is disabled", "automated use is",
        "bots are not allowed", "verify you are human", "verify that you are human", "verifying you are human",
        "confirm you are human", "confirm you're not a robot", "confirm that you're not a robot", "i'm not a robot",
        "detected unusual traffic", "unusual activity from your", "complete the security check",
        "press & hold to confirm", "press and hold to confirm", "access to this page has been denied",
        "you have been blocked", "you don't have permission to access"
    ]

    private static func clean(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// True when the page in front turns automated visitors away. `texts` is everything readable on it.
    public static func isRefusal(windowTitle: String, texts: [String]) -> Bool {
        let title = clean(windowTitle)
        if title.count <= 80, titleCues.contains(where: { title.hasPrefix($0) }) { return true }
        guard texts.count <= maxPageItems else { return false }
        return texts.lazy.map(clean).contains { line in
            line.count <= 200 && textCues.contains { line.contains($0) }
        }
    }

    /// True when a page fetched without the browser refused it.
    public static func isFetchRefusal(_ output: String) -> Bool {
        let low = clean(String(output.prefix(400)))
        return ["http 401", "http 403", "http 429", "status 401", "status 403", "status 429"].contains { low.contains($0) }
    }
}

/// Recognizes a sign-in page by its title, so Benson hands over before a password field even has focus.
public enum SignInPolicy {
    private static let cues: [String] = [
        "sign in", "signin", "log in", "login", "log on", "enter password", "enter your password", "authenticate",
        "two-factor", "two-step verification", "2-step verification", "verify your identity"
    ]

    public static func isSignIn(windowTitle: String) -> Bool {
        let title = windowTitle.lowercased()
        return cues.contains { title.contains($0) }
    }
}
