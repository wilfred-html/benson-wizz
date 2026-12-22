import Foundation

/// Parsed structural voice text-editing command for zero-LLM sub-50 ms editing inside focused text inputs.
public enum TextEditCommand: Equatable, Sendable {
    case replace(target: String, replacement: String)
    case deleteLastWord(count: Int)
    case deleteLastSentence
    case deletePhrase(target: String)
    case selectPhrase(target: String)
    case selectAll
    case insertBefore(text: String, anchor: String)
    case insertAfter(text: String, anchor: String)
    case capitalize(target: String, allCaps: Bool)
    case newLine
    case newParagraph
}

/// Deterministic output of applying a `TextEditCommand` to a text buffer + UTF-16 caret/selection range.
public struct TextEditBufferResult: Equatable, Sendable {
    public let updatedText: String
    public let newSelectionUTF16: NSRange
    public let didModifyText: Bool
    public let summary: String

    public init(updatedText: String, newSelectionUTF16: NSRange, didModifyText: Bool, summary: String) {
        self.updatedText = updatedText
        self.newSelectionUTF16 = newSelectionUTF16
        self.didModifyText = didModifyText
        self.summary = summary
    }
}

/// Pure, unit-tested parser & buffer engine for hands-free structural voice text editing:
/// - `"change X to Y"` / `"replace X with Y"`
/// - `"delete last word"` / `"delete last 2 words"` / `"delete last sentence"` / `"delete X"`
/// - `"select X"` / `"select all"`
/// - `"insert X before Y"` / `"insert X after Y"`
/// - `"capitalize X"` / `"uppercase X"`
/// - `"new line"` / `"new paragraph"`
public enum TextEditingGrammar {

    private static let numberWords: [String: Int] = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10
    ]

    /// Parses a spoken voice command into a deterministic `TextEditCommand`, or `nil` if it is not a text-edit command.
    /// The new text an edit types into the field (empty for deletions, selections and line breaks), for the
    /// same SafetyGate check typing gets.
    public static func typedText(of command: TextEditCommand) -> String {
        switch command {
        case .replace(_, let replacement): return replacement
        case .insertBefore(let text, _), .insertAfter(let text, _): return text
        case .capitalize(let target, _): return target
        case .deleteLastWord, .deleteLastSentence, .deletePhrase, .selectPhrase, .selectAll, .newLine, .newParagraph:
            return ""
        }
    }

    public static func parse(_ raw: String) -> TextEditCommand? {
        let edgeTrim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        var clean = raw.trimmingCharacters(in: edgeTrim)
        guard !clean.isEmpty else { return nil }

        // Strip leading polite wrappers
        for prefix in ["please ", "can you ", "could you ", "would you "] {
            if clean.lowercased().hasPrefix(prefix) {
                clean = String(clean.dropFirst(prefix.count)).trimmingCharacters(in: edgeTrim)
                break
            }
        }
        let low = clean.lowercased()

        // 1. New line / new paragraph
        if ["new line", "next line", "insert new line", "insert a new line", "add a new line"].contains(low) {
            return .newLine
        }
        if ["new paragraph", "next paragraph", "insert new paragraph", "insert a new paragraph", "add a new paragraph"].contains(low) {
            return .newParagraph
        }

        // 2. Select all
        if ["select all", "select everything", "highlight all", "highlight everything"].contains(low) {
            return .selectAll
        }

        // 3. Delete last sentence
        if ["delete last sentence", "delete the last sentence", "remove last sentence",
            "remove the last sentence", "erase last sentence", "erase the last sentence"].contains(low) {
            return .deleteLastSentence
        }

        // 4. Delete last [N] word(s)
        for verb in ["delete ", "remove ", "erase "] where low.hasPrefix(verb) {
            let rest = String(low.dropFirst(verb.count)).trimmingCharacters(in: .whitespaces)
            let stripped = rest.hasPrefix("the ") ? String(rest.dropFirst(4)) : rest
            if stripped == "last word" {
                return .deleteLastWord(count: 1)
            }
            if stripped.hasPrefix("last "), stripped.hasSuffix(" words") || stripped.hasSuffix(" word") {
                let mid = stripped
                    .dropFirst(5)
                    .replacingOccurrences(of: " words", with: "")
                    .replacingOccurrences(of: " word", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let n = Int(mid) ?? numberWords[mid], (1...10).contains(n) {
                    return .deleteLastWord(count: n)
                }
            }
        }

        // 5. "change X to Y" / "replace X with Y" / "swap X for Y"
        if let pair = splitTwoArgument(clean, prefixes: ["change ", "fix "], separators: [" to ", " into "]) {
            return .replace(target: pair.first, replacement: pair.second)
        }
        if let pair = splitTwoArgument(clean, prefixes: ["replace "], separators: [" with ", " by ", " to "]) {
            return .replace(target: pair.first, replacement: pair.second)
        }
        if let pair = splitTwoArgument(clean, prefixes: ["swap "], separators: [" with ", " for ", " to "]) {
            return .replace(target: pair.first, replacement: pair.second)
        }

        // 6. "insert X before Y" / "insert X after Y"
        if let pair = splitTwoArgument(clean, prefixes: ["insert ", "add ", "put "], separators: [" before "]) {
            return .insertBefore(text: pair.first, anchor: pair.second)
        }
        if let pair = splitTwoArgument(clean, prefixes: ["insert ", "add ", "put "], separators: [" after "]) {
            return .insertAfter(text: pair.first, anchor: pair.second)
        }

        // 7. "capitalize X" / "uppercase X"
        for (prefix, allCaps) in [
            ("capitalize ", false), ("capitalise ", false),
            ("uppercase ", true), ("all caps ", true), ("make all caps ", true)
        ] {
            if low.hasPrefix(prefix) {
                let target = stripWrappingQuotes(String(clean.dropFirst(prefix.count)))
                if !target.isEmpty, target.count <= 80 {
                    return .capitalize(target: target, allCaps: allCaps)
                }
            }
        }

        // 8. "select X" / "highlight X"
        for prefix in ["select ", "highlight "] where low.hasPrefix(prefix) {
            let target = stripWrappingQuotes(String(clean.dropFirst(prefix.count)))
            if !target.isEmpty, target.count <= 80,
               !["all", "everything", "the file", "that file", "this file"].contains(target.lowercased()) {
                return .selectPhrase(target: target)
            }
        }

        // 9. "delete X" / "remove X" / "erase X" (caller MUST verify a text input is focused!)
        for prefix in ["delete ", "remove ", "erase "] where low.hasPrefix(prefix) {
            let target = stripWrappingQuotes(String(clean.dropFirst(prefix.count)))
            let targetLow = target.lowercased()
            // Avoid mistaking UI/file commands like "delete this file" / "delete the tab" / "delete email"
            let nonTextNouns = ["this file", "that file", "the file", "this folder", "the folder",
                                "this tab", "the tab", "this email", "the email", "this message",
                                "the message", "this row", "this item", "my account", "everything"]
            if !target.isEmpty, target.count <= 80, !nonTextNouns.contains(targetLow) {
                return .deletePhrase(target: target)
            }
        }

        return nil
    }

    /// Applies `command` to `text` at optional UTF-16 `selectionUTF16` (defaults to end of buffer).
    /// Returns `nil` when the referenced target phrase/anchor does not exist in `text`.
    public static func apply(
        _ command: TextEditCommand,
        to text: String,
        selectionUTF16: NSRange? = nil
    ) -> TextEditBufferResult? {
        let ns = text as NSString
        let totalLen = ns.length
        let clampedSel: NSRange = {
            guard let s = selectionUTF16, s.location != NSNotFound else {
                return NSRange(location: totalLen, length: 0)
            }
            let loc = max(0, min(s.location, totalLen))
            let len = max(0, min(s.length, totalLen - loc))
            return NSRange(location: loc, length: len)
        }()
        let caret = clampedSel.location + clampedSel.length

        switch command {
        case .selectAll:
            return TextEditBufferResult(
                updatedText: text,
                newSelectionUTF16: NSRange(location: 0, length: totalLen),
                didModifyText: false,
                summary: "selected all text"
            )

        case .newLine:
            let updated = ns.replacingCharacters(in: clampedSel, with: "\n")
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: clampedSel.location + 1, length: 0),
                didModifyText: true,
                summary: "inserted new line"
            )

        case .newParagraph:
            let updated = ns.replacingCharacters(in: clampedSel, with: "\n\n")
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: clampedSel.location + 2, length: 0),
                didModifyText: true,
                summary: "inserted new paragraph"
            )

        case .deleteLastWord(let count):
            guard caret > 0 else { return nil }
            let prefix = ns.substring(to: caret)
            let suffix = ns.substring(from: caret)
            var idx = prefix.endIndex
            var removed = 0
            while removed < count && idx > prefix.startIndex {
                // Skip trailing spaces before the word
                while idx > prefix.startIndex && prefix[prefix.index(before: idx)].isWhitespace {
                    idx = prefix.index(before: idx)
                }
                guard idx > prefix.startIndex else { break }
                // Skip non-whitespace word characters
                let wordEnd = idx
                while idx > prefix.startIndex && !prefix[prefix.index(before: idx)].isWhitespace {
                    idx = prefix.index(before: idx)
                }
                if idx < wordEnd {
                    removed += 1
                }
            }
            guard removed > 0 else { return nil }
            // Also trim a single separating space if one remains right before suffix or at end
            var newPrefix = String(prefix[..<idx])
            if suffix.isEmpty {
                while newPrefix.last == " " { newPrefix.removeLast() }
            }
            let updated = newPrefix + suffix
            let newCaret = (newPrefix as NSString).length
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: newCaret, length: 0),
                didModifyText: true,
                summary: removed == 1 ? "deleted last word" : "deleted last \(removed) words"
            )

        case .deleteLastSentence:
            guard caret > 0 else { return nil }
            let prefix = ns.substring(to: caret)
            let suffix = ns.substring(from: caret)
            let trimmedEnd = prefix.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            guard !trimmedEnd.isEmpty else { return nil }
            // Find the previous sentence terminator BEFORE the final punctuation of the last sentence
            var searchEnd = trimmedEnd.endIndex
            if let lastCh = trimmedEnd.last, ".!?\n".contains(lastCh) {
                searchEnd = trimmedEnd.index(before: searchEnd)
            }
            let slice = trimmedEnd[..<searchEnd]
            let newPrefix: String
            if let cut = slice.lastIndex(where: { ".!?\n".contains($0) }) {
                let keepEnd = trimmedEnd.index(after: cut)
                newPrefix = String(trimmedEnd[..<keepEnd])
            } else {
                newPrefix = ""
            }
            let updated: String
            if !newPrefix.isEmpty && !suffix.isEmpty && !newPrefix.hasSuffix("\n") && !suffix.hasPrefix(" ") {
                updated = newPrefix + " " + suffix
            } else {
                updated = newPrefix + suffix
            }
            let newCaret = (newPrefix as NSString).length
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: newCaret, length: 0),
                didModifyText: true,
                summary: "deleted last sentence"
            )

        case .selectPhrase(let target):
            guard let range = findBestRange(of: target, in: ns, nearCaret: caret) else { return nil }
            return TextEditBufferResult(
                updatedText: text,
                newSelectionUTF16: range,
                didModifyText: false,
                summary: "selected \"\(target)\""
            )

        case .replace(let target, let replacement):
            guard let range = findBestRange(of: target, in: ns, nearCaret: caret) else { return nil }
            let matched = ns.substring(with: range)
            let styled = matchInitialCase(replacement: replacement, toMatched: matched)
            let updated = ns.replacingCharacters(in: range, with: styled)
            let repLen = (styled as NSString).length
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: range.location + repLen, length: 0),
                didModifyText: true,
                summary: "replaced \"\(matched)\" with \"\(styled)\""
            )

        case .deletePhrase(let target):
            guard let range = findBestRange(of: target, in: ns, nearCaret: caret) else { return nil }
            var delRange = range
            // Clean up double space left behind after deleting an inline word/phrase
            let hasLeadingSpace = delRange.location > 0
                && ns.substring(with: NSRange(location: delRange.location - 1, length: 1)) == " "
            let afterPos = delRange.location + delRange.length
            let hasTrailingSpace = afterPos < totalLen
                && ns.substring(with: NSRange(location: afterPos, length: 1)) == " "
            if hasLeadingSpace && hasTrailingSpace {
                delRange.length += 1
            } else if hasLeadingSpace && afterPos == totalLen {
                delRange.location -= 1
                delRange.length += 1
            } else if delRange.location == 0 && hasTrailingSpace {
                delRange.length += 1
            }
            let updated = ns.replacingCharacters(in: delRange, with: "")
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: delRange.location, length: 0),
                didModifyText: true,
                summary: "deleted \"\(target)\""
            )

        case .insertBefore(let inserted, let anchor):
            guard let range = findBestRange(of: anchor, in: ns, nearCaret: caret) else { return nil }
            let chunk = inserted.hasSuffix(" ") ? inserted : "\(inserted) "
            let updated = ns.replacingCharacters(in: NSRange(location: range.location, length: 0), with: chunk)
            let newCaret = range.location + (chunk as NSString).length
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: newCaret, length: 0),
                didModifyText: true,
                summary: "inserted \"\(inserted)\" before \"\(anchor)\""
            )

        case .insertAfter(let inserted, let anchor):
            guard let range = findBestRange(of: anchor, in: ns, nearCaret: caret) else { return nil }
            let insertLoc = range.location + range.length
            let chunk = inserted.hasPrefix(" ") ? inserted : " \(inserted)"
            let updated = ns.replacingCharacters(in: NSRange(location: insertLoc, length: 0), with: chunk)
            let newCaret = insertLoc + (chunk as NSString).length
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: newCaret, length: 0),
                didModifyText: true,
                summary: "inserted \"\(inserted)\" after \"\(anchor)\""
            )

        case .capitalize(let target, let allCaps):
            guard let range = findBestRange(of: target, in: ns, nearCaret: caret) else { return nil }
            let matched = ns.substring(with: range)
            let transformed = allCaps ? matched.uppercased() : matched.localizedCapitalized
            let updated = ns.replacingCharacters(in: range, with: transformed)
            return TextEditBufferResult(
                updatedText: updated,
                newSelectionUTF16: NSRange(location: range.location + (transformed as NSString).length, length: 0),
                didModifyText: true,
                summary: "capitalized \"\(transformed)\""
            )
        }
    }

    // MARK: - Helpers

    private static func splitTwoArgument(
        _ text: String,
        prefixes: [String],
        separators: [String]
    ) -> (first: String, second: String)? {
        let low = text.lowercased()
        for prefix in prefixes where low.hasPrefix(prefix) {
            let body = String(text.dropFirst(prefix.count))
            let bodyLow = body.lowercased()
            for sep in separators {
                // Use the last separator occurrence so phrases like "change go to work to stay home" split cleanly
                if let range = bodyLow.range(of: sep, options: .backwards) {
                    let first = stripWrappingQuotes(String(body[..<range.lowerBound]))
                    let second = stripWrappingQuotes(String(body[range.upperBound...]))
                    if !first.isEmpty && !second.isEmpty && first.count <= 80 && second.count <= 120 {
                        return (first, second)
                    }
                }
            }
        }
        return nil
    }

    private static func stripWrappingQuotes(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")), s.count >= 2 {
            s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    /// Finds the best case-insensitive match for `needle` in `haystack`, preferring whole-word matches
    /// closest to (and ideally just before) `caret`!
    private static func findBestRange(of needle: String, in haystack: NSString, nearCaret caret: Int) -> NSRange? {
        guard !needle.isEmpty, haystack.length > 0 else { return nil }
        var wholeWordMatches: [NSRange] = []
        var anyMatches: [NSRange] = []
        var searchLoc = 0
        while searchLoc < haystack.length {
            let r = haystack.range(
                of: needle,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: NSRange(location: searchLoc, length: haystack.length - searchLoc)
            )
            if r.location == NSNotFound { break }
            anyMatches.append(r)
            if isWordBounded(r, in: haystack) {
                wholeWordMatches.append(r)
            }
            searchLoc = r.location + max(1, r.length)
        }
        let pool = wholeWordMatches.isEmpty ? anyMatches : wholeWordMatches
        guard !pool.isEmpty else { return nil }
        // Prefer the most recent match at or before the caret; otherwise the closest match after the caret.
        if let before = pool.last(where: { $0.location + $0.length <= caret }) {
            return before
        }
        return pool.min { abs($0.location - caret) < abs($1.location - caret) }
    }

    private static func isWordBounded(_ range: NSRange, in haystack: NSString) -> Bool {
        func isWordChar(_ ch: unichar) -> Bool {
            guard let scalar = UnicodeScalar(ch) else { return false }
            return CharacterSet.alphanumerics.contains(scalar) || scalar == "_"
        }
        if range.location > 0 && isWordChar(haystack.character(at: range.location - 1)) {
            return false
        }
        let end = range.location + range.length
        if end < haystack.length && isWordChar(haystack.character(at: end)) {
            return false
        }
        return true
    }

    private static func matchInitialCase(replacement: String, toMatched matched: String) -> String {
        guard let firstMatch = matched.first, let firstRep = replacement.first else { return replacement }
        if matched == matched.uppercased() && matched.count >= 2 && matched.contains(where: \.isLetter) {
            return replacement.uppercased()
        }
        if firstMatch.isUppercase && firstRep.isLowercase {
            return String(firstRep).uppercased() + replacement.dropFirst()
        }
        return replacement
    }
}
