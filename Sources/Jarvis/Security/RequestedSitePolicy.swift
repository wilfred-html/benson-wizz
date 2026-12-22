import Foundation

/// Which web hosts count as asked for by the user, for the unrequested-link guard in `SafetyGate`.
///
/// After web or message content was on screen, opening a site the user did not name needs a confirmation,
/// because an injected instruction could use a visit to leak data. Two things make a named site count as
/// named even when the model reaches it by another address:
/// - Same-site aliases: one site under several domains ("take me to X" may open twitter.com, a YouTube link
///   may be youtu.be). Link shorteners that can point anywhere (t.co, bit.ly, lnkd.in) are never listed.
/// - Spoken names: "take me to crazy games" names crazygames.com, "open chess" names chess.com. A host counts
///   when its main label equals one spoken word, or two to four adjacent spoken words joined, ignoring case,
///   spaces and hyphens. Only the bare domain (or its www form) matches this way, never other subdomains,
///   and never a common word ("me.com" is not named by "take me to"). Nothing here guesses or opens a
///   domain: it only keeps the guard quiet when the model opens a site the user actually named.
///
/// Spoken names travel in the same `allowedWebHosts` set as hosts, as `name:` entries, so every caller of the
/// guard gets them without a new parameter. A `name:` entry never matches by suffix.
public enum RequestedSitePolicy {
    public static let spokenNamePrefix = "name:"

    /// Groups of domains that are one site. A host in a group stands for every other member.
    public static let sameSiteGroups: [[String]] = [
        ["x.com", "twitter.com"],
        ["youtube.com", "youtu.be", "youtube-nocookie.com"],
        ["reddit.com", "redd.it"],
        ["facebook.com", "fb.com", "messenger.com"],
        ["instagram.com", "instagr.am"],
        ["chatgpt.com", "chat.openai.com"],
        ["gmail.com", "mail.google.com"],
        ["discord.com", "discord.gg", "discordapp.com"],
        ["whatsapp.com", "wa.me"],
        ["spotify.com", "spoti.fi"],
        ["amazon.com", "amzn.com", "amzn.to"],
        ["gemini.google.com", "bard.google.com"],
        ["wikipedia.org", "wikimedia.org"]
    ]

    /// Two-label public suffixes, so the main label of "bbc.co.uk" is "bbc".
    private static let twoLabelSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "com.au", "net.au", "org.au", "co.nz", "co.jp", "ne.jp", "or.jp",
        "com.br", "com.mx", "co.in", "co.za", "com.sg", "com.tr", "com.cn", "com.hk", "co.kr", "com.ar", "co.il"
    ]

    /// Words that never name a site on their own: filler, pronouns, and the verbs that lead a command.
    private static let notANameWords: Set<String> = [
        "the", "a", "an", "to", "me", "my", "i", "you", "your", "we", "us", "our", "it", "its", "this", "that",
        "these", "those", "and", "or", "but", "then", "so", "of", "on", "in", "at", "for", "from", "with",
        "into", "onto", "up", "down", "over", "out", "off", "by", "as", "is", "are", "be", "do", "can", "could",
        "would", "will", "please", "now", "just", "some", "any", "all", "new", "go", "get", "take", "open",
        "visit", "launch", "start", "show", "bring", "pull", "head", "navigate", "switch", "find", "search",
        "look", "play", "watch", "check", "use", "let", "lets", "let's", "want", "need", "like", "site",
        "website", "page", "app", "tab", "web", "online", "hey", "ok", "okay", "benson", "jarvis", "um", "uh"
    ]

    private static func canonical(_ host: String) -> String {
        var low = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while low.hasSuffix(".") { low.removeLast() }
        if low.hasPrefix("www.") { low = String(low.dropFirst(4)) }
        return low
    }

    private static func isSameOrSubdomain(_ host: String, of domain: String) -> Bool {
        host == domain || host.hasSuffix(".\(domain)")
    }

    /// Every domain that is the same site as `host` (empty when `host` is in no group). A subdomain of a
    /// member ("m.youtube.com") belongs to that member's group.
    public static func sameSiteAliases(of host: String) -> Set<String> {
        let h = canonical(host)
        guard !h.isEmpty else { return [] }
        for group in sameSiteGroups where group.contains(where: { isSameOrSubdomain(h, of: $0) }) {
            return Set(group)
        }
        return []
    }

    /// True when `host` is `allowed` itself, a subdomain of it, or the same site under another of its domains.
    public static func hostMatches(_ host: String, allowedHost allowed: String) -> Bool {
        let h = canonical(host)
        let a = canonical(allowed)
        guard !h.isEmpty, !a.isEmpty else { return false }
        if isSameOrSubdomain(h, of: a) { return true }
        let aliases = sameSiteAliases(of: a)
        guard !aliases.isEmpty else { return false }
        return aliases.contains { isSameOrSubdomain(h, of: $0) }
    }

    /// The site's main label ("crazygames" for www.crazygames.com, "bbc" for bbc.co.uk) with hyphens removed,
    /// or nil when the host has subdomains other than www (those never match a spoken name).
    public static func mainLabel(ofBareDomain host: String) -> String? {
        let labels = canonical(host).split(separator: ".").map(String.init)
        guard labels.count >= 2, labels.allSatisfy({ !$0.isEmpty }) else { return nil }
        let lastTwo = labels.suffix(2).joined(separator: ".")
        let suffixCount = (labels.count >= 3 && twoLabelSuffixes.contains(lastTwo)) ? 2 : 1
        guard labels.count == suffixCount + 1 else { return nil }
        let label = labels[0].replacingOccurrences(of: "-", with: "")
        return label.isEmpty ? nil : label
    }

    private static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map { $0.replacingOccurrences(of: "'", with: "") }
            .filter { !$0.isEmpty }
    }

    /// Names a command says, as `name:` entries: each word and each run of two to four adjacent words joined,
    /// except runs that start or end with a word that never names a site, and single words under 3 letters.
    public static func spokenNameEntries(from command: String) -> Set<String> {
        let ws = words(command)
        guard !ws.isEmpty else { return [] }
        var names = Set<String>()
        for start in ws.indices {
            for length in 1...4 where start + length <= ws.count {
                let run = Array(ws[start..<(start + length)])
                guard let first = run.first, let last = run.last,
                      !notANameWords.contains(first), !notANameWords.contains(last) else { continue }
                let joined = run.joined()
                guard joined.count >= 3, joined.count <= 63 else { continue }
                if length == 1 && first.allSatisfy(\.isNumber) { continue }
                names.insert(spokenNamePrefix + joined)
            }
        }
        return names
    }

    /// True when the bare domain `host` is named by one of the `name:` entries in `allowed`.
    public static func matchesSpokenName(_ host: String, allowed: Set<String>) -> Bool {
        guard let label = mainLabel(ofBareDomain: host) else { return false }
        return allowed.contains(spokenNamePrefix + label)
    }

    /// True when `text` (a page title or an app name) holds a name the user said: one of its words, or two to
    /// four adjacent words joined, is a `name:` entry in `allowed`.
    public static func textNamesSpokenSite(_ text: String, allowed: Set<String>) -> Bool {
        let ws = words(text)
        guard !ws.isEmpty else { return false }
        for start in ws.indices {
            for length in 1...4 where start + length <= ws.count {
                let joined = ws[start..<(start + length)].joined()
                if joined.count >= 3, allowed.contains(spokenNamePrefix + joined) { return true }
            }
        }
        return false
    }
}
