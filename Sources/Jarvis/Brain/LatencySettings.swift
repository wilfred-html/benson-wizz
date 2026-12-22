import Foundation

/// The "send less when it is safe" rules. They used to be switches under Model & Keys > Show advanced; each is
/// always on now (see `AutomaticBehaviour.swift`). Kept as one place nonisolated prompt code can read.
public enum LatencySettings {
    /// First turn of "open <site or app> and ..." goes without a screenshot of the screen it is about to leave.
    public static let skipNavigationScreenshot = true

    /// A new command drops the screenshots of earlier commands from the history (their text stays).
    public static let dropEarlierCommandScreenshots = true

    /// Long accessibility lists are cut to the elements most relevant to the command.
    public static let trimAccessibilityList = true
}

/// Picks which accessibility elements a long list shows the model. Elements keep their captured ids (the
/// executor can still target any captured element), the list keeps its on-screen order, and the focused
/// element and every element the command names by its label are always shown.
public enum AXPromptTrim {
    /// Most elements listed with a screenshot attached, and without one (the list is then the only map).
    public static let capWithScreenshot = 40
    public static let capWithoutScreenshot = 64
    /// A list is only trimmed when it is this much longer than the cap, so short lists are never touched.
    public static let slack = 8

    public static func cap(hasScreenshot: Bool) -> Int {
        hasScreenshot ? capWithScreenshot : capWithoutScreenshot
    }

    /// How many elements `select` keeps out of `total` (before always-kept extras).
    public static func shownCount(total: Int, hasScreenshot: Bool) -> Int {
        let c = cap(hasScreenshot: hasScreenshot)
        return total > c + slack ? c : total
    }

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXSearchField", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXTab", "AXComboBox", "AXSlider", "AXMenuItem", "AXSecureTextField",
        "AXDisclosureTriangle", "AXIncrementor", "AXSwitch", "AXToggle"
    ]

    private static let stopWords: Set<String> = [
        "the", "and", "then", "open", "click", "press", "tap", "please", "with", "for", "into", "from", "this",
        "that", "can", "you", "could", "would", "button", "link", "field", "box", "menu", "tab", "page", "app",
        "go", "to", "on", "in", "of", "a", "an", "my", "me", "it", "is", "are", "what", "show", "find", "type",
        "select", "choose", "hit", "now", "just", "also", "benson", "jarvis"
    ]

    static func words(_ text: String) -> [String] {
        text.lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    /// True when `title` (two or more characters) appears in `command` as whole words.
    static func commandNames(_ title: String, commandWords: [String]) -> Bool {
        let t = words(title)
        guard !t.isEmpty, t.joined().count >= 2, t.count <= commandWords.count else { return false }
        for start in 0...(commandWords.count - t.count) where Array(commandWords[start..<(start + t.count)]) == t {
            return true
        }
        return false
    }

    /// Elements to list, in captured order. Returns `elements` unchanged when the list is short enough.
    public static func select(
        _ elements: [AXNodeSnapshot],
        command: String?,
        hasScreenshot: Bool,
        visibleBounds: CGRect?
    ) -> [AXNodeSnapshot] {
        let c = cap(hasScreenshot: hasScreenshot)
        guard elements.count > c + slack else { return elements }
        let commandWords = words(command ?? "")
        let keywords = Set(commandWords.filter { $0.count >= 3 && !stopWords.contains($0) })

        var mustKeep = Set<Int>()
        var scored: [(index: Int, score: Int)] = []
        for (i, el) in elements.enumerated() {
            var score = 0
            let label = el.title.isEmpty ? (el.value ?? "") : el.title
            if el.isFocused { mustKeep.insert(i) }
            if !label.isEmpty, commandNames(label, commandWords: commandWords) {
                mustKeep.insert(i)
            }
            let labelWords = Set(words(label + " " + (el.value ?? "")))
            score += 12 * labelWords.intersection(keywords).count
            if interactiveRoles.contains(el.role) { score += 8 }
            if !label.isEmpty { score += 3 }
            if el.isEnabled == false { score -= 3 }
            if el.w <= 0 || el.h <= 0 { score -= 20 }
            if let bounds = visibleBounds, bounds.width > 0, bounds.height > 0, !bounds.contains(el.center) {
                score -= 20
            }
            scored.append((i, score))
        }
        let ranked = scored.sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        var keep = mustKeep
        for entry in ranked where keep.count < max(c, mustKeep.count) {
            keep.insert(entry.index)
        }
        return elements.enumerated().filter { keep.contains($0.offset) }.map(\.element)
    }
}
