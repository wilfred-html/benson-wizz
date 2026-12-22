import CoreGraphics
import Foundation

/// One numbered visual badge rendered over an on-screen element for zero-LLM voice selection (`[1] [2] [3]`).
public struct ElementHint: Sendable, Equatable, Identifiable {
    public let number: Int
    public let nodeID: Int?
    public let label: String
    public let role: String
    public let rect: CGRect

    public var id: Int { number }
    public var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }

    public init(number: Int, nodeID: Int? = nil, label: String, role: String = "", rect: CGRect) {
        self.number = number
        self.nodeID = nodeID
        self.label = label
        self.role = role
        self.rect = rect
    }
}

/// Manages active `[1] [2] [3]` visual disambiguation badges and on-demand `"show numbers"` element hints.
@MainActor
public final class ElementHintSession: ObservableObject {
    public static let shared = ElementHintSession()

    public enum Mode: Sendable, Equatable {
        case inactive
        case disambiguation(query: String)
        case onDemandNumbers
    }

    public enum HintCommand: Sendable, Equatable {
        case select(Int)
        case drag(from: Int, to: Int)
        case dismiss
    }

    public enum OverlayTrigger: Sendable, Equatable {
        case showNumbers
        case hideNumbers
    }

    @Published public private(set) var activeHints: [ElementHint] = []
    @Published public private(set) var mode: Mode = .inactive
    private var autoDismissTask: Task<Void, Never>?

    public var isActive: Bool { !activeHints.isEmpty && mode != .inactive }

    private init() {}

    /// Displays 2–8 disambiguation badges (`[1] [2] ...`) for ambiguous `"click <label>"` matches.
    public func presentDisambiguation(query: String, candidates: [AXNodeSnapshot], autoDismissSeconds: TimeInterval = 18) {
        let hints: [ElementHint] = candidates.prefix(8).enumerated().map { idx, node in
            ElementHint(
                number: idx + 1,
                nodeID: node.id,
                label: node.title,
                role: node.role,
                rect: CGRect(x: node.x, y: node.y, width: max(12, node.w), height: max(12, node.h))
            )
        }
        guard !hints.isEmpty else {
            dismiss()
            return
        }
        activeHints = hints
        mode = .disambiguation(query: query)
        scheduleAutoDismiss(after: autoDismissSeconds)
    }

    /// Displays on-demand numbered badges over all visible clickable DOM/AX elements (`"show numbers"`).
    public func presentOnDemandNumbers(elements: [AXNodeSnapshot], maxCount: Int = 45, autoDismissSeconds: TimeInterval = 45) {
        let clickable = elements.filter { el in
            el.w >= 8 && el.h >= 8 && el.isEnabled != false
                && (TargetResolver.isInteractive(role: el.role) || !el.title.isEmpty)
        }
        let sorted = clickable.sorted { a, b in
            if abs(a.y - b.y) > 14 { return a.y < b.y }
            return a.x < b.x
        }
        var kept: [AXNodeSnapshot] = []
        for el in sorted {
            guard kept.count < maxCount else { break }
            let c = el.center
            // Avoid stacking unreadable badges within 14 pt of an already-numbered control.
            if kept.contains(where: { hypot($0.center.x - c.x, $0.center.y - c.y) < 14 }) {
                continue
            }
            kept.append(el)
        }
        let hints = kept.enumerated().map { idx, node in
            ElementHint(
                number: idx + 1,
                nodeID: node.id,
                label: node.title,
                role: node.role,
                rect: CGRect(x: node.x, y: node.y, width: node.w, height: node.h)
            )
        }
        guard !hints.isEmpty else {
            dismiss()
            return
        }
        activeHints = hints
        mode = .onDemandNumbers
        scheduleAutoDismiss(after: autoDismissSeconds)
    }

    public func hint(forNumber number: Int) -> ElementHint? {
        activeHints.first(where: { $0.number == number })
    }

    public func dismiss() {
        autoDismissTask?.cancel()
        autoDismissTask = nil
        if !activeHints.isEmpty { activeHints = [] }
        if mode != .inactive { mode = .inactive }
    }

    private func scheduleAutoDismiss(after seconds: TimeInterval) {
        autoDismissTask?.cancel()
        guard seconds > 0 else { return }
        autoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    // MARK: - Pure Voice Parsers (Unit-Testable)

    private nonisolated static let spokenNumbers: [String: Int] = [
        "1": 1, "one": 1, "first": 1, "1st": 1,
        "2": 2, "two": 2, "second": 2, "2nd": 2, "to": 2, "too": 2,
        "3": 3, "three": 3, "third": 3, "3rd": 3,
        "4": 4, "four": 4, "fourth": 4, "4th": 4, "for": 4,
        "5": 5, "five": 5, "fifth": 5, "5th": 5,
        "6": 6, "six": 6, "sixth": 6, "6th": 6,
        "7": 7, "seven": 7, "seventh": 7, "7th": 7,
        "8": 8, "eight": 8, "eighth": 8, "8th": 8,
        "9": 9, "nine": 9, "ninth": 9, "9th": 9,
        "10": 10, "ten": 10, "tenth": 10,
        "11": 11, "eleven": 11, "12": 12, "twelve": 12,
        "13": 13, "thirteen": 13, "14": 14, "fourteen": 14,
        "15": 15, "fifteen": 15, "16": 16, "sixteen": 16,
        "17": 17, "seventeen": 17, "18": 18, "eighteen": 18,
        "19": 19, "nineteen": 19, "20": 20, "twenty": 20
    ]

    private nonisolated static func parseNumberToken(_ raw: String, allowHomophones: Bool) -> Int? {
        let clean = raw.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "#.!?")))
            .lowercased()
        if let n = Int(clean) { return n }
        if !allowHomophones && (clean == "to" || clean == "too" || clean == "for") {
            return nil
        }
        return spokenNumbers[clean]
    }

    /// Parses `"show numbers"` / `"numbers"` / `"hide numbers"`.
    public nonisolated static func parseOverlayTrigger(_ raw: String) -> OverlayTrigger? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.trimmingCharacters(in: trim).lowercased()
        let showSet: Set<String> = [
            "show numbers", "numbers", "show element numbers", "number the screen",
            "show hints", "show number badges", "element numbers"
        ]
        if showSet.contains(low) { return .showNumbers }
        let hideSet: Set<String> = [
            "hide numbers", "clear numbers", "remove numbers", "close numbers",
            "hide hints", "dismiss numbers", "turn off numbers"
        ]
        if hideSet.contains(low) { return .hideNumbers }
        return nil
    }

    /// Parses a voice utterance while numbered badges are visible on screen (`"2"`, `"click 7"`, `"drag 4 to 9"`, `"cancel"`).
    public nonisolated static func parseVoiceSelection(
        _ raw: String,
        maxNumber: Int,
        mode: Mode
    ) -> HintCommand? {
        guard maxNumber > 0, mode != .inactive else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:"))
        let low = raw.trimmingCharacters(in: trim).lowercased()
        guard !low.isEmpty else { return nil }

        let dismissWords: Set<String> = [
            "cancel", "never mind", "nevermind", "dismiss", "hide numbers", "clear numbers", "none", "stop"
        ]
        if dismissWords.contains(low) {
            return .dismiss
        }

        // "drag 4 to 9" / "drag number 4 to number 9"
        if low.hasPrefix("drag ") {
            let body = String(low.dropFirst(5))
            if let toRange = body.range(of: " to ") {
                let left = String(body[..<toRange.lowerBound])
                    .replacingOccurrences(of: "number ", with: "")
                    .trimmingCharacters(in: .whitespaces)
                let right = String(body[toRange.upperBound...])
                    .replacingOccurrences(of: "number ", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let from = parseNumberToken(left, allowHomophones: false),
                   let to = parseNumberToken(right, allowHomophones: false),
                   from >= 1, from <= maxNumber, to >= 1, to <= maxNumber, from != to {
                    return .drag(from: from, to: to)
                }
            }
        }

        // Explicit action prefixes ("click 7", "press 3", "number 2", "pick 1", "choose the second one")
        var work = low
        var hadPrefix = false
        for prefix in ["click number ", "press number ", "tap number ", "select number ", "pick number ",
                       "click ", "press ", "tap ", "select ", "pick ", "choose ", "number ", "the "] {
            if work.hasPrefix(prefix) {
                work = String(work.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                hadPrefix = true
                break
            }
        }
        if work.hasSuffix(" one") {
            work = String(work.dropLast(4)).trimmingCharacters(in: .whitespaces)
            hadPrefix = true
        }

        let isDisambiguation: Bool = {
            if case .disambiguation = mode { return true }
            return false
        }()
        if let n = parseNumberToken(work, allowHomophones: isDisambiguation || hadPrefix),
           n >= 1, n <= maxNumber {
            return .select(n)
        }
        return nil
    }
}
