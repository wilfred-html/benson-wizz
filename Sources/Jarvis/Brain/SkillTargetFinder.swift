import CoreGraphics
import Foundation

/// What a skill's step acts on: a button, link or field by its name.
public struct SkillTarget: Sendable, Equatable {
    /// Nil means "the text box": a window's only field, which had no name when the skill was made.
    public var label: String?
    public var role: String?
    public var near: String?

    public init(label: String?, role: String? = nil, near: String? = nil) {
        self.label = label
        self.role = role
        self.near = near
    }
}

public enum SkillSighting: Sendable {
    case found(AXNodeSnapshot)
    /// Only as text in the picture of the screen, in apps that name nothing.
    case onScreen(String)
    /// It is there but greyed out.
    case notReady
    case several(Int)
    case missing
}

/// Finds a skill's target on the screen by its name, and only by its name: "Save" is never satisfied by "Save as
/// template". When the name is gone, the planner looks at the screen instead of Benson guessing.
public enum SkillTargetFinder {
    public static func find(_ target: SkillTarget, in elements: [AXNodeSnapshot], anchors: [AXNodeSnapshot] = []) -> SkillSighting {
        let visible = elements.filter { $0.w > 0 && $0.h > 0 }
        var hits: [AXNodeSnapshot]
        if let label = target.label {
            hits = visible.filter { same(label, $0) }
            if hits.isEmpty { hits = visible.filter { sameWithoutCounts(label, $0) } }
        } else {
            hits = visible.filter { SkillStepBuilder.isField($0.role) }
            if hits.count > 1, let focused = hits.first(where: \.isFocused) { hits = [focused] }
        }
        guard !hits.isEmpty else { return .missing }
        if let role = target.role, role != "text" {
            let alike = hits.filter { sameKind(role, $0.role) }
            if !alike.isEmpty { hits = alike }
        }
        hits = withoutNested(hits)
        let ready = hits.filter { $0.isEnabled != false }
        if ready.isEmpty { return .notReady }
        if ready.count == 1 { return .found(ready[0]) }
        guard let near = target.near, let label = target.label else { return .several(ready.count) }
        // Several with that name: the one next to what it was next to before.
        let name = ready[0].title.isEmpty ? label : ready[0].title
        let ranked = TargetResolver.rankedMatches(label: name, near: near, in: ready, anchors: anchors + visible)
        if ranked.count > 1, ranked[0].score > ranked[1].score { return .found(ranked[0].node) }
        return .several(ready.count)
    }

    static func plain(_ text: String) -> String {
        text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " .:\u{2026}*"))
    }

    /// A field without a title is known by its placeholder.
    private static func name(of node: AXNodeSnapshot) -> String {
        node.title.isEmpty || node.title == "(unlabeled)" ? (node.value ?? "") : node.title
    }

    private static func same(_ label: String, _ node: AXNodeSnapshot) -> Bool {
        let want = plain(label)
        return !want.isEmpty && plain(name(of: node)) == want
    }

    private static func sameWithoutCounts(_ label: String, _ node: AXNodeSnapshot) -> Bool {
        let want = withoutCounts(plain(label))
        return want.contains(where: \.isLetter) && withoutCounts(plain(name(of: node))) == want
    }

    private static let counted: Set<String> = [
        "unread", "new", "notifications", "notification", "messages", "message", "items", "item", "updates", "pending", "emails", "email"
    ]

    /// "Inbox (3)" and "Inbox, 5 unread" are both "inbox". "July 5" stays "july 5".
    static func withoutCounts(_ text: String) -> String {
        var out = ""
        var inside: String? = nil
        for c in text {
            if inside == nil, c == "(" || c == "[" { inside = ""; continue }
            if let held = inside, c == ")" || c == "]" {
                if !held.allSatisfy({ $0.isNumber || "+,.k".contains($0) }) { out += "(\(held))" }
                inside = nil
                continue
            }
            if inside != nil { inside?.append(c) } else { out.append(c) }
        }
        out += inside ?? ""
        var words = out.split { $0.isWhitespace || $0 == "," }.map(String.init)
        var i = 0
        while i + 1 < words.count {
            if words[i].allSatisfy({ $0.isNumber || $0 == "+" }), counted.contains(words[i + 1]) { words.removeSubrange(i...(i + 1)) } else { i += 1 }
        }
        return words.joined(separator: " ")
    }

    private static let kinds: [Set<String>] = [
        ["button", "popupbutton", "menubutton", "toolbarbutton", "link", "disclosuretriangle"],
        ["textfield", "textarea", "searchfield", "combobox", "securetextfield", "field", "input"],
        ["checkbox", "switch", "radiobutton", "toggle"],
        ["tab", "tabbutton", "radiobutton"],
        ["menuitem", "menubaritem", "menubutton"],
        ["row", "cell", "statictext", "text", "group"]
    ]

    static func sameKind(_ a: String, _ b: String) -> Bool {
        let x = TargetResolver.normalizedRole(a), y = TargetResolver.normalizedRole(b)
        return x == y || kinds.contains { $0.contains(x) && $0.contains(y) }
    }

    /// A button inside a link of the same name is one thing, not two.
    private static func withoutNested(_ nodes: [AXNodeSnapshot]) -> [AXNodeSnapshot] {
        guard nodes.count > 1 else { return nodes }
        var kept: [AXNodeSnapshot] = []
        for node in nodes.sorted(by: { $0.w * $0.h < $1.w * $1.h }) {
            let rect = CGRect(x: node.x, y: node.y, width: node.w, height: node.h).insetBy(dx: -2, dy: -2)
            if kept.contains(where: { rect.contains(CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h)) }) { continue }
            kept.append(node)
        }
        return kept
    }

    /// What tells same-named elements apart: their row or section, else a label right beside the one that was hit.
    /// Nil when nothing does.
    public static func neighbour(of node: AXNodeSnapshot, in elements: [AXNodeSnapshot], anchors: [AXNodeSnapshot]) -> String? {
        func works(_ near: String) -> Bool {
            guard case .found(let hit) = find(SkillTarget(label: name(of: node), role: node.role, near: near), in: elements, anchors: anchors) else { return false }
            return hit.id == node.id
        }
        if let context = node.context, !context.isEmpty, works(context) { return context }
        let center = node.center
        let close = anchors.filter { !$0.title.isEmpty && $0.title.count <= 80 }
            .sorted { hypot($0.center.x - center.x, ($0.center.y - center.y) * 3) < hypot($1.center.x - center.x, ($1.center.y - center.y) * 3) }
        return close.prefix(6).map(\.title).first(where: works)
    }
}
