import AppKit

/// The Mac's own dictionary: tells an ordinary English word from a name or a slip of the ear.
public enum EnglishWords {
    public static func contains(_ word: String) -> Bool {
        let low = word.lowercased()
        return ["en_US", "en_GB"].contains { language in
            NSSpellChecker.shared.checkSpelling(
                of: low, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }
}

/// Fast (<2 ms) deterministic post-ASR phonetic & fuzzy entity snapper.
/// Snaps misheard ASR tokens against live visible screen entities (AX/DOM button & link labels,
/// browser tab titles, active window title, and `memory.md` names) — improving recognition accuracy
/// for BOTH Earlybird AND Parakeet `v2` (which has no decode-time custom vocabulary) as well as `v3`.
public enum ScreenEntitySnapper {

    public struct SnapReplacement: Equatable, Sendable {
        public let from: String
        public let to: String

        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    public struct SnapResult: Equatable, Sendable {
        public let text: String
        public let replacements: [SnapReplacement]

        public var didSnap: Bool { !replacements.isEmpty }
    }

    /// Core command words, prepositions, and high-frequency everyday English words that must NEVER be
    /// snapped as standalone single tokens onto a screen entity (preventing false positives).
    private static let protectedCommandWords: Set<String> = [
        "open", "close", "click", "press", "tap", "hit", "push", "check", "uncheck", "toggle",
        "select", "highlight", "focus", "switch", "show", "hide", "scroll", "swipe", "drag", "drop",
        "type", "write", "dictate", "say", "tell", "ask", "search", "find", "look", "go", "navigate",
        "play", "pause", "resume", "stop", "wait", "cancel", "abort", "undo", "redo", "back", "forward",
        "next", "previous", "prev", "first", "second", "third", "last", "top", "bottom", "left", "right",
        "up", "down", "new", "tab", "tabs", "window", "windows", "app", "page", "site", "link", "button",
        "save", "run", "start", "quit", "exit", "kill", "sleep", "wake", "mute", "unmute", "louder", "quieter",
        "copy", "paste", "cut", "delete", "remove", "erase", "clear", "change", "replace", "insert", "add",
        "put", "before", "after", "capitalize", "send", "reply", "email", "mail", "message", "call", "text",
        "read", "edit", "view", "help", "home", "file", "folder", "move", "make", "take", "give", "keep",
        "turn", "set", "get", "let", "use", "try", "see", "know", "want", "need", "like", "just", "only",
        "also", "even", "well", "good", "great", "nice", "fine", "sure", "okay", "yeah", "yes", "no", "not",
        "please", "thanks", "thank", "sorry", "hello", "hey", "hi", "bye",
        "the", "and", "then", "that", "this", "these", "those", "with", "from", "into", "onto", "over",
        "under", "about", "for", "to", "in", "on", "at", "of", "by", "as", "or", "if", "so", "but", "yet",
        "my", "your", "our", "his", "her", "its", "their", "me", "you", "him", "them", "us", "we", "they",
        "is", "are", "was", "were", "be", "been", "being", "have", "has", "had", "do", "does", "did",
        "will", "would", "can", "could", "should", "may", "might", "must",
        "what", "where", "when", "who", "why", "how", "which", "here", "there", "now", "all", "some",
        "any", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "word", "words", "line", "lines", "sentence", "paragraph", "settings", "menu", "bar", "icon",
        "box", "field", "input", "note", "notes", "list", "item", "part", "name", "time", "work", "code",
        "test", "more", "less", "most", "very", "much", "many", "again", "still", "already", "numbers"
    ]

    /// Extracts clean, deduplicated entity phrases (1–3 words) from live visible screen sources + memory.
    public static func extractEntities(
        axTitles: [String],
        windowTitle: String? = nil,
        tabTitles: [String] = [],
        memorySnippet: String? = nil,
        maxEntities: Int = 80
    ) -> [String] {
        guard maxEntities > 0 else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        out.reserveCapacity(min(maxEntities, 80))

        func addEntity(_ raw: String, requireDistinctive: Bool = false) {
            guard out.count < maxEntities else { return }
            let redacted = PrivacyRedactor.redactText(raw)
            let cleaned = redacted
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "•·|—–-:,;()[]{}\"'")))
            guard cleaned.count >= 3, cleaned.count <= 36 else { return }
            let low = cleaned.lowercased()
            if low.contains("redacted") || low.contains("unlabeled") || low.contains("password") { return }
            let words = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty, words.count <= 3 else { return }
            let letterCount = cleaned.filter(\.isLetter).count
            guard letterCount >= 3 else { return }
            // Skip pure hex hashes / numeric IDs
            if words.count == 1 {
                let singleLow = words[0].lowercased()
                if protectedCommandWords.contains(singleLow) { return }
                let hexCount = words[0].filter { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }.count
                if words[0].count >= 7 && hexCount == words[0].count && words[0].contains(where: \.isNumber) {
                    return
                }
                if requireDistinctive {
                    let startsUpper = words[0].first?.isUppercase == true
                    let hasCamel = words[0].dropFirst().contains(where: \.isUppercase)
                    guard startsUpper || hasCamel || words[0].count >= 6 else { return }
                }
            }
            if seen.insert(low).inserted {
                out.append(cleaned)
            }
        }

        // 1. Live visible AX/DOM element labels (buttons, links, tabs, headings)
        for title in axTitles {
            addEntity(title)
            // The names inside an address or a handle ("github.com/kenveroworks", "@tanyabuilds"), however few its parts.
            if title.contains("@") || title.contains("/") || title.contains(".") {
                for name in NameMatcher.names(in: title) where name != title { addEntity(name, requireDistinctive: true) }
            }
            // Also index distinctive proper-noun tokens inside longer UI labels (e.g. "Open Supabase Dashboard")
            let parts = title.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "'" }).map(String.init)
            if parts.count > 3 {
                for p in parts {
                    addEntity(p, requireDistinctive: true)
                }
            }
        }

        // 2. Browser tab titles & active window title (split on standard separators " - ", " | ", " — ")
        let titleSources = (windowTitle.map { [$0] } ?? []) + tabTitles
        for title in titleSources {
            let segments = title
                .replacingOccurrences(of: " — ", with: "\n")
                .replacingOccurrences(of: " – ", with: "\n")
                .replacingOccurrences(of: " - ", with: "\n")
                .replacingOccurrences(of: " | ", with: "\n")
                .replacingOccurrences(of: " · ", with: "\n")
                .split(separator: "\n")
                .map(String.init)
            for seg in segments {
                addEntity(seg, requireDistinctive: true)
                for term in ParakeetLocalSTT.extractWindowTitleTerms(from: seg, maxTerms: 6) {
                    addEntity(term, requireDistinctive: true)
                }
            }
        }

        // 3. Proper names / entities from `memory.md` (both single names and "First Last" pairs!)
        if let memory = memorySnippet, !memory.isEmpty {
            let redactedMem = PrivacyRedactor.redactText(memory)
            let tokens = redactedMem.split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "-" }).map(String.init)
            for idx in 0..<tokens.count {
                let tok = tokens[idx]
                guard tok.first?.isUppercase == true, tok.count >= 3 else { continue }
                // Pair consecutive capitalized tokens ("Sarah Chen", "Acme Corp")
                if idx + 1 < tokens.count {
                    let next = tokens[idx + 1]
                    if next.first?.isUppercase == true, next.count >= 2,
                       !protectedCommandWords.contains(tok.lowercased()),
                       !protectedCommandWords.contains(next.lowercased()) {
                        addEntity("\(tok) \(next)")
                    }
                }
                addEntity(tok, requireDistinctive: true)
            }
        }

        return out
    }

    /// Lightweight deterministic English phonetic key (Metaphone-inspired, ~5 µs per string).
    public static func phoneticKey(_ raw: String) -> String {
        let lower = raw.lowercased().filter(\.isLetter)
        guard !lower.isEmpty else { return "" }
        let chars = Array(lower)
        var out: [Character] = []
        out.reserveCapacity(chars.count)

        var i = 0
        while i < chars.count {
            let c = chars[i]
            let next: Character? = (i + 1 < chars.count) ? chars[i + 1] : nil
            let next2: Character? = (i + 2 < chars.count) ? chars[i + 2] : nil

            // Silent leading digraphs
            if i == 0 && ((c == "k" && next == "n") || (c == "w" && next == "r") || (c == "p" && next == "s")) {
                i += 1
                continue
            }

            let emitted: Character?
            switch c {
            case "a", "e", "i", "o", "u", "y":
                emitted = (i == 0) ? "a" : nil
                i += 1
            case "p":
                if next == "h" {
                    emitted = "f"
                    i += 2
                } else {
                    emitted = "p"
                    i += 1
                }
            case "c":
                if next == "h" {
                    emitted = "x"
                    i += 2
                } else if next == "k" {
                    emitted = "k"
                    i += 2
                } else if next == "e" || next == "i" || next == "y" {
                    emitted = "s"
                    i += 1
                } else {
                    emitted = "k"
                    i += 1
                }
            case "q":
                emitted = "k"
                i += (next == "u") ? 2 : 1
            case "s":
                if next == "h" {
                    emitted = "x"
                    i += 2
                } else {
                    emitted = "s"
                    i += 1
                }
            case "t":
                if next == "h" {
                    emitted = "0"
                    i += 2
                } else if next == "i" && (next2 == "o" || next2 == "a") {
                    emitted = "x"
                    i += 1
                } else {
                    emitted = "t"
                    i += 1
                }
            case "g":
                if next == "h" {
                    emitted = nil
                    i += 2
                } else if next == "e" || next == "i" || next == "y" {
                    emitted = "j"
                    i += 1
                } else {
                    emitted = "g"
                    i += 1
                }
            case "x":
                if out.last != "k" { out.append("k") }
                emitted = "s"
                i += 1
            case "z":
                emitted = "s"
                i += 1
            case "v":
                emitted = "f"
                i += 1
            case "w":
                // Keep 'w' before a vowel, drop silent trailing/pre-consonant 'w'
                if let n = next, "aeiouy".contains(n) {
                    emitted = "w"
                } else {
                    emitted = nil
                }
                i += 1
            case "h":
                // Keep 'h' before a vowel when not preceded by a vowel
                let prevIsVowel = i > 0 && "aeiouy".contains(chars[i - 1])
                if let n = next, "aeiouy".contains(n), !prevIsVowel {
                    emitted = "h"
                } else {
                    emitted = nil
                }
                i += 1
            default:
                emitted = c
                i += 1
            }

            if let ch = emitted, out.last != ch {
                out.append(ch)
            }
        }
        return String(out)
    }

    private struct IndexedEntity {
        let display: String
        let lower: String
        let joined: String
        let wordCount: Int
        let phonetic: String
        let firstPhonetic: Character?
    }

    /// Snaps misheard tokens/spans in `transcript` against live `entities` deterministically in <2 ms.
    ///
    /// Only what is not plain English is put right. Ordinary words that sound a little like an ordinary label ("full"
    /// next to a Follow button) are what was said; `isWord` tells which words those are.
    public static func snap(
        _ transcript: String,
        entities: [String],
        isWord: (String) -> Bool = EnglishWords.contains
    ) -> SnapResult {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !entities.isEmpty else {
            return SnapResult(text: transcript, replacements: [])
        }

        let indexed: [IndexedEntity] = entities.compactMap { raw in
            let disp = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let joined = disp.lowercased().filter { $0.isLetter || $0.isNumber }
            guard joined.count >= 4 else { return nil }
            let phon = phoneticKey(joined)
            guard phon.count >= 2 else { return nil }
            return IndexedEntity(
                display: disp,
                lower: disp.lowercased(),
                joined: joined,
                wordCount: disp.split(whereSeparator: \.isWhitespace).count,
                phonetic: phon,
                firstPhonetic: phon.first
            )
        }
        guard !indexed.isEmpty else {
            return SnapResult(text: transcript, replacements: [])
        }

        let rawTokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        let trimPunct = CharacterSet.punctuationCharacters.union(.symbols)

        func splitPunct(_ tok: String) -> (lead: String, core: String, trail: String) {
            var start = tok.startIndex
            while start < tok.endIndex, tok[start].unicodeScalars.allSatisfy({ trimPunct.contains($0) }) {
                start = tok.index(after: start)
            }
            var end = tok.endIndex
            while end > start {
                let prev = tok.index(before: end)
                if tok[prev].unicodeScalars.allSatisfy({ trimPunct.contains($0) }) {
                    end = prev
                } else {
                    break
                }
            }
            return (String(tok[..<start]), String(tok[start..<end]), String(tok[end...]))
        }

        let parts = rawTokens.map(splitPunct)
        var output: [String] = []
        output.reserveCapacity(rawTokens.count)
        var replacements: [SnapReplacement] = []

        var i = 0
        while i < parts.count {
            var bestMatch: (spanLen: Int, entity: IndexedEntity, score: Double)? = nil

            // Try longest span first (up to 3 words) so split brand names ("Supa base" -> "Supabase")
            // and two-word names ("Sara Chan" -> "Sarah Chen") snap as a single coherent unit!
            let maxSpan = min(3, parts.count - i)
            for spanLen in stride(from: maxSpan, through: 1, by: -1) {
                let spanParts = parts[i..<(i + spanLen)]
                let cores = spanParts.map(\.core)
                if cores.contains(where: \.isEmpty) { continue }
                let lowCores = cores.map { $0.lowercased() }

                // Never include leading or trailing protected command/function words in a snap span
                if protectedCommandWords.contains(lowCores[0]) || protectedCommandWords.contains(lowCores[lowCores.count - 1]) {
                    continue
                }
                // Do not snap across sentence punctuation inside a multi-word span
                if spanLen > 1 {
                    var crossesBoundary = false
                    for k in 0..<(spanLen - 1) {
                        if !spanParts[spanParts.startIndex + k].trail.isEmpty {
                            crossesBoundary = true
                            break
                        }
                    }
                    if crossesBoundary { continue }
                }

                let spanLower = lowCores.joined(separator: " ")
                let spanJoined = spanLower.filter { $0.isLetter || $0.isNumber }
                guard spanJoined.count >= 4 else { continue }
                let spanPhon = phoneticKey(spanJoined)
                guard spanPhon.count >= 2 else { continue }

                // If the transcript already matches an entity verbatim (case-insensitively), do not snap it
                // to a *different* entity; keep it verbatim!
                if indexed.contains(where: { $0.lower == spanLower }) {
                    if spanLen == 1 {
                        bestMatch = nil
                    }
                    break
                }

                var topForSpan: (entity: IndexedEntity, score: Double)? = nil
                var secondScore: Double = 0

                for ent in indexed {
                    // Prevent matching a 3-word random span onto a tiny 1-word entity or vice versa unless joined splits match
                    if spanLen > ent.wordCount + 1 { continue }
                    if ent.wordCount > spanLen + 1 { continue }

                    let lenDiff = abs(spanJoined.count - ent.joined.count)
                    if lenDiff > max(2, ent.joined.count / 3) { continue }

                    let score: Double
                    if spanJoined == ent.joined {
                        // Joined exact match ("supa base" -> "Supabase", "git hub" -> "GitHub")!
                        score = 0.99
                    } else if spanPhon == ent.phonetic {
                        let dist = levenshtein(spanJoined, ent.joined, limit: 4)
                        let maxAllowed = max(2, ent.joined.count / 2)
                        guard dist <= maxAllowed else { continue }
                        score = 0.94 - Double(dist) * 0.03
                    } else {
                        // Tight edit-distance fallback for single-char/two-char ASR slips ("githab" -> "GitHub")
                        guard spanPhon.first == ent.firstPhonetic else { continue }
                        let maxDist = ent.joined.count >= 8 ? 2 : (ent.joined.count >= 5 ? 1 : 0)
                        guard maxDist > 0 else { continue }
                        let dist = levenshtein(spanJoined, ent.joined, limit: maxDist + 1)
                        guard dist <= maxDist else { continue }
                        let phonDist = levenshtein(spanPhon, ent.phonetic, limit: 2)
                        guard phonDist <= 1 else { continue }
                        score = 0.84 - Double(dist) * 0.04
                    }

                    if let currentTop = topForSpan {
                        if score > currentTop.score {
                            secondScore = currentTop.score
                            topForSpan = (ent, score)
                        } else if score > secondScore {
                            secondScore = score
                        }
                    } else {
                        topForSpan = (ent, score)
                    }
                }

                // Require a clean winner (no close ambiguity between two distinct entities)
                if let top = topForSpan, top.score >= 0.78, (top.score - secondScore) >= 0.04 || secondScore == 0 {
                    // The same letters, split differently ("note book"), are the same words.
                    if spanJoined != top.entity.joined, cores.allSatisfy(isWord),
                       top.entity.display.split(whereSeparator: { !$0.isLetter && $0 != "'" }).allSatisfy({ isWord(String($0)) }) {
                        continue
                    }
                    if bestMatch == nil || top.score > bestMatch!.score + 0.03 {
                        bestMatch = (spanLen, top.entity, top.score)
                    }
                    if top.score >= 0.95 { break }
                }
            }

            if let match = bestMatch {
                let firstLead = parts[i].lead
                let lastTrail = parts[i + match.spanLen - 1].trail
                let originalSpan = parts[i..<(i + match.spanLen)].map(\.core).joined(separator: " ")
                output.append("\(firstLead)\(match.entity.display)\(lastTrail)")
                replacements.append(SnapReplacement(from: originalSpan, to: match.entity.display))
                i += match.spanLen
            } else {
                output.append(rawTokens[i])
                i += 1
            }
        }

        return SnapResult(text: output.joined(separator: " "), replacements: replacements)
    }

    private static func levenshtein(_ a: String, _ b: String, limit: Int) -> Int {
        let aChars = Array(a)
        let bChars = Array(b)
        if abs(aChars.count - bChars.count) > limit { return limit + 1 }
        if aChars.isEmpty { return bChars.count }
        if bChars.isEmpty { return aChars.count }
        var prev = Array(0...bChars.count)
        var curr = Array(repeating: 0, count: bChars.count + 1)
        for i in 1...aChars.count {
            curr[0] = i
            var rowMin = curr[0]
            for j in 1...bChars.count {
                let cost = aChars[i - 1] == bChars[j - 1] ? 0 : 1
                let val = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
                curr[j] = val
                if val < rowMin { rowMin = val }
            }
            if rowMin > limit { return limit + 1 }
            swap(&prev, &curr)
        }
        return prev[bChars.count]
    }
}
