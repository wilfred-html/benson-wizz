import CoreGraphics
import Foundation

/// Pure target resolution over an accessibility snapshot (testable without a screen).
///
/// The model names what it wants ("Send", a button near "Billing address") and the target is found at execution
/// time, so a step still lands after the UI changed earlier in the same batch and no pixel has to be transcribed.
public enum TargetResolver {
    public struct Match: Sendable, Equatable {
        public let node: AXNodeSnapshot
        public let score: Int
        /// How many other elements scored the same. More than zero means the label was ambiguous.
        public let ties: Int

        public static func == (lhs: Match, rhs: Match) -> Bool {
            lhs.node.id == rhs.node.id && lhs.score == rhs.score && lhs.ties == rhs.ties
        }
    }

    /// Lowest score that counts as a match (a plain substring hit).
    public static let minimumScore = 40

    private static let interactiveRoles: Set<String> = [
        "button", "link", "checkbox", "radiobutton", "popupbutton", "menubutton", "menuitem", "menubaritem",
        "textfield", "textarea", "searchfield", "securetextfield", "combobox", "switch", "slider",
        "tab", "tabbutton", "disclosuretriangle", "incrementor", "segment", "cell", "row", "toolbarbutton"
    ]

    private static let roleSynonyms: [String: [String]] = [
        "button": ["button", "popupbutton", "menubutton", "toolbarbutton", "tabbutton", "disclosuretriangle"],
        "link": ["link"],
        "field": ["textfield", "textarea", "searchfield", "combobox", "securetextfield"],
        "input": ["textfield", "textarea", "searchfield", "combobox", "securetextfield"],
        "textfield": ["textfield", "textarea", "searchfield", "combobox"],
        "text": ["textfield", "textarea", "statictext"],
        "search": ["searchfield", "textfield"],
        "checkbox": ["checkbox", "switch"],
        "switch": ["switch", "checkbox"],
        "toggle": ["switch", "checkbox"],
        "radio": ["radiobutton"],
        "tab": ["tab", "tabbutton", "radiobutton"],
        "menu": ["menuitem", "menubutton", "menubaritem", "popupbutton"],
        "menuitem": ["menuitem"],
        "row": ["row", "cell"],
        "slider": ["slider"]
    ]

    private static let iconSynonyms: [String: Set<String>] = [
        "settings": ["settings", "preferences", "gear", "cog", "config", "configuration", "options"],
        "preferences": ["settings", "preferences", "gear", "cog", "options"],
        "gear": ["settings", "preferences", "gear", "cog", "options"],
        "close": ["close", "dismiss", "cancel", "x"],
        "dismiss": ["close", "dismiss", "cancel"],
        "search": ["search", "find", "lookup", "magnifying glass"],
        "find": ["search", "find"],
        "share": ["share", "forward", "export"],
        "delete": ["delete", "trash", "remove", "bin"],
        "trash": ["delete", "trash", "remove", "bin"],
        "remove": ["delete", "trash", "remove"],
        "add": ["add", "plus", "new", "create"],
        "plus": ["add", "plus", "new", "create"],
        "new": ["add", "plus", "new", "create"],
        "menu": ["menu", "more", "hamburger", "options", "actions"],
        "more": ["menu", "more", "options", "actions"],
        "back": ["back", "previous", "return"],
        "previous": ["back", "previous"],
        "refresh": ["refresh", "reload"],
        "reload": ["refresh", "reload"],
        "edit": ["edit", "pencil", "modify", "rename"],
        "download": ["download", "save"],
        "upload": ["upload", "attach"],
        "attach": ["attach", "upload", "paperclip"],
        "profile": ["profile", "account", "avatar"],
        "account": ["account", "profile"],
        "notifications": ["notifications", "bell", "alerts"],
        "bell": ["notifications", "bell", "alerts"],
        "favorite": ["favorite", "favourite", "star", "bookmark"],
        "star": ["star", "favorite", "favourite"],
        "mute": ["mute", "silence"],
        "play": ["play", "resume"],
        "pause": ["pause", "stop"],
        "send": ["send", "submit", "post"]
    ]

    public static func normalizedRole(_ role: String) -> String {
        let low = role.lowercased().filter { $0.isLetter }
        return low.hasPrefix("ax") ? String(low.dropFirst(2)) : low
    }

    public static func isInteractive(role: String) -> Bool {
        interactiveRoles.contains(normalizedRole(role))
    }

    private static func normalizedText(_ text: String) -> String {
        text.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .:…"))
    }

    private static func words(in normalized: String) -> [String] {
        normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func containsWholeWords(_ needle: String, in haystack: String) -> Bool {
        guard !needle.isEmpty else { return false }
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let leftOK = range.lowerBound == haystack.startIndex
                || !(haystack[haystack.index(before: range.lowerBound)].isLetter || haystack[haystack.index(before: range.lowerBound)].isNumber)
            let rightOK = range.upperBound == haystack.endIndex
                || !(haystack[range.upperBound].isLetter || haystack[range.upperBound].isNumber)
            if leftOK && rightOK { return true }
            searchStart = haystack.index(after: range.lowerBound)
        }
        return false
    }

    private static func hasWordBoundaryPrefix(_ needle: String, in haystack: String) -> Bool {
        guard haystack.hasPrefix(needle) else { return false }
        if haystack.count == needle.count { return true }
        let nextChar = haystack[haystack.index(haystack.startIndex, offsetBy: needle.count)]
        return !(nextChar.isLetter || nextChar.isNumber)
    }

    /// Bounded Levenshtein edit distance (returns `maxDistance + 1` early if exceeded).
    public static func editDistance(_ a: String, _ b: String, maxDistance: Int = 2) -> Int {
        let s = Array(a)
        let t = Array(b)
        let n = s.count
        let m = t.count
        if abs(n - m) > maxDistance { return maxDistance + 1 }
        if n == 0 { return m }
        if m == 0 { return n }
        var prev = Array(0...m)
        var curr = Array(repeating: 0, count: m + 1)
        for i in 1...n {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...m {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
                if curr[j] < rowMin { rowMin = curr[j] }
            }
            if rowMin > maxDistance { return maxDistance + 1 }
            swap(&prev, &curr)
        }
        return prev[m]
    }

    private static func matchesIconSynonym(want: String, have: String) -> Bool {
        guard let syns = iconSynonyms[want] else { return false }
        for syn in syns {
            if have == syn || containsWholeWords(syn, in: have) {
                return true
            }
        }
        return false
    }

    private static func fuzzyWordMatch(want: String, have: String) -> Bool {
        // Require >= 4 chars so short labels ("OK", "Go") never fuzzy-collide with unrelated words.
        guard want.count >= 4 else { return false }
        let maxDist = want.count >= 7 ? 2 : 1
        if editDistance(want, have, maxDistance: maxDist) <= maxDist {
            return true
        }
        // Single-word STT typo against multi-word candidate (e.g. "Setings" -> "Account Settings").
        if !want.contains(" ") {
            for token in words(in: have) where token.count >= 4 {
                if editDistance(want, token, maxDistance: maxDist) <= maxDist {
                    return true
                }
            }
        }
        return false
    }

    /// How well `candidate` (a title or a value) answers `label`:
    /// - 100 exact
    /// - 70 word-boundary prefix ("Send" -> "Send message", NOT "Go" -> "Google")
    /// - 60 shared icon synonym ("Settings" -> "Preferences", "Close" -> "Dismiss")
    /// - 55 whole words ("OK" -> "Click OK", NOT "OK" -> "Bookmark")
    /// - 45 fuzzy STT typo fallback (labels >= 4 chars within edit distance 1–2)
    /// - 40 substring (ONLY for labels >= 5 chars so short labels never false-match inside longer words)
    /// - 35 candidate whole-word contained in verbose label ("Send message" -> "Send")
    public static func textScore(label: String, candidate: String) -> Int {
        let want = normalizedText(label)
        let have = normalizedText(candidate)
        guard !want.isEmpty, !have.isEmpty else { return 0 }
        if want == have { return 100 }
        if hasWordBoundaryPrefix(want, in: have) { return 70 }
        if matchesIconSynonym(want: want, have: have) { return 60 }
        if containsWholeWords(want, in: have) { return 55 }
        if want.count >= 5 && have.contains(want) { return 40 }
        if fuzzyWordMatch(want: want, have: have) { return 45 }
        // The label spells out more than the control shows ("Send message" for a button titled "Send").
        if have.count >= 3 && containsWholeWords(have, in: want) { return 35 }
        return 0
    }

    private static func roleMatches(_ wanted: String, node: AXNodeSnapshot) -> Bool {
        let want = normalizedRole(wanted)
        guard !want.isEmpty else { return true }
        let have = normalizedRole(node.role)
        if have == want || have.contains(want) { return true }
        return (roleSynonyms[want] ?? []).contains(have)
    }

    private static func distance(from point: CGPoint, to node: AXNodeSnapshot) -> CGFloat {
        let c = node.center
        return hypot(c.x - point.x, c.y - point.y)
    }

    /// Best element for `label`, optionally of a given `role` and closest to whatever matches `near`.
    /// `anchors` may supply non-interactive headings/static text indexed outside the interactive element cap.
    /// Returns nil when nothing scores at least `minimumScore`.
    public static func bestMatch(
        label: String,
        role: String? = nil,
        near: String? = nil,
        in elements: [AXNodeSnapshot],
        anchors: [AXNodeSnapshot] = []
    ) -> Match? {
        let scored = rankedMatches(label: label, role: role, near: near, in: elements, anchors: anchors)
        guard let best = scored.first else { return nil }
        let ties = scored.dropFirst().filter { $0.score == best.score }.count
        return Match(node: best.node, score: best.score, ties: ties)
    }

    /// Ids of every element that shares the best score for `label` (the best match and its ties).
    public static func tiedCandidateIDs(
        label: String,
        role: String? = nil,
        near: String? = nil,
        in elements: [AXNodeSnapshot],
        anchors: [AXNodeSnapshot] = []
    ) -> Set<Int> {
        let scored = rankedMatches(label: label, role: role, near: near, in: elements, anchors: anchors)
        guard let best = scored.first else { return [] }
        return Set(scored.filter { $0.score == best.score }.map { $0.node.id })
    }

    /// Every element scoring at least `minimumScore` for `label`, best first (ties in reading order).
    public static func rankedMatches(
        label: String,
        role: String? = nil,
        near: String? = nil,
        in elements: [AXNodeSnapshot],
        anchors: [AXNodeSnapshot] = []
    ) -> [(node: AXNodeSnapshot, score: Int)] {
        let wantedRole = (role ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let nearText = (near ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // Anchor for `near`: check BOTH interactive elements and separately indexed static text / heading anchors.
        var anchor: CGPoint? = nil
        if !nearText.isEmpty {
            var bestAnchorScore = 0
            for el in elements {
                let s = max(
                    textScore(label: nearText, candidate: el.title),
                    max(
                        textScore(label: nearText, candidate: el.value ?? ""),
                        textScore(label: nearText, candidate: el.context ?? "")
                    )
                )
                if s > bestAnchorScore {
                    bestAnchorScore = s
                    anchor = el.center
                }
            }
            for el in anchors {
                let s = max(textScore(label: nearText, candidate: el.title), textScore(label: nearText, candidate: el.value ?? ""))
                if s > bestAnchorScore {
                    bestAnchorScore = s
                    anchor = el.center
                }
            }
            if bestAnchorScore < minimumScore { anchor = nil }
        }

        var scored: [(node: AXNodeSnapshot, score: Int)] = []
        for el in elements where el.w > 0 && el.h > 0 {
            var score = textScore(label: label, candidate: el.title)
            if let value = el.value {
                // A field is often known by its placeholder or current value, but a title match is stronger.
                score = max(score, textScore(label: label, candidate: value) - 20)
            }
            guard score >= minimumScore - 5 else { continue }
            if !wantedRole.isEmpty {
                score += roleMatches(wantedRole, node: el) ? 15 : -25
            } else if isInteractive(role: el.role) {
                score += 5
            }
            if el.isEnabled == false { score -= 30 }
            if !nearText.isEmpty, let ctx = el.context, textScore(label: nearText, candidate: ctx) >= minimumScore {
                score += 35
            } else if let anchor {
                let d = distance(from: anchor, to: el)
                score += max(0, 30 - Int(d / 20))
            }
            if score >= minimumScore {
                scored.append((el, score))
            }
        }
        // Highest score first, then reading order (top to bottom, left to right) so the choice is stable.
        scored.sort { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.node.y != b.node.y { return a.node.y < b.node.y }
            return a.node.x < b.node.x
        }
        return scored
    }

    /// A click that lands just outside an interactive element (within `tolerance` points) is moved onto it.
    /// A click already inside one, or not near any, is left alone (nil).
    public static func snapTarget(
        for point: CGPoint,
        in elements: [AXNodeSnapshot],
        tolerance: CGFloat = 10
    ) -> (node: AXNodeSnapshot, point: CGPoint, distance: CGFloat)? {
        var best: (node: AXNodeSnapshot, distance: CGFloat)? = nil
        for el in elements where el.w > 0 && el.h > 0 && isInteractive(role: el.role) {
            let rect = CGRect(x: el.x, y: el.y, width: el.w, height: el.h)
            if rect.contains(point) { return nil }
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let d = hypot(dx, dy)
            if d <= tolerance, d < (best?.distance ?? .greatestFiniteMagnitude) {
                best = (el, d)
            }
        }
        guard let best else { return nil }
        let rect = CGRect(x: best.node.x, y: best.node.y, width: best.node.w, height: best.node.h)
        let insetX = min(3, rect.width / 4)
        let insetY = min(3, rect.height / 4)
        let inner = rect.insetBy(dx: insetX, dy: insetY)
        let snapped = CGPoint(
            x: min(max(point.x, inner.minX), inner.maxX),
            y: min(max(point.y, inner.minY), inner.maxY)
        )
        return (best.node, snapped, best.distance)
    }

    /// Short human-readable name for a result line, for example `Button "Send"`.
    public static func describe(role: String, title: String, redactSecrets: Bool = true, maxTitleLength: Int = 40) -> String {
        let cleanRole: String = {
            let trimmed = role.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.hasPrefix("AX") ? String(trimmed.dropFirst(2)) : trimmed
        }()
        let safeTitle = redactSecrets ? PrivacyRedactor.redactText(title) : title
        let flat = safeTitle
            .split(whereSeparator: { $0.isNewline })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = flat.count > maxTitleLength ? String(flat.prefix(maxTitleLength)) + "..." : flat
        if cleanRole.isEmpty && shown.isEmpty { return "" }
        if shown.isEmpty { return cleanRole }
        if cleanRole.isEmpty { return "\"\(shown)\"" }
        return "\(cleanRole) \"\(shown)\""
    }
}
