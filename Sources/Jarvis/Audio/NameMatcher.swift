import Foundation

/// Something real that a spoken name may mean: a link on screen, an open tab, an app or a site.
public struct NamedThing: Equatable, Sendable {
    /// Where it was found, most trusted first.
    public enum Place: Int, Sendable, Comparable {
        case onScreen, tab, mine, knownSite
        public static func < (a: Place, b: Place) -> Bool { a.rawValue < b.rawValue }
    }

    public enum Target: Equatable, Sendable {
        case element(id: Int)
        case tab(String)
        case app(String)
        case site(String)
    }

    /// The words compared with what was heard.
    public var name: String
    /// What it is called when Benson names it.
    public var shown: String
    public var place: Place
    public var target: Target
    /// How much this user opens it, 0 to 1. Breaks ties, nothing more.
    public var habit: Double

    public init(name: String, shown: String? = nil, place: Place, target: Target, habit: Double = 0) {
        self.name = name
        self.shown = shown ?? name
        self.place = place
        self.target = target
        self.habit = habit
    }
}

/// Finds what a misheard name most likely means, by sound, among things that exist.
public enum NameMatcher {

    public enum Verdict: Equatable, Sendable {
        /// Nothing sounds like it.
        case none
        /// One thing clearly does.
        case one(NamedThing)
        /// These come closest and none stands out.
        case several([NamedThing])

        public var closest: [NamedThing] {
            switch self {
            case .none: return []
            case .one(let thing): return [thing]
            case .several(let things): return things
            }
        }
    }

    struct Scored: Equatable { var thing: NamedThing; var score: Double }

    /// The likeness a clear winner needs. Most for a link on screen: look-alikes sit side by side on a page, and a wrong
    /// click can do something, while a wrong app only has to be closed.
    static func needed(_ place: NamedThing.Place) -> Double {
        switch place {
        case .onScreen: return 0.80
        case .mine: return 0.76
        case .tab, .knownSite: return 0.78
        }
    }
    /// A winner is this far ahead of the next different thing.
    static let lead = 0.10
    /// A less trusted place wins only when it sounds this much closer.
    static let placeLead = 0.10
    /// Below this a thing is not compared further.
    static let worthComparing = 0.55
    /// Below this the closest things are not worth telling the model about.
    static let worthNaming = 0.65
    static let habitWeight = 0.05

    /// - Parameter withArticle: "the menu", "my cart": usually an ordinary word, not a name. It has to fit better, and
    ///   without a clear winner it stays an ordinary word.
    public static func match(_ heard: String, among things: [NamedThing], withArticle: Bool = false) -> Verdict {
        let said = joined(heard)
        guard !said.isEmpty, said.count <= 40 else { return .none }
        let sounds = SoundMatch.pronunciations(of: heard)

        // The best of each thing: one link can be known by its text, its address and its handle.
        var best: [Scored] = []
        for thing in things {
            let score = likeness(said, sounds, thing.name) + thing.habit * habitWeight
            guard score >= worthComparing else { continue }
            if let i = best.firstIndex(where: { $0.thing.target == thing.target || joined($0.thing.name) == joined(thing.name) }) {
                let old = best[i]
                if thing.place < old.thing.place || (thing.place == old.thing.place && score > old.score) {
                    best[i] = Scored(thing: thing, score: max(score, old.score))
                }
            } else {
                best.append(Scored(thing: thing, score: score))
            }
        }
        guard !best.isEmpty else { return .none }
        best.sort { ($0.score, -$0.thing.place.rawValue) > ($1.score, -$1.thing.place.rawValue) }

        // Something with exactly that name is what was meant, wherever else sounds like it.
        if let exact = best.filter({ joined($0.thing.name) == said }).min(by: { $0.thing.place < $1.thing.place }) { return .one(exact.thing) }

        let extra = withArticle ? 0.08 : 0
        for place in Set(best.map(\.thing.place)).sorted() {
            let here = best.filter { $0.thing.place == place }
            guard let top = here.first, top.score >= needed(place) + extra else { continue }
            if here.count > 1, top.score - here[1].score < lead { continue }
            if best.contains(where: { $0.thing.place > place && $0.score - top.score >= placeLead }) { continue }
            if best.contains(where: { $0.thing.place < place && $0.score >= worthNaming && top.score - $0.score < placeLead }) { continue }
            return .one(top.thing)
        }
        let close = best.filter { $0.score >= worthNaming }.prefix(3).map(\.thing)
        return withArticle || close.isEmpty ? .none : .several(close)
    }

    /// Sound and spelling together: spelling alone misses "eggs" for "X", sound alone misses names English rules misread.
    static func likeness(_ said: String, _ sounds: [SoundMatch.Sounds], _ name: String) -> Double {
        let written = joined(name)
        guard !written.isEmpty else { return 0 }
        if said == written { return 1 }
        var sound = 0.0
        for a in sounds { for b in SoundMatch.pronunciations(of: name) { sound = max(sound, SoundMatch.likeness(a, b)) } }
        let spelling = lettersAlike(said, written)
        return max(sound, (sound + spelling) / 2)
    }

    static func joined(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
            .filter { $0.isLetter || $0.isNumber }
    }

    static func lettersAlike(_ a: String, _ b: String) -> Double {
        let x = Array(a), y = Array(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        var row = Array(0...y.count)
        for i in 1...x.count {
            var diagonal = row[0]
            row[0] = i
            for j in 1...y.count {
                let keep = diagonal + (x[i - 1] == y[j - 1] ? 0 : 1)
                diagonal = row[j]
                row[j] = min(keep, row[j] + 1, row[j - 1] + 1)
            }
        }
        return 1 - Double(row[y.count]) / Double(max(x.count, y.count))
    }

    // MARK: - The parts of what is on screen

    /// Parts of an address that name nothing.
    private static let addressWords: Set<String> = [
        "www", "http", "https", "com", "org", "net", "io", "co", "dev", "app", "ai", "gg", "tv", "me", "uk", "edu", "gov",
        "html", "htm", "php", "index", "en", "us", "package", "packages", "user", "users", "u", "r", "in", "p", "status",
        "about", "home", "blog", "search", "watch", "page", "pages", "id", "ref", "utm"
    ]

    /// The names inside one label or address: the label itself, each part of a web address, a handle without its "@".
    public static func names(in label: String) -> [String] {
        let text = label.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "•·|—–:,;()[]{}\"'")))
        guard !text.isEmpty, text.count <= 300 else { return [] }
        var out: [String] = []
        func add(_ name: String) {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard clean.contains(where: \.isLetter), clean.count <= 48, !out.contains(clean) else { return }
            out.append(clean)
        }
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init)
        if words.count <= 5 { add(text) }
        for word in words {
            let bare = word.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?()[]{}\"'<>"))
            if bare.hasPrefix("@"), bare.count > 2 {
                add(String(bare.dropFirst()))
            } else if isAddress(bare) {
                let path = bare.split(separator: "?").first.map(String.init) ?? bare
                for part in path.split(whereSeparator: { "/.:@".contains($0) }).map(String.init)
                where part.count >= 2 && !addressWords.contains(part.lowercased()) && part.contains(where: \.isLetter) {
                    add(part)
                }
            }
        }
        // A longer label: the names inside it are runs of words that start with a capital.
        if words.count > 2, words.count <= 24 {
            var run: [String] = []
            func close() {
                if !run.isEmpty, run.count < words.count, run.count <= 4 { add(run.joined(separator: " ")) }
                run = []
            }
            for word in words {
                let bare = word.trimmingCharacters(in: .punctuationCharacters)
                if bare.first?.isUppercase == true { run.append(bare) } else { close() }
                if word.last.map({ ",.;:|)".contains($0) }) == true { close() }
            }
            close()
        }
        return out
    }

    /// "github.com/kenveroworks", "https://example.org/a": letters around a dot or a slash, no spaces.
    static func isAddress(_ word: String) -> Bool {
        if word.contains("://") { return true }
        guard let dot = word.firstIndex(of: "."), dot != word.startIndex else { return false }
        let after = word[word.index(after: dot)...]
        return after.count >= 2 && after.first?.isLetter == true && !word.hasSuffix(".")
    }
}
