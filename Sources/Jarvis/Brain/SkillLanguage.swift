import Foundation

/// What the user wants to do with their saved skills.
public enum SkillIntent: Sendable, Equatable {
    /// Make a skill from what was just done. A nil name means they did not give one.
    case save(name: String?, scope: SkillScope)
    /// Add what was just done to the end of a saved skill.
    case add(to: String)
    case run(String)
    /// They clearly asked for a skill, but there is none with that name.
    case unknown(String)
    /// "Run a skill", without saying which.
    case which
    case list
    case describe(String)
    /// A nil old name means the skill used last; a nil new name means they did not give one.
    case rename(String?, to: String?)
    /// `sure` is false when the wording left some doubt, so Benson asks first.
    case delete(String?, sure: Bool)
    case deleteAll
    case automatic(String?, enabled: Bool)
    /// They want to change what a skill does.
    case edit(String)
    case help
    /// They described a new skill instead of showing it.
    case doItFirst
}

/// Which of the recent commands a new skill is made from.
public enum SkillScope: Sendable, Equatable {
    /// What was just done: the commands that belong together (`SkillRecorder`).
    case recent
    case last(Int)
    /// Everything since the session began.
    case everything
}

/// Understands requests about skills in the user's own words.
///
/// There is no list of sentences here. A request is taken apart into what it is made of (a saved skill's name, the
/// word "skill", a verb, words that point at what was just done, small filler words) and it counts only when nothing
/// is left over. "Get rid of the morning setup one" has nothing left over; "cancel my morning setup meeting" has
/// "cancel" and "meeting", so it is an ordinary command.
///
/// Making a skill always needs the word "skill": "save this as budget" saves a file.
public enum SkillLanguage {

    // MARK: - Words

    private static let makeVerbs: Set<String> = [
        "save", "make", "create", "turn", "convert", "remember", "store", "record", "build", "learn", "memorize", "memorise",
        "capture", "register", "generate", "transform", "define", "bookmark", "preserve"
    ]
    /// These make a skill only when they point at what was just done ("add that as a skill").
    private static let weakMakeVerbs: Set<String> = ["add", "put", "set", "keep", "take", "have", "be", "get", "write", "do", "call", "name", "use", "become", "needs", "need", "commit"]
    private static let objectWords: Set<String> = ["this", "that", "it", "these", "those", "them", "everything"]
    private static let taskNouns: Set<String> = [
        "thing", "things", "step", "steps", "command", "commands", "task", "tasks", "action", "actions", "stuff", "sequence",
        "workflow", "routine", "process", "part", "bit", "one", "ones", "work", "job", "bunch", "flow", "session", "request", "requests"
    ]
    private static let doneWords: Set<String> = [
        "what", "which", "we", "i", "you", "ive", "weve", "youve", "just", "did", "done", "have", "has", "been", "doing", "was", "were",
        "had", "went", "through", "how", "made", "built", "shall", "going", "memory", "every", "single", "time", "again", "exactly", "minute", "minutes", "hour", "while", "happened", "happen", "should", "would", "could", "can", "asked", "told", "last", "previous", "recent", "latest", "past", "first", "whole", "entire", "full",
        "all", "both", "of", "the", "so", "far", "today", "now", "here", "there", "does", "above", "before", "same", "exact", "couple", "few", "together",
        "since", "start", "beginning", "session", "do"
    ]
    private static let numbers: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "couple": 2, "few": 3
    ]
    private static let glue: Set<String> = [
        "as", "into", "to", "in", "a", "an", "the", "my", "our", "your", "new", "for", "me", "us", "up", "out", "from", "with", "and",
        "then", "under", "own", "reusable", "saved", "using", "based", "on", "another", "is", "are", "be", "it", "its", "also", "one",
        "little", "quick", "nice", "personal", "custom", "called", "named", "please", "thanks", "ok", "okay", "at", "by", "off", "some",
        "just", "kind", "sort", "benson", "bensons"
    ]
    private static let runVerbs: Set<String> = [
        "run", "use", "do", "start", "launch", "play", "execute", "trigger", "fire", "perform", "begin", "activate", "kick", "open",
        "load", "hit", "repeat", "redo", "try", "go", "apply", "invoke", "running", "doing", "initiate"
    ]
    /// These open files, pages and music too, so they run a skill only next to the word "skill".
    private static let vagueRunVerbs: Set<String> = ["open", "play", "go", "try", "apply", "use"]
    /// "Use my morning setup skill to get me started": why, not what.
    private static let purposeFill: Set<String> = [
        "to", "so", "that", "i", "we", "can", "get", "me", "us", "my", "our", "the", "started", "going", "ready", "set", "up", "day",
        "morning", "work", "everything", "things", "begin", "start", "kick", "off", "moving", "rolling", "prepared", "help", "today", "for"
    ]
    private static let deleteVerbs: Set<String> = [
        "delete", "remove", "erase", "forget", "trash", "scrap", "ditch", "drop", "discard", "bin", "clear", "wipe", "toss", "rid",
        "throw", "lose", "unsave", "dump", "kill", "nuke", "retire", "gone", "unlearn"
    ]
    private static let editVerbs: Set<String> = ["change", "edit", "update", "modify", "fix", "adjust", "tweak"]
    private static let automaticWords: Set<String> = ["automatic", "automatically", "auto", "autorun"]
    private static let showWords: Set<String> = [
        "list", "show", "what", "whats", "which", "see", "hear", "view", "read", "tell", "display", "many", "any", "have", "got", "whatre"
    ]
    private static let negations: Set<String> = [
        "dont", "not", "never", "no", "stop", "cancel", "without", "except", "nor", "quit", "cant", "shouldnt", "wont", "avoid", "skip",
        "neither", "didnt", "isnt", "wasnt", "abort"
    ]
    /// A command that has one of these next to a skill's name asks for something other than running it.
    static let wordsAgainstRunning: Set<String> = negations.union(deleteVerbs).union(editVerbs).union([
        "don't", "can't", "shouldn't", "won't", "didn't", "rename", "how", "what", "what's", "whats", "why", "when", "if", "unless", "until",
        "about", "tell", "send", "write", "type", "search", "email", "add", "schedule", "remind", "after", "before", "instead", "rename"
    ])
    private static let questionStarts: Set<String> = [
        "did", "is", "was", "are", "were", "has", "have", "does", "do", "why", "when", "where", "who", "how", "should"
    ]
    /// "Skill" in front of one of these describes something else ("a skill matrix", "the skills folder").
    private static let compoundNouns: Set<String> = [
        "matrix", "list", "lists", "set", "sets", "tree", "gap", "gaps", "level", "levels", "test", "tests", "sheet", "map", "chart",
        "inventory", "assessment", "section", "page", "folder", "file", "files", "document", "doc", "report", "template", "tab", "builder",
        "development", "training", "plan", "based", "check", "category", "categories", "table", "graph", "course", "courses", "session",
        "workshop", "summary", "share", "shares", "area", "areas", "requirement", "requirements", "badge", "badges", "score", "app",
        "website", "site", "issue", "issues", "gap", "point", "points", "video", "spreadsheet", "slide", "deck", "post", "column", "row", "filter", "needed", "required"
    ]
    private static let courtesy: Set<String> = ["please", "thanks", "ok", "okay", "cheers"]
    private static let determiners: Set<String> = ["the", "my", "a", "an", "our", "that", "this", "your", "new"]

    /// What may stand around a skill's name when it is run.
    private static let runFill: Set<String> = [
        "the", "my", "our", "a", "an", "this", "that", "please", "for", "me", "us", "now", "again", "up", "off", "with", "through", "ahead",
        "and", "then", "just", "called", "named", "saved", "skill", "skills", "one", "more", "time", "once", "quickly", "right", "away",
        "it", "ok", "okay", "thanks", "to", "go", "benson", "real", "quick", "will", "you", "from", "can", "could", "would", "want", "i",
        "get", "going", "give", "started", "today", "thing", "routine", "its", "lets", "we", "is", "like", "let", "of", "mine", "day"
    ]
    private static let changeFill: Set<String> = [
        "the", "my", "our", "a", "an", "this", "that", "please", "for", "me", "now", "of", "out", "away", "get", "from", "called", "named",
        "saved", "skill", "skills", "one", "it", "up", "ok", "okay", "thanks", "benson", "completely", "entirely", "just", "all", "every",
        "list", "last", "old", "i", "you", "can", "to", "want", "anymore", "need", "more", "any", "too", "altogether", "permanently", "we",
        "take", "pull", "cut", "off", "and", "go", "ahead", "forever", "good", "about", "thing"
    ]
    private static let showFill: Set<String> = [
        "me", "my", "the", "all", "every", "are", "is", "do", "does", "i", "we", "you", "have", "got", "saved", "of", "a", "an", "can", "there",
        "your", "so", "far", "now", "available", "name", "names", "up", "out", "please", "for", "skill", "skills", "in", "to", "run", "use",
        "say", "call", "ask", "how", "current", "currently", "made", "ive", "just", "give", "list", "right", "and", "it", "that", "us", "been",
        "about", "ones", "know", "existing", "again", "remind", "go", "through", "over", "exactly", "today", "could", "would", "taught", "teach",
        "stored", "created", "yet", "if", "put", "called", "everything", "under", "on", "screen", "any", "were", "youve", "learned", "learnt", "picked", "and", "they", "them", "these", "those", "open", "hear", "let", "check", "with", "already", "here", "at", "look", "take", "pull", "bring"
    ]
    private static let describeFill: Set<String> = [
        "what", "whats", "how", "show", "explain", "describe", "tell", "view", "see", "read", "steps", "step", "inside", "in", "does", "do",
        "is", "are", "the", "my", "of", "me", "out", "skill", "skills", "called", "named", "contain", "work", "works", "about", "for", "a",
        "exactly", "actually", "again", "it", "list", "to", "please", "thats", "that", "this", "our", "saved", "just", "go", "over", "through",
        "happens", "when", "if", "i", "run", "say", "look", "at", "walk", "break", "down", "remind", "again", "made", "up", "stored", "whole", "all",
        "will", "would", "you", "and", "consist", "going", "can", "use", "start", "cant", "remember", "forgot", "forget", "know", "dont", "not", "sure", "wonder", "wondering"
    ]
    private static let helpFill: Set<String> = [
        "how", "what", "whats", "is", "are", "a", "an", "do", "does", "can", "could", "would", "i", "you", "we", "to", "make", "create", "save",
        "use", "run", "skill", "skills", "work", "works", "the", "my", "own", "explain", "tell", "me", "about", "help", "with", "possible", "it",
        "in", "benson", "new", "this", "that", "these", "as", "delete", "rename", "remove", "set", "up", "build", "and", "for", "please", "your",
        "teach", "way", "best", "should", "edit", "change", "something", "things", "exactly", "one", "get", "started", "mean", "of", "find", "where"
    ]

    // MARK: - Tokens

    struct Token: Equatable {
        let word: String
        let range: Range<String.Index>
        /// Punctuation that reads as a pause came right before it.
        let afterPause: Bool
        /// A sentence ended right before it.
        var afterStop = false
    }

    static func tokens(of text: String) -> [Token] {
        var out: [Token] = []
        var start: String.Index? = nil
        var paused = false
        var stopped = false
        func isWordCharacter(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "'" || c == "\u{2019}" }
        func flush(_ end: String.Index) {
            guard let from = start else { return }
            let word = text[from..<end].lowercased().filter { $0 != "'" && $0 != "\u{2019}" }
            if !word.isEmpty { out.append(Token(word: word, range: from..<end, afterPause: paused, afterStop: stopped && !out.isEmpty)) }
            start = nil
            paused = false
            stopped = false
        }
        for i in text.indices {
            if isWordCharacter(text[i]) {
                if start == nil { start = i }
            } else {
                flush(i)
                let next = text.index(after: i)
                let ends = next == text.endIndex || text[next].isWhitespace
                // The dot in "standup.py" is no pause.
                if ",:;\u{2014}\u{2013}\"\u{201C}".contains(text[i]) || (".!?".contains(text[i]) && ends) { paused = true }
                if ".!?".contains(text[i]), ends { stopped = true }
            }
        }
        flush(text.endIndex)
        return out
    }

    private static let fillers: Set<String> = ["um", "umm", "uh", "uhh", "er", "erm", "hmm", "hm"]

    /// Without the sounds people make while they think ("make, um, like a skill").
    private static func withoutFillers(_ all: [Token]) -> [Token] {
        var out: [Token] = []
        var stopped = false
        for (i, token) in all.enumerated() {
            let isLike = token.word == "like" && i > 0 && i + 1 < all.count && !["id", "would", "i", "you", "look", "looks", "feel", "sounds", "something"].contains(all[i - 1].word) && ["a", "an", "the", "my"].contains(all[i + 1].word)
            if fillers.contains(token.word) || isLike {
                stopped = stopped || token.afterStop
                continue
            }
            var kept = token
            // "Um. Save that": the sentence still starts here.
            kept.afterStop = token.afterStop || (stopped && !out.isEmpty)
            stopped = false
            out.append(kept)
        }
        return out.isEmpty ? all : out
    }

    /// "Would you mind turning that into …": the verb, whatever its form.
    private static func plainVerb(_ word: String) -> String {
        guard word.count > 4, word.hasSuffix("ing") else { return word }
        let stem = String(word.dropLast(3))
        let verbs = makeVerbs.union(weakMakeVerbs).union(runVerbs).union(deleteVerbs).union(editVerbs).union(["rename", "show", "list", "tell"])
        for candidate in [stem, stem + "e", String(stem.dropLast())] where verbs.contains(candidate) { return candidate }
        return word
    }

    /// Words that start a comment, not a name.
    private static let statementStarts: Set<String> = [
        "i", "im", "ill", "ive", "id", "that", "thats", "this", "it", "its", "we", "weve", "you", "youre", "youve", "because", "so", "thanks",
        "great", "perfect", "nice", "good", "awesome", "love", "cool", "thank", "no", "yes"
    ]
    /// A clause that starts with one of these is a command of its own, never just a remark.
    private static let commandVerbs: Set<String> = [
        "open", "close", "quit", "go", "click", "press", "tap", "type", "write", "dictate", "send", "email", "mail", "text", "message", "reply",
        "post", "search", "google", "find", "look", "play", "pause", "stop", "scroll", "copy", "paste", "cut", "move", "drag", "drop", "delete",
        "remove", "rename", "create", "make", "add", "save", "download", "upload", "install", "schedule", "remind", "set", "turn", "switch", "show",
        "read", "summarize", "summarise", "translate", "call", "book", "buy", "order", "print", "export", "import", "share", "tell", "ask", "say",
        "note", "start", "launch", "run", "take", "put", "insert", "replace", "fix", "edit", "change", "update", "draw", "select", "check",
        "uncheck", "submit", "fill", "enter", "use", "do", "give", "list", "log", "sign", "compare", "calculate", "convert", "draft", "define"
    ]
    /// "He said save that as a skill" and "type run standup" only quote a request.
    private static let quoting: Set<String> = [
        "said", "says", "saying", "say", "told", "tells", "type", "typed", "write", "wrote", "writes", "dictate", "quote", "text", "message",
        "email", "reply", "titled", "sentence", "phrase", "word", "words"
    ]

    /// Whether a clause only comments, so leaving it out loses nothing the user asked for.
    private static func isRemark(_ clause: ArraySlice<Token>, wakeWord: String) -> Bool {
        let t = trimmed(Array(clause), wakeWord: wakeWord)
        guard let first = t.first?.word else { return true }
        if t.count <= 3, t.allSatisfy({ ["tell", "show", "remind", "do", "me", "it", "that", "us", "again"].contains($0.word) }) { return true }
        return !commandVerbs.contains(first) && !clause.contains { quoting.contains($0.word) }
    }

    private static let leads: [[String]] = [
        "could you please", "can you please", "would you please", "will you please", "could you", "can you", "would you", "will you",
        "i would like you to", "i would like to", "i would like", "id like you to", "id like to", "id like", "i want you to", "i want to",
        "i want", "i need you to", "i need to", "i need", "we should", "you should", "you can", "i think we should", "lets", "let us",
        "go ahead and", "go ahead", "hey", "hi", "ok", "okay", "so", "um", "uh", "er", "well", "now", "then", "and", "also", "alright", "right",
        "great", "perfect", "cool", "nice", "good", "awesome", "yes", "yeah", "yep", "please", "just", "actually", "kindly", "maybe",
        "can we", "could we", "shall we", "can i", "could i", "may i", "would you mind", "do you mind", "how about", "what about", "why dont you",
        "why dont we", "is it possible to", "is it possible for you to", "would it be possible to", "would it be possible for you to", "do you think you could",
        "do you think you can", "any chance you could", "any chance you can", "is there a way to", "id love", "i would love", "i could use",
        "when youre done with that", "when youre done", "once youre done", "when thats done", "do me a favor and", "do me a favour and", "do me a favor", "do me a favour", "if you could", "if you can", "if you would", "if youd", "i mean", "wait",
        "you know what", "before i forget", "lets see", "from today", "from now on", "as of now", "as of today", "going forward", "id prefer if",
        "id prefer it if", "id like it if", "i would prefer if", "id prefer", "yo", "alrighty", "sweet",
        "i wanna", "id rather", "i would rather", "i would love to", "id love to", "im going to", "im gonna", "id want", "please can you", "please could you",
        "oh", "good job", "well done", "thats it", "time to", "its time to", "its time for", "time for", "i said", "try to", "next"
    ].map { $0.split(separator: " ").map(String.init) }.sorted { $0.count > $1.count }

    private static let tails: [[String]] = [
        "when youre ready", "when you are ready", "when you get a chance", "when you can", "whenever youre ready", "right about now", "about now",
        "shall we", "if you would", "if you dont mind", "if thats ok", "if thats okay", "first", "yeah", "today", "this morning", "real fast", "as well", "too",
        "please", "thanks", "thank you", "for me", "right now", "now", "ok", "okay", "will you", "would you", "can you", "could you",
        "if you can", "if you could", "if possible", "from now on", "going forward", "from here on", "moving forward", "real quick", "quickly", "then", "right away", "if you dont mind", "cheers", "one more time"
    ].map { $0.split(separator: " ").map(String.init) }.sorted { $0.count > $1.count }

    private static func hasPrefix(_ t: ArraySlice<Token>, _ words: [String]) -> Bool {
        t.count >= words.count && zip(t, words).allSatisfy { $0.word == $1 }
    }

    private static func trimmed(_ all: [Token], wakeWord: String) -> ArraySlice<Token> {
        let wake = tokens(of: wakeWord).map(\.word)
        var t = all[...]
        var changed = true
        while changed, !t.isEmpty {
            changed = false
            if !wake.isEmpty, t.count > wake.count, hasPrefix(t, wake) { t = t.dropFirst(wake.count); changed = true; continue }
            if let lead = leads.first(where: { t.count > $0.count && hasPrefix(t, $0) }) { t = t.dropFirst(lead.count); changed = true; continue }
            // "Morning, Benson": only a greeting when a pause follows, since it may start a skill's name.
            if t.count > 1, ["morning", "afternoon", "evening", "first"].contains(t.first!.word), t[t.startIndex + 1].afterPause { t = t.dropFirst(); changed = true }
        }
        changed = true
        while changed, !t.isEmpty {
            changed = false
            if !wake.isEmpty, t.count > wake.count, hasPrefix(t.suffix(wake.count), wake) { t = t.dropLast(wake.count); changed = true; continue }
            if let tail = tails.first(where: { t.count > $0.count && hasPrefix(t.suffix($0.count), $0) }) { t = t.dropLast(tail.count); changed = true }
        }
        if let first = t.first, case let verb = plainVerb(first.word), verb != first.word {
            var plain = Array(t)
            plain[0] = Token(word: verb, range: first.range, afterPause: first.afterPause)
            return plain[...]
        }
        return t
    }

    // MARK: - Names

    /// The saved skill that was said, allowing for small mishearings ("morning set up", "mourning setup").
    /// Nil when none is close, or when two are equally close.
    public static func savedName(matching spoken: String, in names: [String]) -> String? {
        var words = tokens(of: spoken).map(\.word)
        while let first = words.first, determiners.contains(first), words.count > 1 { words.removeFirst() }
        guard let best = bestName(words, names: names) else { return nil }
        return best.name
    }

    struct NameMatch: Equatable {
        let name: String
        /// Same letters, however they were split into words.
        let exact: Bool
        let distance: Int
    }

    private static func canonical(_ words: [String]) -> [String] {
        words.map { word in
            guard let n = numbers[word], word != "couple", word != "few" else { return word }
            return String(n)
        }
    }

    private static func compare(_ spoken: [String], _ name: String) -> NameMatch? {
        let said = canonical(spoken)
        let want = canonical(tokens(of: name).map(\.word))
        let a = said.joined(), b = want.joined()
        guard !a.isEmpty, !b.isEmpty else { return nil }
        // "Standup's name" is still about "standup".
        if a == b || a == b + "s" { return NameMatch(name: name, exact: true, distance: a == b ? 0 : 1) }
        let distance = WakeAndSTTManager.damerauLevenshtein(a, b)
        let allowed = b.count < 5 ? 0 : (b.count < 9 ? 1 : (b.count < 15 ? 2 : 3))
        if distance <= allowed { return NameMatch(name: name, exact: false, distance: distance) }
        // Sounds the same word by word ("mourning" for "morning", "there" for "their").
        if said.count == want.count, b.count >= 5, distance * 10 <= b.count * 4,
           zip(said, want).allSatisfy({ $0 == $1 || (WakeAndSTTManager.phoneticCode($0) == WakeAndSTTManager.phoneticCode($1) && $0.first?.isNumber != true) }) {
            return NameMatch(name: name, exact: false, distance: distance)
        }
        return nil
    }

    private static func bestName(_ words: [String], names: [String]) -> NameMatch? {
        let hits = names.compactMap { compare(words, $0) }.sorted { ($0.exact ? 0 : 1, $0.distance) < ($1.exact ? 0 : 1, $1.distance) }
        guard let best = hits.first else { return nil }
        if hits.count > 1, hits[1].exact == best.exact, hits[1].distance == best.distance { return nil }
        return best
    }

    /// Where in a sentence a saved skill is named.
    private static func findName(in t: ArraySlice<Token>, names: [String]) -> (match: NameMatch, range: Range<Int>)? {
        var best: (match: NameMatch, range: Range<Int>)? = nil
        var tied = false
        for name in names {
            let n = tokens(of: name).count
            guard n > 0 else { continue }
            for length in max(1, n - 1)...(n + 2) where length <= t.count {
                for start in t.startIndex...(t.endIndex - length) {
                    let window = t[start..<(start + length)]
                    // The word "skill" belongs to the sentence unless the name itself has it.
                    if window.contains(where: { isSkillWord($0.word) }), !tokens(of: name).contains(where: { isSkillWord($0.word) }) { continue }
                    guard let hit = compare(window.map(\.word), name) else { continue }
                    let better: Bool
                    if let b = best {
                        let l = (hit.exact ? 0 : 1, hit.distance, -(length)), r = (b.match.exact ? 0 : 1, b.match.distance, -b.range.count)
                        better = l < r
                        if l == r, hit.name != b.match.name { tied = true }
                    } else { better = true }
                    if better { best = (hit, start..<(start + length)); tied = false }
                }
            }
        }
        return tied ? nil : best
    }

    // MARK: - The word "skill"

    static func isSkillWord(_ word: String) -> Bool { word == "skill" || word == "skills" }

    static func saysSkill(_ raw: String) -> Bool {
        raw.lowercased().split { !$0.isLetter }.contains { isSkillWord(String($0)) }
    }

    /// Where the word "skill" is. "Save this as a scale called budget" counts too: only a word that sounds like
    /// "skill", in a sentence where nothing else would fit.
    private static func skillPosition(_ t: ArraySlice<Token>) -> Int? {
        if let i = t.firstIndex(where: { isSkillWord($0.word) }) { return i }
        for i in t.indices where i > t.startIndex && i + 1 < t.endIndex {
            guard ["a", "an", "my", "new", "the"].contains(t[i - 1].word), ["called", "named"].contains(t[i + 1].word) else { continue }
            let word = t[i].word
            guard word.count <= 7, WakeAndSTTManager.phoneticCode(word) == WakeAndSTTManager.phoneticCode("skill")
                || WakeAndSTTManager.damerauLevenshtein(word, "skill") <= 1 else { continue }
            let before = t[t.startIndex..<i].map(\.word)
            if before.contains("as") || before.contains("into") || before.first.map(makeVerbs.contains) == true { return i }
        }
        return nil
    }

    // MARK: - Reading a request

    /// What the user asks for, or nil when it is an ordinary command. `names` are the saved skills.
    public static func parse(_ raw: String, names: [String], wakeWord: String = "benson") -> SkillIntent? {
        guard raw.count <= 300, let intent = read(raw, names: names, wakeWord: wakeWord) else { return nil }
        switch intent {
        case .list, .describe, .help: return intent
        default: return WakeAndSTTManager.looksLikeThirdPersonOrHypothetical(raw) ? nil : intent
        }
    }

    private static func read(_ raw: String, names: [String], wakeWord: String) -> SkillIntent? {
        let all = withoutFillers(tokens(of: raw))
        guard !all.isEmpty, all.count <= 60 else { return nil }
        var sentences: [[Token]] = [[]]
        for (i, token) in all.enumerated() {
            // "Save that. As a skill, I mean." is one request with a pause in it.
            let goesOn = ["as", "into"].contains(token.word) && all[(i + 1)...].prefix(3).contains { isSkillWord($0.word) }
            if token.afterStop, !goesOn { sentences.append([]) }
            sentences[sentences.count - 1].append(token)
        }
        sentences.removeAll(where: \.isEmpty)
        guard sentences.count > 1 else { return readSentence(raw, all, names: names, wakeWord: wakeWord) }
        return readSeveral(raw, sentences, names: names, wakeWord: wakeWord)
    }

    /// One sentence: the request itself, or the request with a remark before or after it.
    private static func readSentence(_ raw: String, _ all: [Token], names: [String], wakeWord: String) -> SkillIntent? {
        let t = trimmed(all, wakeWord: wakeWord)
        guard !t.isEmpty else { return nil }
        if let intent = parse(raw, all, t, names: names) { return intent }
        // "That was great, keep it as a skill", "Anna needs her bill, so run the invoice Anna skill".
        for cut in t.indices.dropFirst() where t[cut].afterPause || ["so", "and", "if"].contains(t[cut].word) {
            guard t.endIndex - cut >= 2, isRemark(t[..<cut], wakeWord: wakeWord)
                    || (t[cut].word == "so" && !commandVerbs.contains(t[t.startIndex].word)) else { continue }
            let rest = trimmed(Array(t[cut...]), wakeWord: wakeWord)
            guard let first = rest.first?.word, let intent = parse(raw, Array(rest), rest, names: names) else { continue }
            // Without the word "skill" it has to be a plain request: a verb and the exact name.
            if !t.contains(where: { isSkillWord($0.word) }) {
                let isChange: Bool
                switch intent {
                case .rename, .automatic: isChange = true
                default: isChange = false
                }
                guard let found = findName(in: rest, names: names), found.match.exact, isChange || runVerbs.subtracting(vagueRunVerbs).contains(first) || ["what", "how"].contains(first) else { continue }
            }
            return intent
        }
        // "Drop the weekly report skill, I never use it".
        for cut in t.indices.dropFirst(2) where (t[cut].afterPause || ["because", "cause", "since", "so"].contains(t[cut].word)) && isRemark(t[cut...], wakeWord: wakeWord) {
            let start = trimmed(Array(t[..<cut]), wakeWord: wakeWord)
            guard let intent = parse(raw, Array(start), start, names: names) else { continue }
            switch intent {
            case .delete, .automatic, .run, .list, .describe: return intent
            // "New skill please, save this one."
            case .save(nil, _) where t[cut...].allSatisfy({ makeVerbs.contains($0.word) || closed($0.word) }): return intent
            default: continue
            }
        }
        // "Morning setup, run it".
        var clauses: [[Token]] = [[]]
        for token in t {
            if token.afterPause, !clauses[clauses.count - 1].isEmpty { clauses.append([]) }
            clauses[clauses.count - 1].append(token)
        }
        return clauses.count > 1 ? readAcross(raw, clauses, clauses.map { _ in nil }, names: names, wakeWord: wakeWord) : nil
    }

    /// Several sentences: one holds the request, another may hold the name or only comment.
    private static func readSeveral(_ raw: String, _ sentences: [[Token]], names: [String], wakeWord: String) -> SkillIntent? {
        let intents = sentences.map { readSentence(raw, $0, names: names, wakeWord: wakeWord) }
        let hasSkillWord = sentences.contains { $0.contains { isSkillWord($0.word) } }

        if let i = intents.lastIndex(where: { if case .save? = $0 { return true } else { return false } }), case .save(var name, let scope)? = intents[i] {
            guard sentences.indices.allSatisfy({ $0 == i || !sentences[$0].contains { quoting.subtracting(["say"]).contains($0.word) } }) else { return nil }
            if name == nil {
                for k in Array((i + 1)..<sentences.count) + Array((0..<i).reversed()) where name == nil {
                    name = nameGiven(raw, trimmed(sentences[k], wakeWord: wakeWord), rightAfter: k == i + 1)
                }
            }
            return .save(name: name, scope: scope)
        }
        if let i = intents.firstIndex(where: { if case .rename(_, to: nil)? = $0 { return true } else { return false } }), case .rename(let old, _)? = intents[i],
           let new = sentences.indices.filter({ $0 != i }).lazy.compactMap({ nameGiven(raw, trimmed(sentences[$0], wakeWord: wakeWord), rightAfter: $0 == i + 1) }).first {
            return .rename(old, to: new)
        }
        if let intent = readAcross(raw, sentences, intents, names: names, wakeWord: wakeWord) { return intent }
        // "Focus mode came on by itself again. Turn off automatic for that skill."
        if let named = sentences.lazy.compactMap({ findName(in: $0[...], names: names) }).first?.match.name, hasSkillWord {
            for intent in intents {
                switch intent {
                case .automatic(nil, let enabled)?: return .automatic(named, enabled: enabled)
                case .delete(nil, _)?: return .delete(named, sure: false)
                case .rename(nil, let new)?: return .rename(named, to: new)
                default: continue
                }
            }
        }
        guard let i = intents.firstIndex(where: { $0 != nil }), let intent = intents[i],
              sentences.indices.allSatisfy({ $0 == i || isRemark(sentences[$0][...], wakeWord: wakeWord) || intents[$0] == intent }) else {
            // "Skills. What have I got?"
            let whole = trimmed(Array(sentences.joined()), wakeWord: wakeWord)
            return hasSkillWord ? list(whole, findName(in: whole, names: names)) : nil
        }
        if case .run(let name) = intent, !hasSkillWord, sentences[i].count > tokens(of: name).count + 4 { return nil }
        return intent
    }

    /// The name in one clause, what to do with it in another: "I never use the budget skill. Just wipe it."
    private static func readAcross(_ raw: String, _ clauses: [[Token]], _ intents: [SkillIntent?], names: [String], wakeWord: String) -> SkillIntent? {
        let hasSkillWord = clauses.contains { $0.contains { isSkillWord($0.word) } }
        for (k, clause) in clauses.enumerated() {
            if let intent = intents[k] { guard case .run = intent else { continue } }
            guard let found = findName(in: clause[...], names: names), found.match.exact || hasSkillWord,
                  hasSkillWord || clause.count - found.range.count <= 2 else { continue }
            for (j, other) in clauses.enumerated() where j != k {
                let t = trimmed(other, wakeWord: wakeWord)
                guard findName(in: t, names: names) == nil,
                      let intent = readPronoun(raw, t, about: found.match.name, complaint: clause.map(\.word), hasSkillWord: hasSkillWord),
                      clauses.indices.allSatisfy({ $0 == j || $0 == k || isRemark(clauses[$0][...], wakeWord: wakeWord) }) else { continue }
                return intent
            }
        }
        return nil
    }

    /// "Run it", "just wipe it", "stop it running automatically", "make it money check": the skill was named before.
    private static func readPronoun(_ raw: String, _ t: ArraySlice<Token>, about name: String, complaint: [String], hasSkillWord: Bool) -> SkillIntent? {
        guard let first = t.first?.word else { return nil }
        if complaint.contains("name"), hasSkillWord, ["make", "call", "name", "rename", "change"].contains(first),
           t.count > 2, ["it", "that", "this"].contains(t[t.startIndex + 1].word) {
            var i = t.startIndex + 2
            while i + 1 < t.endIndex, ["to", "as", "into"].contains(t[i].word) { i += 1 }
            return cleanName(raw, t, i..<t.endIndex).map { .rename(name, to: $0) }
        }
        // Without the word "skill" only "run it" is clear: "weekly report. Open it" is about a file.
        guard hasSkillWord || runVerbs.subtracting(vagueRunVerbs).contains(first) else { return nil }
        guard let it = t.indices.first(where: { ["it", "that", "this"].contains(t[$0].word) || (isSkillWord(t[$0].word) && $0 > t.startIndex) }) else { return nil }
        var from = it
        if isSkillWord(t[it].word), determiners.contains(t[it - 1].word) { from = it - 1 }
        let said = t[..<from].map(\.word) + ["the"] + tokens(of: name).map(\.word) + ["skill"] + t[(it + 1)...].map(\.word)
        switch parse(said.joined(separator: " "), names: [name]) {
        case .run? where hasSkillWord || said.count <= tokens(of: name).count + 6: return .run(name)
        case .delete(_, let sure)? where hasSkillWord: return .delete(name, sure: sure)
        case .automatic(_, let enabled)?: return .automatic(name, enabled: enabled)
        case .describe?: return .describe(name)
        default: return nil
        }
    }

    /// The name given in a sentence of its own: "Call it X", "X would be a good name", "Let's say X", "X, that's the name", "X".
    private static func nameGiven(_ raw: String, _ t: ArraySlice<Token>, rightAfter: Bool) -> String? {
        func named(_ range: Range<Int>) -> String? {
            var range = range
            while range.count > 1, ["the", "name", "just", "maybe", "something", "like", "it", "with"].contains(t[range.lowerBound].word) { range = (range.lowerBound + 1)..<range.upperBound }
            guard !range.isEmpty, range.count <= 8, t[range].contains(where: { !closed($0.word) && !["no", "name", "yet", "call", "idea", "sure"].contains($0.word) }) else { return nil }
            return cleanName(raw, t, range)
        }
        guard !t.isEmpty else { return nil }
        if let c = cue(in: t, from: t.startIndex), t[..<c.lowerBound].allSatisfy({ closed($0.word) || cueLeads.contains($0.word) }), c.upperBound < t.endIndex {
            return named(c.upperBound..<t.endIndex)
        }
        let naming: Set<String> = ["name", "call", "called", "title", "named"]
        if let link = t.indices.dropFirst().first(where: { ["is", "would", "thats", "that", "sounds", "could", "should", "will", "might", "as"].contains(t[$0].word) }),
           t[link...].contains(where: { naming.contains($0.word) }), !t[..<link].contains(where: { naming.contains($0.word) }) {
            return named(t.startIndex..<link)
        }
        for lead in [["lets", "say"], ["say"], ["lets", "go", "with"], ["go", "with"], ["going", "with"], ["how", "about"], ["what", "about"], ["maybe"], ["something", "like"], ["its"]]
        where t.count > lead.count && hasPrefix(t, lead) {
            return named((t.startIndex + lead.count)..<t.endIndex)
        }
        guard rightAfter, t.count <= 5, let first = t.first?.word, !commandVerbs.contains(first), !statementStarts.contains(first),
              !questionStarts.contains(first), !["what", "which", "can", "could", "would", "will"].contains(first) else { return nil }
        return named(t.startIndex..<t.endIndex)
    }

    private static func parse(_ raw: String, _ all: [Token], _ t: ArraySlice<Token>, names: [String]) -> SkillIntent? {
        if let s = skillPosition(t) {
            if let intent = help(all[...], t) { return intent }
            let found = findName(in: t, names: names)
            if cue(in: t, from: s + 1) == nil, let intent = automatic(t, found, hasSkillWord: true) { return intent }
            if let intent = renamePassively(raw, t, found, skill: s) ?? renameAfterwards(raw, t, found, skill: s) { return intent }
            // A request to make one comes first: its name may look like anything.
            let asksToRun = found?.match.exact == true && t.contains { ["run", "start", "launch", "use", "trigger", "execute"].contains($0.word) }
                && !t.contains { makeVerbs.contains($0.word) }
            if !asksToRun, let intent = save(raw, t, s, names: names) { return intent }
            return automatic(t, found, hasSkillWord: true)
                ?? rename(raw, t, found, skill: s, names: names)
                ?? delete(t, found, skill: s)
                ?? edit(t, found)
                ?? list(t, found)
                ?? describe(t, found)
                ?? run(t, found, hasSkillWord: true)
                ?? which(t, found)
                ?? unknown(raw, t, found, skill: s, names: names)
        }
        // Without the word "skill", only a saved skill's own name can make it a request about skills.
        guard let found = findName(in: t, names: names) else { return nil }
        return automatic(t, found, hasSkillWord: false)
            ?? renamePassively(raw, t, found, skill: nil)
            ?? renameAfterwards(raw, t, found, skill: nil)
            ?? rename(raw, t, found, skill: nil, names: names)
            ?? delete(t, found, skill: nil)
            ?? describe(t, found)
            ?? run(t, found, hasSkillWord: false)
    }

    private typealias Found = (match: NameMatch, range: Range<Int>)

    private static func rest(_ t: ArraySlice<Token>, without found: Found?) -> [String] {
        t.indices.filter { !(found?.range.contains($0) ?? false) }.map { t[$0].word }
    }

    private static func help(_ all: ArraySlice<Token>, _ t: ArraySlice<Token>) -> SkillIntent? {
        let words = t.map(\.word)
        let first = words[0]
        let asks = first == "how" || first == "explain" || first == "help" || (first == "teach" && words.contains("how")) || first == "where"
            || (first == "is" && words.contains("possible"))
            || (["what", "whats"].contains(first) && words.dropFirst().first.map { ["is", "are", "a", "do", "does", "can"].contains($0) } == true
                && !words.contains("have") && !words.contains("my"))
            || (first == "tell" && words.contains("about"))
            || (["is", "would"].contains(all.first?.word) && all.contains(where: { ["possible", "way"].contains($0.word) })
                && !words.contains("called") && !words.contains("named") && !words.contains(where: ["this", "that", "it", "these", "those"].contains))
            || (all.first?.word == "can" && all.dropFirst().first?.word == "i" && !words.contains("called") && !words.contains("named"))
        guard asks, words.allSatisfy(helpFill.contains) else { return nil }
        // "What skills can I use" asks for the list.
        if ["what", "whats"].contains(first), words.dropFirst().first.map(isSkillWord) == true { return nil }
        return .help
    }

    // MARK: Making one

    private static let cueLeads: Set<String> = ["and", "lets", "let", "us", "you", "can", "we", "should", "ill", "please", "just", "then", "give", "it", "well", "for", "with", "by", "under", "using", "the", "a", "going", "to", "im", "id", "like", "want"]

    /// Where the words are that announce a name: "called", "and let's call it", "the name should be", "under the name".
    private static func cue(in t: ArraySlice<Token>, from: Int) -> Range<Int>? {
        guard from < t.endIndex else { return nil }
        for i in max(from, t.startIndex)..<t.endIndex {
            guard var end = cueEnd(t, i) else { continue }
            // The words that lead up to it belong to it, back to the last thing that does not.
            var start = i
            while start > from, cueLeads.contains(t[start - 1].word), !(t[start - 1].word == "it" && start - 2 >= from && t[start - 2].word != "give") { start -= 1 }
            while end + 1 < t.endIndex, ["like", "just", "maybe", "something"].contains(t[end].word) { end += 1 }
            return start..<end
        }
        return nil
    }

    private static func cueEnd(_ t: ArraySlice<Token>, _ i: Int) -> Int? {
        func word(_ k: Int) -> String? { k < t.endIndex ? t[k].word : nil }
        switch t[i].word {
        case "called", "named", "titled", "labelled", "labeled", "entitled": return i + 1
        case "known": return word(i + 1) == "as" ? i + 2 : nil
        case "call", "name", "title", "label":
            if let next = word(i + 1), ["it", "this", "that", "them"].contains(next) {
                return ["this", "that"].contains(next) && ["one", "thing"].contains(word(i + 2)) && i + 3 < t.endIndex ? i + 3 : i + 2
            }
            if word(i + 1) == "the", let next = word(i + 2), isSkillWord(next) || next == "thing" { return i + 3 }
            guard t[i].word == "name" || t[i].word == "title" else { return nil }
            var k = i + 1
            while let next = word(k), ["is", "should", "will", "would", "can", "could", "might", "be", "being", "of", "as", "to", "it", "just", "put", "use"].contains(next) { k += 1 }
            // "… as a skill, name budget"
            let announced = i > t.startIndex && ["the", "a", "with", "by"].contains(t[i - 1].word)
            return k > i + 1 || t[i].afterPause || announced || (k < t.endIndex && t[k].afterPause) ? k : nil
        default: return nil
        }
    }

    private static func save(_ raw: String, _ t: ArraySlice<Token>, _ s: Int, names: [String]) -> SkillIntent? {
        let first = t.first!.word
        let asksFor = first == "have" && t.dropFirst().first.map { objectWords.contains($0.word) || $0.word == "a" } == true
        if questionStarts.contains(first), !asksFor { return nil }

        // Split into what comes before "skill", the name, and what comes after.
        var nameRange: Range<Int>? = nil
        var before = t[t.startIndex..<s]
        var after = t[(s + 1)...]
        var described = false
        var cueWasUsed = false

        if hasPrefix(t, ["call"]) || hasPrefix(t, ["name"]), s == t.startIndex + 2, objectWords.contains(t[t.startIndex + 1].word), !after.isEmpty {
            // "Call this skill budget".
            nameRange = after.startIndex..<after.endIndex
            after = after.suffix(0)
            cueWasUsed = true
        } else if let c = cue(in: t, from: s + 1) {
            let between = t[(s + 1)..<c.lowerBound]
            if let next = between.first {
                guard !compoundNouns.contains(next.word) else { return nil }
                // "a skill for my mornings called …", "a skill and call it …", "a skill from that called …"
                described = !between.allSatisfy { closed($0.word) }
                if described, !["for", "that", "which", "to", "so", "about", "of", "with", "from", "out"].contains(next.word) { return nil }
            }
            nameRange = c.upperBound..<t.endIndex
            after = between
            cueWasUsed = true
        } else if after.count >= 2, let next = after.first?.word, next == "as" || next == "under" {
            // "Save this skill as budget", "add that to my skills as budget".
            nameRange = (after.startIndex + 1)..<after.endIndex
            after = after.suffix(0)
            cueWasUsed = true
        } else if let c = cue(in: t[..<s], from: t.startIndex) {
            // "Call it budget and save it as a skill": the name ends where the next verb starts.
            var end = c.upperBound
            while end < s, !(t[end].word == "and" || t[end].word == "as" || makeVerbs.contains(t[end].word)) || end == c.upperBound { end += 1 }
            nameRange = c.upperBound..<min(end, s)
            let linking = t[min(end, s)..<s]
            guard linking.allSatisfy({ closed($0.word) || makeVerbs.contains($0.word) || weakMakeVerbs.contains($0.word) }) else { return nil }
            before = t[t.startIndex..<c.lowerBound]
            if before.isEmpty { before = linking }
            cueWasUsed = true
        }

        let plural = t[s].word == "skills"
        if plural {
            // "Add this to my skills", never "save this as skills".
            var lead = before.map(\.word)[...]
            if let last = lead.last, ["my", "your", "the", "our"].contains(last) { lead = lead.dropLast() } else if lead.last != "under" { return nil }
            guard after.isEmpty, let link = lead.last, ["to", "in", "into", "with", "among", "under", "of"].contains(link) else { return nil }
        }

        var beforeWords = before.map(\.word)
        let pointsAtWork = beforeWords.contains(where: objectWords.contains) || pointsAtPast(beforeWords)

        // No cue: the name may stand next to "skill".
        if nameRange == nil {
            if let next = after.first {
                if compoundNouns.contains(next.word) { return nil }
                let article = before.last.map { ["a", "an", "my", "new", "another"].contains($0.word) } ?? false
                let scopeWords = after.map(\.word)
                if scopeWords.allSatisfy(closed) && (pointsAtPast(scopeWords) || scopeWords.contains(where: objectWords.contains) || scopeWords.count <= 2) {
                    // "a skill from what we just did"
                } else if ["so", "that", "which", "for", "to", "because", "where", "who", "whenever", "when", "if", "with", "using", "from", "and", "in", "on", "of", "at"].contains(next.word) {
                    described = true
                } else if next.afterPause, statementStarts.contains(next.word) {
                    after = after.suffix(0)
                } else if next.afterPause || (article && pointsAtWork && before.contains { ["as", "into"].contains($0.word) }) || (before.isEmpty && next.afterPause) || namesTheNewOne(before, after) {
                    nameRange = after.startIndex..<after.endIndex
                    after = after.suffix(0)
                } else {
                    return nil
                }
            }
            if nameRange == nil {
                // "Save this as the morning setup skill", "save morning setup as a skill".
                let odd = before.indices.filter { !closed(before[$0].word) && !makeVerbs.contains(before[$0].word) && !weakMakeVerbs.contains(before[$0].word) }
                if let from = odd.first, var to = odd.last {
                    // "As the evening wrap up skill": all of it is the name, small words too.
                    if from - 2 >= before.startIndex, ["the", "my", "our"].contains(before[from - 1].word), ["as", "into", "to", "in"].contains(before[from - 2].word),
                       !before[to...].contains(where: { ["as", "into"].contains($0.word) }) {
                        to = before.endIndex - 1
                    }
                    let lead = before[before.startIndex..<from].map(\.word)
                    let trail = before[(to + 1)..<before.endIndex].map(\.word)
                    let linked = trail.contains("as") || trail.contains("into")
                    if linked, let verb = lead.first, makeVerbs.contains(verb), pointsAtPast(lead) || lead.contains(where: { objectWords.contains($0) || taskNouns.contains($0) }) {
                        // "Save what you just did with the spreadsheet as a skill": says which work, not what to call it.
                        guard odd.count <= 6, !odd.contains(where: { commandVerbs.contains(before[$0].word) }) else { return nil }
                        beforeWords = lead + trail
                    } else if let previous = lead.last, objectWords.contains(previous) || (taskNouns.contains(previous) || previous == "last") {
                        // "Save this design as a skill": says what it is, not what to call it.
                        guard to - from <= 2, trail.contains("as") || trail.contains("into") || trail.contains("a") else { return nil }
                    } else {
                        let becomes = pointsAtPast(lead) && lead.contains("be") && ["my", "the", "a"].contains(lead.last)
                        // "Add it to my resume as a skill" puts it in the resume.
                        if !Set(lead).isDisjoint(with: ["to", "in", "into", "on"]), trail.contains("as") || trail.contains("into") { return nil }
                        guard !lead.isEmpty, becomes || makeVerbs.contains(lead[0]) || weakMakeVerbs.contains(lead[0]) else { return nil }
                        nameRange = from..<(to + 1)
                        beforeWords = lead + trail
                        // Words of the name that are also small words ("the end of day skill").
                    }
                }
            }
        }

        // Everything that is not the name must be words for making a skill.
        let hasStrong = beforeWords.contains(where: makeVerbs.contains)
        let hasWeak = beforeWords.contains(where: weakMakeVerbs.contains)
        let odd = beforeWords.filter { !closed($0) && !makeVerbs.contains($0) && !weakMakeVerbs.contains($0) }
        // "Save the thing with the calendar as a skill called …" describes the work.
        let asksForSomethingElse = beforeWords.indices.contains {
            commandVerbs.contains(beforeWords[$0]) && !closed(beforeWords[$0]) && !makeVerbs.contains(beforeWords[$0]) && !($0 > 0 && ["the", "a", "an", "my", "that", "this", "your"].contains(beforeWords[$0 - 1]))
        }
        let describesWork = hasStrong && beforeWords.first.map(makeVerbs.contains) == true && odd.count <= 6 && saysThatAsASkill(beforeWords)
            && !asksForSomethingElse && beforeWords.contains(where: { taskNouns.contains($0) || objectWords.contains($0) })
        // "Hang on to that as a skill called …": whatever the verb, "that as a skill" says enough.
        guard odd.isEmpty || describesWork || (odd.count <= 2 && !hasStrong && after.allSatisfy { closed($0.word) } && saysThatAsASkill(beforeWords)
            && odd.allSatisfy { !wordsAgainstRunning.contains($0) && !["dictate", "note", "text", "say", "list", "post"].contains($0) }) else { return nil }
        guard beforeWords.allSatisfy({ !negations.contains($0) }) else { return nil }
        if beforeWords.contains(where: runVerbs.subtracting(weakMakeVerbs).subtracting(["go", "start"]).contains) && !hasStrong { return nil }

        let refersToWork = beforeWords.contains(where: objectWords.contains) || pointsAtPast(beforeWords)
            || (!described && (after.contains { objectWords.contains($0.word) } || pointsAtPast(after.map(\.word))))
            || nameRange.flatMap { scopeCut(t, $0) } != nil
            || (cueWasUsed && beforeWords.contains("new") && beforeWords.contains(where: ["add", "do", "get", "have"].contains))
        let isPlainNoun = beforeWords.allSatisfy { ["a", "an", "new", "my", "the", "another"].contains($0) }

        var name: String? = nil
        if let range = nameRange {
            name = cleanName(raw, t, range)
            if name == nil && !cueWasUsed { return nil }
        }

        guard hasStrong || (hasWeak && refersToWork) || refersToWork || (isPlainNoun && (name != nil || described || beforeWords.contains("new"))) else { return nil }
        // "I need a new skill" is about the user.
        if isPlainNoun, name == nil, !refersToWork, !described, tokens(of: raw).prefix(6).contains(where: { ["need", "want", "learn", "get"].contains($0.word) }) { return nil }
        // "The skill called morning setup" asks for it; "a skill called morning setup" makes it.
        if isPlainNoun, !beforeWords.contains("new"), let name, savedName(matching: name, in: names) != nil { return nil }
        if isPlainNoun, beforeWords.first == "the" || beforeWords.first == "my" || beforeWords.isEmpty, !beforeWords.contains("new"), !refersToWork { return nil }
        // "Take/use/do/get/have a skill" is not making one.
        if !hasStrong, !refersToWork, !isPlainNoun { return nil }

        // Only a description of what it should do: Benson learns by being shown.
        if described, !refersToWork {
            let verb = beforeWords.first(where: makeVerbs.contains) ?? ""
            guard isPlainNoun || ["make", "create", "build", "record", "learn", "define", "generate", "save", "remember"].contains(verb) else { return nil }
            // "Learn a skill to impress my boss": a skill of the user's own.
            if verb == "learn" || (name == nil && isPlainNoun && !after.contains(where: { ["opens", "open", "that", "which", "called"].contains($0.word) })) { return nil }
            return .doItFirst
        }
        // Without pointing at anything done, a bare "learn a new skill" is about the user.
        if !refersToWork, name == nil, let verb = beforeWords.first(where: makeVerbs.contains), !["save", "make", "create", "record", "build"].contains(verb) { return nil }

        // "Add this to the morning setup skill".
        if let range = nameRange, !cueWasUsed, let name, let verb = beforeWords.first, ["add", "put"].contains(verb),
           range.lowerBound - 1 >= t.startIndex, t[t.startIndex..<range.lowerBound].contains(where: { $0.word == "to" || $0.word == "into" || $0.word == "in" }),
           let saved = savedName(matching: name, in: names) {
            return .add(to: saved)
        }
        let scopeWords = nameRange.map { r in t.indices.filter { !r.contains($0) }.map { t[$0].word } } ?? t.map(\.word)
        return .save(name: name, scope: scope(from: scopeWords + trailingScope(t, nameRange)))
    }

    /// "Create the skill stream setup from this". "Make the skill faster" says something else.
    private static func namesTheNewOne(_ before: ArraySlice<Token>, _ after: ArraySlice<Token>) -> Bool {
        guard let verb = before.first?.word, before.dropFirst().allSatisfy({ determiners.contains($0.word) }) else { return false }
        if ["create", "define", "register"].contains(verb) { return true }
        return ["save", "record", "build", "make", "add", "store"].contains(verb) && scopeCut(after, after.startIndex..<after.endIndex) != nil
    }

    /// "Bundle up the last five steps into a …", "package that up as a …".
    private static func saysThatAsASkill(_ before: [String]) -> Bool {
        guard let link = before.lastIndex(where: { $0 == "as" || $0 == "into" }), link > 0 else { return false }
        let work = Array(before[..<link])
        return (work.contains(where: { objectWords.contains($0) || taskNouns.contains($0) }) || pointsAtPast(work))
            && before[(link + 1)...].allSatisfy { ["a", "an", "my", "one", "new", "another", "the"].contains($0) }
    }

    private static func closed(_ word: String) -> Bool {
        glue.contains(word) || objectWords.contains(word) || taskNouns.contains(word) || doneWords.contains(word) || numbers[word] != nil
            || Int(word) != nil || isSkillWord(word) || courtesy.contains(word)
    }

    /// "what we just did", "the last two things", "all of it".
    private static func pointsAtPast(_ words: [String]) -> Bool {
        let set = Set(words)
        if !set.isDisjoint(with: ["did", "done", "doing"]) && !set.isDisjoint(with: ["we", "i", "you", "ive", "weve", "youve", "just", "what"]) { return true }
        if !set.isDisjoint(with: ["last", "previous", "recent", "latest", "past"]) { return true }
        if !set.isDisjoint(with: ["steps", "commands", "actions", "sequence", "workflow", "routine"]) && !set.isDisjoint(with: ["the", "those", "these", "all", "my"]) { return true }
        if set.contains("had"), set.contains("do") { return true }
        return !set.isDisjoint(with: ["asked", "told", "happened"])
    }

    /// The scope words that ended up at the end of a spoken name ("… called budget from the last two steps").
    private static func trailingScope(_ t: ArraySlice<Token>, _ range: Range<Int>?) -> [String] {
        guard let range, let cut = scopeCut(t, range) else { return [] }
        return t[cut..<range.upperBound].map(\.word)
    }

    private static func scopeCut(_ t: ArraySlice<Token>, _ range: Range<Int>) -> Int? {
        for i in range where i > range.lowerBound {
            let word = t[i].word
            let tail = t[i..<range.upperBound].map(\.word)
            if ["that", "from", "made", "using", "out", "with", "based", "of", "for"].contains(word), tail.count >= 2, tail.allSatisfy(closed),
               tail.contains(where: objectWords.contains) || pointsAtPast(tail) { return i }
            // "… and save it", "… and keep it for later"
            if word == "and", tail.count >= 3, makeVerbs.contains(tail[1]) || weakMakeVerbs.contains(tail[1]), objectWords.contains(tail[2]) { return i }
            // "… so I can use it tomorrow"
            if word == "so", tail.count >= 3, ["i", "we", "that", "you", "it", "next"].contains(tail[1]) { return i }
        }
        return nil
    }

    private static func cleanName(_ raw: String, _ t: ArraySlice<Token>, _ range: Range<Int>) -> String? {
        var low = range.lowerBound
        var high = scopeCut(t, range) ?? range.upperBound
        if let stop = (low..<high).dropFirst().first(where: { t[$0].afterStop }) { high = stop }
        // "called, um, budget", "called the budget one"
        while low < high, ["um", "uh", "er", "like", "just"].contains(t[low].word), high - low > 1 { low += 1 }
        while high > low, courtesy.contains(t[high - 1].word) { high -= 1 }
        while high - low > 2, t[high - 2].word == "for", t[high - 1].word == "me" { high -= 2 }
        while high - low > 2, t[high - 2].word == "thank", t[high - 1].word == "you" { high -= 2 }
        // "… called budget and save it", "… called morning setup skill"
        while high - low > 1, isSkillWord(t[high - 1].word) { high -= 1 }
        guard low < high else { return nil }
        let text = String(raw[t[low].range.lowerBound..<t[high - 1].range.upperBound])
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?;:\"'\u{201C}\u{201D}"))
        return flat.isEmpty ? nil : flat
    }

    static func scope(from words: [String]) -> SkillScope {
        let set = Set(words)
        if let i = words.firstIndex(where: { ["last", "previous", "past", "latest"].contains($0) }) {
            if !Set(words[(i + 1)...].prefix(3)).isDisjoint(with: ["minute", "minutes", "hour", "while", "bit"]) { return .recent }
            for word in words[(i + 1)...].prefix(3) {
                if let n = Int(word) ?? numbers[word], n > 0, word != "one" || !(words[(i + 1)...].first == "one") { return .last(n) }
                if ["thing", "step", "command", "task", "action", "one", "bit", "request", "part"].contains(word) { return .last(1) }
            }
        }
        for (i, word) in words.enumerated() where i + 2 < words.count && ["last", "previous"].contains(words[i + 1]) {
            if let n = Int(word) ?? numbers[word], n > 0 { return .last(n) }
        }
        if set.contains("everything") || set.contains("all") || set.contains("whole"),
           !set.isDisjoint(with: ["session", "today", "far", "beginning"]) || (set.contains("everything") && set.contains("did") && !set.contains("just")) {
            return .everything
        }
        return .recent
    }

    /// Reads the answer to "What should I call it?".
    public static func nameAnswer(_ raw: String, wakeWord: String = "benson") -> String? {
        let t = trimmed(tokens(of: raw), wakeWord: wakeWord)
        guard !t.isEmpty else { return nil }
        var range = t.startIndex..<t.endIndex
        if let c = cue(in: t, from: t.startIndex), c.lowerBound == t.startIndex, c.upperBound < t.endIndex {
            range = c.upperBound..<t.endIndex
        } else {
            for lead in [["how", "about"], ["what", "about"], ["it", "should", "be"], ["it", "is"], ["its"], ["the", "name", "is"], ["name", "it"], ["call", "it"], ["make", "it"], ["use"], ["with"]]
            where t.count > lead.count && hasPrefix(t, lead) {
                range = (t.startIndex + lead.count)..<t.endIndex
                break
            }
        }
        return cleanName(raw, t, range)
    }

    // MARK: Using, changing, deleting

    private static func run(_ t: ArraySlice<Token>, _ found: Found?, hasSkillWord: Bool) -> SkillIntent? {
        guard let found else { return nil }
        var words = rest(t, without: found)
        if hasSkillWord, let first = t.first?.word, runVerbs.contains(first) {
            let tail = t[found.range.upperBound...].drop { isSkillWord($0.word) }.map(\.word)
            if tail.count >= 3, tail[0] == "to" || tail[0] == "so", tail.allSatisfy(purposeFill.contains) { words = Array(words.dropLast(tail.count)) }
        }
        let switches: Set<String> = hasSkillWord && !words.contains("off") ? ["put", "turn", "switch", "on", "in", "enter", "bring", "pull"] : []
        let after = t[found.range.upperBound...]
        if let while_ = after.first(where: { $0.word == "while" }).flatMap({ w in after.firstIndex(of: w) }), while_ + 1 < t.endIndex, ["i", "we", "im", "were"].contains(t[while_ + 1].word),
           t.endIndex - while_ <= 7, let first = t.first?.word, runVerbs.subtracting(vagueRunVerbs).contains(first), found.match.exact {
            words = Array(words.dropLast(t.endIndex - while_))
        } else if hasSkillWord, let and = after.indices.first(where: { t[$0].word == "and" && $0 + 2 < t.endIndex && ["tell", "let"].contains(t[$0 + 1].word) && t[$0 + 2].word == "me" }),
                  let last = t.last?.word, ["done", "finished", "ready", "over", "know"].contains(last) {
            // "… and tell me when it's finished": Benson makes a sound when it is.
            words = Array(words.dropLast(t.endIndex - and))
        }
        // "Run the standup skill before my ten o'clock": when, not what.
        if hasSkillWord, let when = after.firstIndex(where: { ["before", "because", "since"].contains($0.word) }),
           t.endIndex - when <= 7, !t[when...].contains(where: { commandVerbs.contains($0.word) || isSkillWord($0.word) }) {
            words = Array(words.dropLast(t.endIndex - when))
        }
        guard words.allSatisfy({ runVerbs.contains($0) || runFill.contains($0) || switches.contains($0) }) else { return nil }
        // "Run a weekly report" wants a new one.
        if !hasSkillWord, let before = t[..<found.range.lowerBound].last?.word, before == "a" || before == "an" { return nil }
        // "Open budget" and "play focus mode" are more likely about a file and a song.
        if !hasSkillWord, words.contains(where: vagueRunVerbs.contains), !words.contains(where: runVerbs.subtracting(vagueRunVerbs).contains) { return nil }
        return .run(found.match.name)
    }

    private static func which(_ t: ArraySlice<Token>, _ found: Found?) -> SkillIntent? {
        guard found == nil, t.contains(where: { runVerbs.contains($0.word) }) else { return nil }
        let words = t.map(\.word)
        guard words.allSatisfy({ runVerbs.contains($0) || runFill.contains($0) || ["one", "of", "some", "any"].contains($0) }) else { return nil }
        return .which
    }

    /// They asked for a skill by a name that is not there. Only in wordings that can't mean anything else.
    private static func unknown(_ raw: String, _ t: ArraySlice<Token>, _ found: Found?, skill s: Int, names: [String]) -> SkillIntent? {
        guard found == nil, let first = t.first?.word, t[s].word == "skill" else { return nil }
        let isRun = runVerbs.contains(first), isDelete = deleteVerbs.contains(first), isRename = first == "rename"
        guard isRun || isDelete || isRename || s <= t.startIndex + 1 else { return nil }
        if let c = cue(in: t, from: s + 1), c.lowerBound == s + 1, c.upperBound < t.endIndex {
            var end = t.endIndex
            if isRename, let to = t[c.upperBound...].firstIndex(where: { $0.word == "to" }) { end = to }
            guard end > c.upperBound, let name = cleanName(raw, t, c.upperBound..<end) else { return nil }
            return .unknown(name)
        }
        guard !names.isEmpty, isRun || isDelete else { return nil }
        let after = t[(s + 1)...], between = t[(t.startIndex + 1)..<s]
        let prepositions: Set<String> = ["on", "in", "to", "at", "for", "from", "of", "with", "and", "by", "into", "about"]
        if !after.isEmpty, !vagueRunVerbs.contains(first), between.allSatisfy({ determiners.contains($0.word) }), after.count <= 5, !compoundNouns.contains(after.first!.word),
           !after.contains(where: { prepositions.contains($0.word) }), let name = cleanName(raw, t, after.startIndex..<after.endIndex) {
            return .unknown(name)
        }
        if isRun, after.isEmpty, let firstWord = between.first?.word, ["the", "my"].contains(firstWord), (2...5).contains(between.count),
           !between.contains(where: { prepositions.contains($0.word) }), let name = cleanName(raw, t, (between.startIndex + 1)..<s) {
            return .unknown(name)
        }
        return nil
    }

    private static func list(_ t: ArraySlice<Token>, _ found: Found?) -> SkillIntent? {
        guard found == nil, t.count >= 2 else { return nil }
        let words = t.map(\.word)
        guard words.allSatisfy({ showWords.contains($0) || showFill.contains($0) }) else { return nil }
        let asks = words.contains(where: showWords.contains) || (words.contains("skills") && !Set(words).isDisjoint(with: ["names", "name", "put"]))
        let mine = words.contains("skills") && (words.contains("my") || words.contains("all") || words.contains("saved"))
        guard asks || (mine && !words.contains("run") && !words.contains("use")) else { return nil }
        return .list
    }

    private static func describe(_ t: ArraySlice<Token>, _ found: Found?) -> SkillIntent? {
        guard let found else { return nil }
        let words = rest(t, without: found)
        guard words.contains(where: ["what", "whats", "how", "show", "explain", "describe", "tell", "view", "see", "read", "steps", "inside", "list", "look",
                                      "walk", "break", "remind"].contains),
              !words.contains(where: ["run", "start", "launch"].contains) || words.contains(where: ["what", "how", "happens"].contains),
              words.allSatisfy(describeFill.contains) else { return nil }
        // "Show me the weekly report" and "what's in the budget" ask for the thing itself.
        let aboutDoing = !Set(words).isDisjoint(with: ["do", "does", "steps", "step", "happens", "walk", "work", "works", "consist"])
        guard aboutDoing || words.contains(where: isSkillWord) else { return nil }
        return .describe(found.match.name)
    }

    private static func delete(_ t: ArraySlice<Token>, _ found: Found?, skill: Int?) -> SkillIntent? {
        let words = rest(t, without: found)
        let deletes = words.contains(where: deleteVerbs.contains)
            || (skill != nil && !Set(words).isDisjoint(with: ["take", "get", "pull", "cut"]) && !Set(words).isDisjoint(with: ["off", "out", "away"]))
        // "I don't need the morning setup skill anymore."
        let done = !Set(words).isDisjoint(with: ["dont", "no"]) && !Set(words).isDisjoint(with: ["need", "want", "use"])
            && !Set(words).isDisjoint(with: ["anymore", "longer", "more"])
        guard deletes || done else { return nil }
        let doneWords: Set<String> = done ? ["dont", "no", "longer", "use", "need", "want", "anymore", "more"] : []
        guard words.allSatisfy({ deleteVerbs.contains($0) || changeFill.contains($0) || doneWords.contains($0) }) else { return nil }
        if let found { return .delete(found.match.name, sure: skill != nil && found.match.exact && deletes) }
        guard let skill, deletes else { return nil }
        if (t[skill].word == "skills" && words.contains(where: deleteVerbs.contains)) || words.contains("all") || words.contains("every") { return .deleteAll }
        if !Set(words).isDisjoint(with: ["this", "that", "it", "last"]) { return .delete(nil, sure: false) }
        return nil
    }

    private static func automatic(_ t: ArraySlice<Token>, _ found: Found?, hasSkillWord: Bool) -> SkillIntent? {
        let words = rest(t, without: found)
        let itself = words.contains("itself") || (words.contains("its") && words.contains("own"))
        let onlyWhenAsked = words.contains("only") && !Set(words).isDisjoint(with: ["ask", "say", "tell"])
        guard words.contains(where: automaticWords.contains) || itself || onlyWhenAsked else { return nil }
        guard found != nil || hasSkillWord else { return nil }
        let allowed = automaticWords.union(runVerbs).union(runFill).union([
            "turn", "on", "off", "enable", "disable", "make", "let", "stop", "allow", "set", "switch", "mode", "by", "itself", "its", "own",
            "dont", "never", "not", "always", "be", "when", "say", "ask", "using", "matching", "triggering", "launching", "of", "in", "is",
            "should", "it", "keep", "from", "no", "longer", "anymore", "have", "use", "more", "whenever", "only", "tell", "fits", "match", "matches", "feature"
        ])
        guard words.allSatisfy(allowed.contains) else { return nil }
        // "To go off automatically" means to run.
        var said = words
        if let i = said.firstIndex(of: "off"), i > 0, said[i - 1] == "go" || said[i - 1] == "goes" { said.remove(at: i) }
        let off = onlyWhenAsked || !Set(said).isDisjoint(with: ["off", "disable", "stop", "dont", "never", "not", "no"])
        return .automatic(found?.match.name, enabled: !off)
    }

    private static func edit(_ t: ArraySlice<Token>, _ found: Found?) -> SkillIntent? {
        guard let found, let first = t.first?.word, editVerbs.contains(first) else { return nil }
        let words = rest(t, without: found)
        // "Change the morning setup skill to open Spotify too": the new behaviour is free text.
        guard let s = words.firstIndex(where: isSkillWord), words[..<s].dropFirst().allSatisfy(changeFill.contains) else { return nil }
        return .edit(found.match.name)
    }

    private static func rename(_ raw: String, _ t: ArraySlice<Token>, _ found: Found?, skill: Int?, names: [String]) -> SkillIntent? {
        let first = t.first!.word
        let words = t.map(\.word)
        let saysName = words.prefix(9).contains("name") || words.prefix(9).contains("title") || words.prefix(9).contains("called")
        let isRename = first == "rename" || (["change", "update", "switch", "set", "edit"].contains(first) && saysName)
            || (["give"].contains(first) && saysName)
        let isCall = first == "call" || first == "name"
        guard isRename || isCall else { return nil }

        // The old name: the saved skill named first in the sentence.
        var old: String? = nil
        var i = t.startIndex + 1
        let small: Set<String> = ["the", "my", "what", "of", "name", "title", "skill", "skills", "called", "named", "that", "this", "it", "last", "saved", "our", "a", "new", "from", "for"]
        if let found {
            guard t[(t.startIndex + 1)..<found.range.lowerBound].allSatisfy({ small.contains($0.word) }) || !isRename else {
                // "Rename that skill to morning setup": the saved name is the new one.
                return renameLast(raw, t, skill: skill)
            }
            // The name was found after "to": it is the new name of the last skill.
            if t[(t.startIndex + 1)..<found.range.lowerBound].contains(where: { $0.word == "to" }) { return renameLast(raw, t, skill: skill) }
            guard skill != nil || found.match.exact || (first == "rename" && tokens(of: found.match.name).count > 1) else { return nil }
            old = found.match.name
            i = found.range.upperBound
            // "Rename the budget file to …" is about a file.
            if skill == nil, i < t.endIndex, !["to", "as", "into", "called", "name", "title", "should", "be"].contains(t[i].word), !isCall { return nil }
        } else {
            guard skill != nil else { return nil }
            return renameLast(raw, t, skill: skill)
        }
        while i < t.endIndex, ["skill", "skills", "s", "a", "new", "name", "title", "is", "should", "be", "from"].contains(t[i].word) { i += 1 }
        while i < t.endIndex, ["to", "as", "into", "called", "named", "be"].contains(t[i].word) { i += 1 }
        if first == "give", i + 2 < t.endIndex, t[i].word == "the", t[i + 1].word == "name" { i += 2 }
        var end = t.endIndex
        while end > i, ["instead", "on", "now", "from"].contains(t[end - 1].word) { end -= 1 }
        guard i < end else { return isRename ? .rename(old, to: nil) : nil }
        // "Call morning setup" might be about a person; "call the morning setup skill work start" is not.
        if isCall && skill == nil && t.last?.word != "instead" { return nil }
        return .rename(old, to: cleanName(raw, t, i..<end))
    }

    /// "The standup skill should be called team check in", "I want morning setup to be named wake up".
    private static func renamePassively(_ raw: String, _ t: ArraySlice<Token>, _ found: Found?, skill: Int?) -> SkillIntent? {
        guard let found, skill != nil || found.match.exact,
              t[t.startIndex..<found.range.lowerBound].allSatisfy({ determiners.contains($0.word) || ["skill", "have", "make", "change", "called", "named", "get", "like"].contains($0.word) }) else { return nil }
        var i = found.range.upperBound
        if i < t.endIndex, isSkillWord(t[i].word) { i += 1 }
        var saysBe = false
        while i < t.endIndex, ["to", "should", "will", "is", "was", "were", "be", "needs", "now", "can", "could", "from", "on", "just", "get", "gets", "rather"].contains(t[i].word) {
            saysBe = saysBe || ["be", "is", "was", "were", "get", "gets"].contains(t[i].word)
            i += 1
        }
        guard saysBe, i + 1 < t.endIndex, ["called", "named", "renamed", "titled"].contains(t[i].word) else { return nil }
        i += 1
        while i + 1 < t.endIndex, ["to", "as"].contains(t[i].word) { i += 1 }
        // "Standup should be called off".
        if skill == nil, ["off", "back", "in", "out", "by", "at", "for", "on"].contains(t[i].word) { return nil }
        var end = t.endIndex
        while end - 1 > i, ["instead", "now"].contains(t[end - 1].word) { end -= 1 }
        return cleanName(raw, t, i..<end).map { .rename(found.match.name, to: $0) }
    }

    /// "I don't like the name invoice Anna, rename it to Anna billing", "instead of morning setup call that skill sunrise".
    private static func renameAfterwards(_ raw: String, _ t: ArraySlice<Token>, _ found: Found?, skill: Int?) -> SkillIntent? {
        guard let found, let verb = t[found.range.upperBound...].indices.first(where: {
            ["rename", "call", "name", "change"].contains(t[$0].word) && $0 + 1 < t.endIndex && ["it", "that", "this", "the"].contains(t[$0 + 1].word)
        }),
              verb > found.range.upperBound || skill != nil || t[..<found.range.lowerBound].contains(where: { $0.word == "instead" || $0.word == "name" }),
              verb + 1 < t.endIndex, ["it", "that", "this", "the"].contains(t[verb + 1].word) else { return nil }
        let before = t[..<verb].indices.filter { !found.range.contains($0) }.map { t[$0].word }
        let small: Set<String> = [
            "i", "dont", "do", "not", "like", "love", "hate", "the", "my", "a", "name", "title", "instead", "of", "skill", "is", "isnt", "too", "long", "bad",
            "wrong", "old", "want", "to", "change", "anymore", "lets", "so", "and", "please", "just", "can", "you", "we", "should", "for", "called", "named"
        ]
        let complains = skill != nil && t[verb].word == "rename" && before.first.map { !commandVerbs.contains($0) } == true
        guard complains || before.allSatisfy(small.contains), t[verb].word == "rename" || skill != nil || before.contains("name") || before.contains("instead") else { return nil }
        var i = verb + 2
        while i < t.endIndex, isSkillWord(t[i].word) || ["to", "as", "into", "one"].contains(t[i].word) { i += 1 }
        var end = t.endIndex
        while end - 1 > i, ["instead", "now"].contains(t[end - 1].word) { end -= 1 }
        guard i < end else { return nil }
        return cleanName(raw, t, i..<end).map { .rename(found.match.name, to: $0) }
    }

    /// "Rename that skill to budget", "rename it budget" (with the word "skill" somewhere).
    private static func renameLast(_ raw: String, _ t: ArraySlice<Token>, skill: Int?) -> SkillIntent? {
        guard let skill, t[skill].word == "skill", t.first?.word == "rename" || t.contains(where: { $0.word == "name" }) else { return nil }
        guard t[(t.startIndex + 1)..<skill].allSatisfy({ ["the", "my", "that", "this", "last", "name", "of", "it", "new"].contains($0.word) }),
              t[(t.startIndex + 1)..<skill].contains(where: { ["that", "this", "last", "it"].contains($0.word) }) else { return nil }
        var i = skill + 1
        while i < t.endIndex, ["to", "as", "into", "called", "s", "name"].contains(t[i].word) { i += 1 }
        guard i < t.endIndex else { return .rename(nil, to: nil) }
        guard let name = cleanName(raw, t, i..<t.endIndex) else { return nil }
        return .rename(nil, to: name)
    }
}
