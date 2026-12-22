import Foundation

/// How alike two names sound, from their spelling alone.
///
/// Speech recognition writes down words it knows, so a name comes back as whatever ordinary word sounds the same:
/// comparing letters misses it ("eggs" and "X" share none). Both sides are turned into rough English sounds by
/// spelling rules and compared sound by sound, where a "g" for a "k" costs little and a missing "s" costs a lot.
/// There is no list of names or of mishearings here.
public enum SoundMatch {

    // MARK: - Spelling to sound

    /// One letter per sound. Vowels: i (see) I (sit) e (bed) A (day) a (cat) o (hot, law) O (go) u (book, blue) @ (about)
    /// Y (my) W (now) Q (boy). Consonants as written, with S (shop) Z (measure) C (chip) J (jam) T (thin) N (sing) y (yes).
    typealias Sounds = [Character]

    static let vowels: Set<Character> = ["i", "I", "e", "A", "a", "o", "O", "u", "@", "Y", "W", "Q"]

    private static let letterNames: [Character: String] = [
        "a": "A", "b": "bi", "c": "si", "d": "di", "e": "i", "f": "ef", "g": "Ji", "h": "AC", "i": "Y", "j": "JA", "k": "kA",
        "l": "el", "m": "em", "n": "en", "o": "O", "p": "pi", "q": "kyu", "r": "ar", "s": "es", "t": "ti", "u": "yu", "v": "vi",
        "w": "d@b@lyu", "x": "eks", "y": "wY", "z": "zi"
    ]
    private static let digitNames: [Character: String] = [
        "0": "zirO", "1": "wan", "2": "tu", "3": "Tri", "4": "for", "5": "fYv", "6": "siks", "7": "sev@n", "8": "At", "9": "nYn"
    ]

    /// Spelling rules, longest first: what the letters are, and their sound. "^" is the start of the word, "$" its end,
    /// "V" any vowel letter, "K" any consonant letter; what is in brackets is looked at but not used up.
    private static let rules: [(pattern: [Character], use: Range<Int>, sound: Sounds)] = [
        // Whole endings and openings
        ("^(kn)", "n"), ("^(gn)", "n"), ("^(wr)", "r"), ("^(ps)", "s"), ("^(pn)", "n"), ("^(wh)o", "h"), ("^(rh)", "r"),
        ("^(x)", "z"), ("^(ts)", "s"), ("^(mc)", "m@k"), ("(tion)$", "S@n"), ("(sion)$", "Z@n"), ("(cious)$", "S@s"),
        ("(tious)$", "S@s"), ("(ture)$", "C@r"), ("(sure)$", "Z@r"), ("(cial)", "S@l"), ("(tial)", "S@l"), ("(que)$", "k"),
        ("(gue)$", "g"), ("(ough)$", "O"), ("(ough)t", "o"), ("(augh)t", "o"), ("(eigh)", "A"), ("(igh)", "Y"), ("(ould)", "ud"),
        ("(mb)$", "m"), ("(mn)$", "m"), ("(sc)[iey]", "s"), ("(sch)", "sk"), ("(tch)", "C"), ("(dge)", "J"), ("(dg)", "J"), ("(ck)", "k"),
        ("(ph)", "f"), ("(gh)[aeiou]", "g"), ("(gh)", ""), ("(ch)r", "k"), ("(ch)", "C"), ("(sh)", "S"), ("(th)", "T"), ("(wh)", "w"),
        ("(ng)$", "N"), ("(ng)[aeiouylr]", "Ng"), ("(ng)", "N"), ("(nk)", "Nk"), ("(nx)", "Nks"), ("(qu)", "kw"), ("(q)", "k"), ("(cc)[iey]", "ks"), ("(cz)", "C"),
        ("(zz)", "ts"), ("(ssi)", "S"), ("(ti)[ao]", "S"), ("(ci)[ao]", "S"),
        // Vowel pairs and vowels before r
        ("(eau)", "O"), ("(ieu)", "yu"), ("(air)", "er"), ("(ear)$", "ir"), ("(ear)K", "@r"), ("(eer)", "ir"), ("(ier)$", "i@r"), ("(our)", "or"), ("(oor)", "or"), ("(oar)", "or"),
        ("(are)$", "er"), ("(ore)$", "or"), ("(ire)$", "Y@r"), ("(ure)$", "yur"), ("(ere)$", "ir"),
        ("(ai)", "A"), ("(ay)", "A"), ("(au)", "o"), ("(aw)", "o"), ("(ae)", "A"), ("(aa)", "o"), ("(ao)", "W"),
        ("(ee)", "i"), ("(ea)", "i"), ("(ei)", "A"), ("(ey)$", "i"), ("(ey)", "A"), ("(eu)", "yu"), ("(ew)", "yu"), ("(eo)", "iO"),
        ("(ie)$", "i"), ("(ie)K", "i"), ("(io)", "iO"), ("(ia)", "i@"), ("(oa)", "O"), ("(oe)$", "O"), ("(oe)", "O"), ("(oo)", "u"), ("(ou)", "W"), ("(ow)$", "O"), ("(ow)K", "W"), ("(ow)", "O"), ("(oi)", "Q"), ("(oy)", "Q"),
        ("(ue)$", "u"), ("(ui)", "u"), ("(ua)", "wa"), ("(uo)", "wO"), ("(uy)", "Y"),
        ("(ar)", "ar"), ("(er)", "@r"), ("(ir)", "@r"), ("(ur)", "@r"), ("(or)", "or"),
        // One vowel, one consonant, silent e
        ("(a)Ke$", "A"), ("(e)Ke$", "i"), ("(i)Ke$", "Y"), ("(o)Ke$", "O"), ("(u)Ke$", "yu"), ("(y)Ke$", "Y"),
        ("(a)Kes$", "A"), ("(i)Kes$", "Y"), ("(o)Kes$", "O"), ("(u)Kes$", "yu"),
        ("K(le)$", "@l"), ("K(les)$", "@lz"), ("K(re)$", "@r"), ("K(ed)$", "d"),
        ("(i)V", "Y"), ("(u)Ki", "yu"), ("(u)Ka", "u"), ("^(e)K[aeiou]", "i"), ("^K(e)$", "i"), ("^K(o)$", "O"), ("^K(y)$", "Y"),
        ("^(y)", "y"), ("V(y)V", "y"), ("(y)$", "i"), ("(y)", "I"), ("V[xKK](e)$", ""), ("K(e)$", ""), ("(a)$", "@"), ("(i)$", "i"), ("(o)$", "O"), ("(u)$", "u"), ("(e)$", ""),
        ("(o)KV", "O"), ("(a)KV", "a"), ("(a)", "a"), ("(e)", "e"), ("(i)", "I"), ("(o)", "o"), ("(u)", "@"),
        // Consonants
        ("(bb)", "b"), ("(dd)", "d"), ("(ff)", "f"), ("(gg)", "g"), ("(ll)", "l"), ("(mm)", "m"), ("(nn)", "n"), ("(pp)", "p"), ("(rr)", "r"), ("(ss)", "s"), ("(tt)", "t"), ("(kk)", "k"), ("(cc)", "k"), ("(vv)", "v"),
        ("(c)[iey]", "s"), ("(c)", "k"), ("(ge)$", "J"), ("(g)[ey]", "J"), ("(g)", "g"), ("(j)", "J"), ("V(s)$", "z"), ("[bdglmnrvw](s)$", "z"), ("V(s)V", "z"), ("(s)", "s"),
        ("(x)", "ks"), ("(z)", "z"), ("V(h)$", ""), ("V(h)K", ""), ("(h)", "h"), ("(w)V", "w"), ("(w)r", ""), ("(w)", ""),
        ("(b)", "b"), ("(d)", "d"), ("(f)", "f"), ("(k)", "k"), ("(l)", "l"), ("(m)", "m"), ("(n)", "n"), ("(p)", "p"), ("(r)", "r"), ("(t)", "t"), ("(v)", "v")
    ].map { rule in
        var pattern: [Character] = []
        var start = 0, end = 0
        for c in rule.0 {
            if c == "(" { start = pattern.count } else if c == ")" { end = pattern.count } else { pattern.append(c) }
        }
        return (pattern, start..<end, Array(rule.1))
    }

    private static func isVowelLetter(_ c: Character) -> Bool { "aeiouy".contains(c) }

    /// Rough English sounds of one word of letters a to z.
    static func sounds(ofWord word: String) -> Sounds {
        let w = Array(word)
        guard !w.isEmpty else { return [] }
        var out: Sounds = []
        var i = 0
        while i < w.count {
            guard let (length, sound) = rule(at: i, in: w) else { i += 1; continue }
            for s in sound where out.last != s { out.append(s) }
            i += length
        }
        return out
    }

    private static func rule(at i: Int, in w: [Character]) -> (Int, Sounds)? {
        for r in rulesByLetter[w[i]] ?? [] {
            if matches(r.elements, first: r.first, at: i, in: w) { return (r.length, r.sound) }
        }
        return nil
    }

    private enum Element { case start, end, vowel, consonant, letter(Character), oneOf(Set<Character>) }
    private struct Rule { let elements: [Element]; let first: Int; let length: Int; let sound: Sounds }

    /// The rules by the first letter they use up, so a name takes microseconds.
    private static let rulesByLetter: [Character: [Rule]] = {
        var map: [Character: [Rule]] = [:]
        for r in rules {
            var elements: [Element] = []
            var first = 0, length = 0
            var index = 0
            while index < r.pattern.count {
                if index == r.use.lowerBound { first = elements.count }
                if index == r.use.upperBound { length = elements.count - first }
                switch r.pattern[index] {
                case "^": elements.append(.start)
                case "$": elements.append(.end)
                case "V": elements.append(.vowel)
                case "K": elements.append(.consonant)
                case "[":
                    let close = r.pattern[index...].firstIndex(of: "]")!
                    let inside = r.pattern[(index + 1)..<close]
                    if inside.contains("K") { elements.append(.consonant) } else { elements.append(.oneOf(Set(inside))) }
                    index = close
                case let c: elements.append(.letter(c))
                }
                index += 1
            }
            if r.use.upperBound == r.pattern.count { length = elements.count - first }
            guard case .letter(let key) = elements[first] else { continue }
            map[key, default: []].append(Rule(elements: elements, first: first, length: length, sound: r.sound))
        }
        return map
    }()

    private static func matches(_ elements: [Element], first: Int, at i: Int, in w: [Character]) -> Bool {
        var at = i - first
        for e in elements {
            // "^" and "$" sit between letters: they look at the edge without moving.
            switch e {
            case .start:
                guard at + 1 == 0 else { return false }
            case .end:
                guard at == w.count else { return false }
            case .vowel:
                guard at >= 0, at < w.count, isVowelLetter(w[at]) else { return false }
            case .consonant:
                guard at >= 0, at < w.count, !isVowelLetter(w[at]) else { return false }
            case .letter(let c):
                guard at >= 0, at < w.count, w[at] == c else { return false }
            case .oneOf(let set):
                guard at >= 0, at < w.count, set.contains(w[at]) else { return false }
            }
            at += 1
        }
        return true
    }

    // MARK: - A name's words

    /// The words of a name as people say them: "ChatGPT" is chat + GPT, "@tanyabuilds" is one word, "Anaïs" is anais.
    static func words(of name: String) -> [String] {
        let plain = name.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
        var words: [String] = []
        var word = ""
        var previous: Character = " "
        func flush() { if !word.isEmpty { words.append(word); word = "" } }
        for c in plain {
            guard c.isLetter || c.isNumber else {
                if c != "'" && c != "’" { flush() }
                previous = c
                continue
            }
            if (c.isUppercase && previous.isLowercase) || (c.isNumber != previous.isNumber && !word.isEmpty) { flush() }
            word.append(c)
            previous = c
        }
        flush()
        return words
    }

    /// Letters said one by one: "X", "VLC", "GPT", "p".
    private static func isSpelledOut(_ word: String) -> Bool {
        if word.count == 1 { return true }
        let isCapitals = word.allSatisfy { $0.isUppercase }
        let hasVowel = word.lowercased().contains { "aeiouy".contains($0) }
        return (isCapitals && word.count <= 4) || (!hasVowel && word.count <= 5 && word.allSatisfy(\.isLetter))
    }

    /// The ways a name may be said. Most have one; capitals that also read as a word have two ("OBS", "SAP").
    static func pronunciations(of name: String) -> [Sounds] {
        let words = words(of: name)
        guard !words.isEmpty else { return [] }
        func say(_ spellCapitals: Bool) -> Sounds {
            var out: Sounds = []
            for word in words {
                let low = word.lowercased()
                let part: Sounds
                if low.allSatisfy(\.isNumber) {
                    part = low.flatMap { Array(digitNames[$0] ?? "") }
                } else if isSpelledOut(word), spellCapitals || word.count == 1 {
                    part = low.flatMap { Array(letterNames[$0] ?? "") }
                } else {
                    part = sounds(ofWord: low.filter { ("a"..."z").contains($0) })
                }
                for s in part where out.last != s { out.append(s) }
            }
            return out
        }
        let first = say(true)
        // The last letter of the alphabet has two names.
        if words.count == 1, words[0].lowercased() == "z" { return [first, Array("zed")] }
        guard words.contains(where: { $0.count > 1 && isSpelledOut($0) && $0.lowercased().contains { "aeiouy".contains($0) } }) else { return [first] }
        return [first, say(false)]
    }

    // MARK: - How alike

    /// What a sound is worth: a missing vowel or "h" is heard past, a missing "s" is not.
    private static func weight(_ s: Character) -> Double {
        if s == "@" { return 0.3 }
        if vowels.contains(s) { return 0.5 }
        if s == "h" || s == "y" || s == "w" { return 0.6 }
        return 1
    }

    private static let near: [String: Double] = {
        var map: [String: Double] = [:]
        func add(_ pairs: String, _ cost: Double) {
            for pair in pairs.split(separator: " ") {
                map[String(pair)] = cost
                map[String(pair.reversed())] = cost
            }
        }
        // The same mouth shape with and without voice, then sounds that are mistaken for each other.
        add("pb td kg fv sz SZ CJ", 0.25)
        add("mn nN mN", 0.4)
        add("Tf Ts Tt Td Tv Sz sS CS JZ Ct Jd zZ", 0.45)
        add("vw vb rw", 0.5)
        add("lr", 0.7)
        add("iI eI ea @I @a @o @e @u oO ou uO AI Ae aW ao Oo", 0.12)
        return map
    }()

    private static func swapCost(_ a: Character, _ b: Character) -> Double {
        if a == b { return 0 }
        if let cost = near[String([a, b])] { return cost }
        let va = vowels.contains(a), vb = vowels.contains(b)
        if va && vb { return 0.4 }
        if va != vb { return 1.6 }
        return 0.9
    }

    /// What leaving out the sound at `i` costs: an "r" after a vowel is silent in many accents, and a "d" or "t" after
    /// an "n" is often swallowed.
    private static func dropCost(_ s: Sounds, _ i: Int) -> Double {
        guard i > 0 else { return weight(s[i]) }
        if s[i] == "r", vowels.contains(s[i - 1]) { return 0.4 }
        if (s[i] == "d" || s[i] == "t") && s[i - 1] == "n" { return 0.4 }
        return weight(s[i])
    }

    /// 0 for nothing in common, 1 for the same sounds.
    static func likeness(_ a: Sounds, _ b: Sounds) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let dropsB = b.indices.map { dropCost(b, $0) }
        var row = [Double](repeating: 0, count: b.count + 1)
        for j in 0..<b.count { row[j + 1] = row[j] + dropsB[j] }
        let weightB = b.reduce(0) { $0 + weight($1) }
        let weightA = a.reduce(0) { $0 + weight($1) }
        for i in 0..<a.count {
            let dropA = dropCost(a, i)
            var diagonal = row[0]
            row[0] += dropA
            for j in 0..<b.count {
                let up = row[j + 1] + dropA
                let left = row[j] + dropsB[j]
                let swap = diagonal + swapCost(a[i], b[j])
                diagonal = row[j + 1]
                row[j + 1] = min(up, left, swap)
            }
        }
        return max(0, 1 - row[b.count] / max(weightA, weightB))
    }

    /// How alike `heard` and `name` sound, 0 to 1, over the ways each may be said.
    public static func likeness(heard: String, name: String) -> Double {
        var best = 0.0
        for a in pronunciations(of: heard) {
            for b in pronunciations(of: name) { best = max(best, likeness(a, b)) }
        }
        return best
    }
}
