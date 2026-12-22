import CoreGraphics
import Foundation

/// Semantic snapshot of the UI state for cycle detection and progress verification.
/// Immune to minor visual jitter (compares `screenHash` with <= 2-bit Hamming tolerance)
/// and captures semantic deltas across apps, windows, browser URLs, and focused controls.
public struct StateFingerprint: Sendable, Equatable, Hashable {
    public let bundleID: String
    public let windowTitle: String
    public let url: String
    public let focusedRoleTitle: String
    public let screenHash: UInt64

    public init(
        bundleID: String,
        windowTitle: String,
        url: String = "",
        focusedRoleTitle: String = "",
        screenHash: UInt64 = 0
    ) {
        self.bundleID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        self.windowTitle = Self.normalizeText(windowTitle, maxLength: 80)
        self.url = Self.normalizeURL(url)
        self.focusedRoleTitle = Self.normalizeText(focusedRoleTitle, maxLength: 60)
        self.screenHash = screenHash
    }

    /// Stable string key for semantic state identity (excluding noisy pixel hash).
    public var semanticKey: String {
        "\(bundleID)|\(windowTitle)|\(url)|\(focusedRoleTitle)"
    }

    /// Stable compact key including coarse screen hash for ledger visit tracking.
    public var compactKey: String {
        "\(semanticKey)|\(String(screenHash, radix: 16))"
    }

    /// True when two fingerprints represent the same UI state (same semantic identity and
    /// matching screen hash within 2-bit Hamming tolerance when both hashes are non-zero).
    public func matches(_ other: StateFingerprint) -> Bool {
        guard bundleID == other.bundleID,
              windowTitle == other.windowTitle,
              url == other.url,
              focusedRoleTitle == other.focusedRoleTitle else {
            return false
        }
        if screenHash != 0 && other.screenHash != 0 {
            return (screenHash ^ other.screenHash).nonzeroBitCount <= 2
        }
        return true
    }

    /// True when there is a meaningful observable state delta from `previous`.
    public func hasDelta(from previous: StateFingerprint) -> Bool {
        !matches(previous)
    }

    public static func normalizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let comps = URLComponents(string: trimmed), let host = comps.host?.lowercased(), !host.isEmpty {
            let path = comps.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            return path.isEmpty ? host : "\(host)/\(path)"
        }
        return trimmed.lowercased().prefix(100).description
    }

    private static func normalizeText(_ raw: String, maxLength: Int) -> String {
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
        return collapsed.count > maxLength ? String(collapsed.prefix(maxLength)) : collapsed
    }
}

/// True state-graph loop detector and cycle breaker.
///
/// Tracks `(StateFingerprint, semanticActionSignature)` transitions over a rolling 12-turn window:
/// - Immune to AX element ID renumbering (normalizes actions by resolved role+label, `press` label, URL host+path).
/// - Hard-blocks repeating an exact previously-failed `(state, action)`.
/// - Detects 1-, 2-, 3-, and 4-step cycles over the last 12 turns.
/// - Escalates modality / deep model on the 1st stagnant recurrence and halts cleanly to ask the user
///   after 2 stagnant recovery cycles instead of looping 30–60 turns.
/// - Tracks genuine screen/URL/AX state deltas so `TurnBudgetPolicy` cannot be fooled by varied `progress` strings.
public struct LoopBreaker: Sendable {
    public struct Transition: Sendable, Equatable {
        public let turn: Int
        public let preState: StateFingerprint
        public let actionSignature: String
        public let failed: Bool
        public let stateChanged: Bool

        public init(
            turn: Int,
            preState: StateFingerprint,
            actionSignature: String,
            failed: Bool,
            stateChanged: Bool
        ) {
            self.turn = turn
            self.preState = preState
            self.actionSignature = actionSignature
            self.failed = failed
            self.stateChanged = stateChanged
        }
    }

    public enum Decision: Sendable, Equatable {
        case ok
        case hardBlockFailedRepeat(hint: String)
        case escalateCycle(cycleLength: Int, recoveryCount: Int, hint: String)
        case haltAndAskUser(reply: String)
    }

    public static let historyWindow = 12
    public static let maxCyclePeriod = 4
    public static let maxStagnantRecoveryCycles = 2

    public private(set) var transitions: [Transition] = []
    public private(set) var stagnantRecoveryCycles: Int = 0
    private var failedPairs: [(state: StateFingerprint, actionSignature: String, reason: String)] = []
    private var recentDeltaFlags: [Bool] = []

    public init() {}

    /// Builds a semantic action signature immune to AX ID renumbering.
    /// Pass `resolvedLabels` (mapping `ax_id -> "Role:Label"`) when known from the current snapshot.
    public static func semanticActionSignature(
        for actions: [ActionStep],
        resolvedLabels: [Int: String] = [:]
    ) -> String {
        guard !actions.isEmpty else { return "" }
        return actions.map { a in
            switch a.op {
            case "press":
                let role = (a.role ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let label = (a.label ?? a.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let near = (a.near ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return "press:\(role):\(label):\(near)"
            case "ax_press":
                if let id = a.id, let resolved = resolvedLabels[id], !resolved.isEmpty {
                    return "ax_press:\(resolved.lowercased())"
                }
                if let label = a.label, !label.isEmpty {
                    return "ax_press:\(label.lowercased())"
                }
                return "ax_press:#\(a.id ?? -1)"
            case "click", "double_click", "right_click", "hover":
                if let id = a.id, let resolved = resolvedLabels[id], !resolved.isEmpty {
                    return "\(a.op):\(resolved.lowercased())"
                }
                if let label = a.label, !label.isEmpty {
                    return "\(a.op):label:\(label.lowercased())"
                }
                let qx = Int(((a.x ?? 0) / 20.0).rounded())
                let qy = Int(((a.y ?? 0) / 20.0).rounded())
                return "\(a.op):\(qx),\(qy)"
            case "open_url":
                return "open_url:\(StateFingerprint.normalizeURL(a.url ?? a.target ?? ""))"
            case "open_app":
                return "open_app:\((a.target ?? a.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            case "type_text", "ax_set_value", "replace_selection":
                let norm = (a.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(48)
                return "\(a.op):\(norm)"
            case "key":
                return "key:\((a.key ?? "").lowercased())"
            case "hotkey":
                return "hotkey:\((a.keys ?? []).map { $0.lowercased() }.joined(separator: "+"))"
            case "scroll":
                let dir = (a.dy ?? -1) < 0 ? "down" : "up"
                return "scroll:\(dir)"
            case "ocr_click":
                return "ocr_click:\((a.target ?? a.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            case "web_search":
                return "web_search:\((a.query ?? a.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased().prefix(60))"
            default:
                let arg = (a.label ?? a.target ?? a.path ?? a.url ?? a.command ?? a.text ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                    .prefix(40)
                return "\(a.op):\(arg)"
            }
        }.joined(separator: "|")
    }

    /// True if this exact `(state, actionSignature)` already failed earlier in the task.
    public func failedReasonIfExactRepeat(state: StateFingerprint, actionSignature: String) -> String? {
        guard !actionSignature.isEmpty else { return nil }
        return failedPairs.last(where: { $0.actionSignature == actionSignature && $0.state.matches(state) })?.reason
    }

    /// Records a completed turn transition and decides whether execution is progressing, repeating a
    /// failed `(state, action)`, trapped in a 1–4 step cycle, or stagnant past recovery budget.
    public mutating func recordTurn(
        turn: Int,
        preState: StateFingerprint,
        postState: StateFingerprint?,
        actionSignature: String,
        failed: Bool,
        failureReason: String? = nil
    ) -> Decision {
        guard !actionSignature.isEmpty else { return .ok }

        let stateChanged = postState.map { $0.hasDelta(from: preState) } ?? false
        recentDeltaFlags.append(stateChanged && !failed)
        if recentDeltaFlags.count > Self.historyWindow {
            recentDeltaFlags.removeFirst(recentDeltaFlags.count - Self.historyWindow)
        }

        let alreadyFailedSame = failedReasonIfExactRepeat(state: preState, actionSignature: actionSignature)
        if failed {
            failedPairs.append((state: preState, actionSignature: actionSignature, reason: failureReason ?? "failed previously"))
            if failedPairs.count > 24 {
                failedPairs.removeFirst(failedPairs.count - 24)
            }
        }

        let transition = Transition(
            turn: turn,
            preState: preState,
            actionSignature: actionSignature,
            failed: failed,
            stateChanged: stateChanged
        )
        transitions.append(transition)
        if transitions.count > Self.historyWindow {
            transitions.removeFirst(transitions.count - Self.historyWindow)
        }

        // Check if repeating an exact already-failed (state, action)
        if alreadyFailedSame != nil {
            stagnantRecoveryCycles += 1
            if stagnantRecoveryCycles >= Self.maxStagnantRecoveryCycles {
                return .haltAndAskUser(reply: Self.haltMessage(detail: "the same step kept failing on this screen"))
            }
            return .hardBlockFailedRepeat(
                // The earlier error quotes the screen, so it stays in the untrusted block; this hint is trusted.
                hint: "HARD BLOCK: You just repeated a previously failed action (\(actionSignature)) on the exact same screen. Switch to a completely different approach (keyboard shortcut, direct URL, native tool, or ask the user); do NOT repeat it."
            )
        }

        // Check for 1-, 2-, 3-, or 4-step cycles over the rolling 12-turn window
        if let period = detectCyclePeriod() {
            stagnantRecoveryCycles += 1
            if stagnantRecoveryCycles >= Self.maxStagnantRecoveryCycles {
                return .haltAndAskUser(reply: Self.haltMessage(detail: period == 1
                    ? "I kept doing the same step without getting anywhere"
                    : "I kept going around the same \(period) steps without getting anywhere"))
            }
            let cycleDesc = period == 1 ? "the same step" : "a \(period)-step loop"
            return .escalateCycle(
                cycleLength: period,
                recoveryCount: stagnantRecoveryCycles,
                hint: "LOOP DETECTED: You are repeating \(cycleDesc) without advancing state. Escalating reasoning: switch modality now (use keyboard shortcuts, `press` by label, direct URL/tool, or scroll/zoom) or stop and ask the user if blocked."
            )
        }

        // Genuine forward progress into a new unseen state resets stagnant recovery count
        if stateChanged && !failed {
            let revisited = transitions.dropLast().contains { $0.preState.matches(postState ?? preState) }
            if !revisited {
                stagnantRecoveryCycles = 0
            }
        }

        return .ok
    }

    /// Detects a 1-, 2-, 3-, or 4-step cycle at the tail of `transitions`.
    /// For period 1 (single-step repeat), requires 2 consecutive identical `(state, action)` turns
    /// (or 2 identical actions when neither changed state).
    /// For periods 2..4, requires two complete back-to-back matching cycles where both the action
    /// signature and preState match across cycles.
    public func detectCyclePeriod() -> Int? {
        let count = transitions.count
        // Period 1: last 2 turns executed identical action in matching state (with no forward state escape)
        if count >= 2 {
            let a = transitions[count - 2]
            let b = transitions[count - 1]
            if a.actionSignature == b.actionSignature && a.preState.matches(b.preState) && (!a.stateChanged || !b.stateChanged) {
                return 1
            }
        }
        // Periods 2, 3, 4: last 2*p transitions repeat the same (state, action) cycle
        for period in 2...Self.maxCyclePeriod {
            guard count >= period * 2 else { continue }
            var matched = true
            for offset in 0..<period {
                let first = transitions[count - 2 * period + offset]
                let second = transitions[count - period + offset]
                if first.actionSignature != second.actionSignature || !first.preState.matches(second.preState) {
                    matched = false
                    break
                }
            }
            if matched { return period }
        }
        return nil
    }

    /// True if at least one turn in the recent window produced an actual observable state delta
    /// (screen hash, URL, window title, focused element, or app change) without failing.
    public func hasRecentStateDelta(window: Int = TurnBudgetPolicy.progressWindow) -> Bool {
        recentDeltaFlags.suffix(window).contains(true)
    }

    /// Reconciles the previous turn's transition against the fresh next-turn `preState` snapshot so
    /// asynchronous DOM/window/focus updates that settled after the turn ended still register a real state delta.
    public mutating func reconcileNextTurnState(_ observed: StateFingerprint) {
        guard let last = transitions.last, !last.stateChanged else { return }
        if observed.hasDelta(from: last.preState) {
            transitions[transitions.count - 1] = Transition(
                turn: last.turn,
                preState: last.preState,
                actionSignature: last.actionSignature,
                failed: last.failed,
                stateChanged: true
            )
            if !recentDeltaFlags.isEmpty && !last.failed {
                recentDeltaFlags[recentDeltaFlags.count - 1] = true
            }
        }
    }

    /// Count of recent turns with real observable state deltas (for TurnBudgetPolicy).
    public func recentStateDeltaCount(window: Int = TurnBudgetPolicy.progressWindow) -> Int {
        recentDeltaFlags.suffix(window).filter { $0 }.count
    }

    /// The line Benson shows when it gives up on a loop: what happened, in plain words, and a question.
    static func haltMessage(detail: String) -> String {
        "I stopped: \(detail). What should I try instead?"
    }
}
