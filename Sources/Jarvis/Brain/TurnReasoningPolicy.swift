import Foundation

/// Pure rules for how much reasoning a turn gets on Anthropic models (testable without the network).
///
/// Routine turns keep the forced `execute_batch` call at low effort, which is the fastest path. Forcing the
/// tool also skips thinking on Haiku 5.5, so a stuck or hard turn switches to `tool_choice: auto`, which lets
/// adaptive thinking run, and raises effort with a per-message `output_config` instead of the top-level value,
/// which keeps the cached prefix intact. Models that reject a forced tool call always get `auto`.
public enum TurnReasoningPolicy {
    /// Beta header for per-message effort (an effort-only `system` message inside `messages`).
    public static let perMessageEffortBeta = "mid-conversation-output-config-2026-07-01"

    /// Models documented to return 400 for `tool_choice` of type `tool` or `any`.
    public static func rejectsForcedToolChoice(modelID: String) -> Bool {
        let m = modelID.lowercased()
        let families = [
            "sonnet-5-5", "sonnet-5.5", "sonnet-5-6", "sonnet-5.6",
            "opus-5-5", "opus-5.5", "opus-5-6", "opus-5.6",
            "fable-5-1", "fable-5.1", "fable-5-2", "fable-5.2",
            "mythos-5-1", "mythos-5.1", "mythos-5-2", "mythos-5.2"
        ]
        return families.contains { m.contains($0) }
    }

    /// Models documented to accept a per-message `output_config.effort`.
    public static func supportsPerMessageEffort(modelID: String) -> Bool {
        let m = modelID.lowercased()
        let families = [
            "haiku-5-5", "haiku-5.5",
            "sonnet-5-5", "sonnet-5.5", "sonnet-5-6", "sonnet-5.6",
            "opus-5-5", "opus-5.5", "opus-5-6", "opus-5.6",
            "fable-5-1", "fable-5.1", "fable-5-2", "fable-5.2",
            "mythos-5-1", "mythos-5.1", "mythos-5-2", "mythos-5.2"
        ]
        if families.contains(where: { m.contains($0) }) { return true }
        // Claude Opus 5 (Opus 5.5 is handled above; 4.x models do not support it).
        return m.hasSuffix("opus-5")
    }

    private static let effortOrder = ["low", "medium", "high", "xhigh", "max"]

    public static func effortRank(_ token: String) -> Int {
        effortOrder.firstIndex(of: token.lowercased()) ?? 0
    }

    /// Effort levels where a forced tool call would throw away thinking the user asked for (Medium and up).
    /// Low stays forced: that is the fast routine path.
    public static func effortAllowsThinking(_ token: String) -> Bool {
        effortRank(token) >= effortRank("medium")
    }

    /// `max_tokens` for one request. Thinking counts toward the limit, so a turn where thinking can run
    /// gets room for it; forced-tool turns never think and keep the small fast budget.
    public static func anthropicMaxTokens(effort: String, thinkingPossible: Bool) -> Int {
        let rank = effortRank(effort)
        guard thinkingPossible else {
            return rank >= effortRank("high") ? 4096 : 2048
        }
        switch rank {
        case 0: return 4096
        case 1: return 8192
        case 2: return 16384
        default: return 32000
        }
    }

    /// The effort level a reply to the last message would run at: the latest marker, or the top-level value.
    public static func effortInEffect(messages: [ConversationMessage], base: String) -> String {
        for msg in messages.reversed() {
            if msg.role == .user, let marker = msg.effortMarker, !marker.isEmpty {
                return marker
            }
        }
        return base
    }

    /// Marks the last user message so the reply to it runs at `desired`, or clears its marker when the level
    /// already in effect matches. Earlier messages are never touched, so the cached prefix stays identical.
    /// Returns true when a marker was set.
    @discardableResult
    public static func applyEffortMarker(
        to messages: inout [ConversationMessage],
        base: String,
        desired: String
    ) -> Bool {
        guard let lastIdx = messages.indices.last, messages[lastIdx].role == .user else { return false }
        let before = effortInEffect(messages: Array(messages[..<lastIdx]), base: base)
        if before == desired {
            messages[lastIdx].effortMarker = nil
            return false
        }
        messages[lastIdx].effortMarker = desired
        return true
    }

    /// A reply with no tool call can be a real final answer or a preamble the model forgot to follow with a call.
    /// Mid-task — or on Turn 1 when the user gave an imperative action command rather than pure Q&A —
    /// it gets one nudge to call `execute_batch` before plain text is accepted as the final reply.
    public static func shouldNudgeForToolCall(
        repliedWithoutTool: Bool,
        turn: Int,
        nudgesSoFar: Int,
        isActionCommand: Bool = false
    ) -> Bool {
        guard repliedWithoutTool, nudgesSoFar < 1 else { return false }
        if turn >= 2 { return true }
        return turn == 1 && isActionCommand
    }

    /// True when the user's command asks Benson to perform a UI/OS/browser/file action (as opposed to pure Q&A).
    public static func looksLikeActionCommand(_ command: String) -> Bool {
        let low = command
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !low.isEmpty else { return false }
        let pureQAPrefixes = [
            "what is ", "what's ", "whats ", "what are ", "who is ", "who's ", "who won ",
            "when is ", "when was ", "when did ", "where is ", "why is ", "why does ", "why did ",
            "how many ", "how much ", "how old ", "how far ", "how does ", "explain ", "define ",
            "tell me about ", "can you explain "
        ]
        if pureQAPrefixes.contains(where: { low.hasPrefix($0) }) && !low.contains(" and ") && !low.contains(" then ") {
            return false
        }
        let actionVerbs: [String] = [
            "open ", "launch ", "go to ", "navigate ", "visit ", "click ", "press ", "tap ",
            "type ", "write ", "draft ", "compose ", "send ", "reply ", "email ", "message ",
            "close ", "quit ", "scroll ", "switch ", "focus ", "select ", "delete ", "remove ",
            "create ", "make ", "add ", "move ", "rename ", "copy ", "paste ", "fill ", "submit ",
            "search ", "find ", "play ", "pause ", "mute ", "unmute ", "turn on ", "turn off ",
            "enable ", "disable ", "schedule ", "remind ", "circle ", "highlight ", "draw ", "box ",
            "drag ", "upload ", "download ", "save ", "book ", "order ", "buy ", "run ", "execute "
        ]
        let padded = " \(low) "
        return actionVerbs.contains { low.hasPrefix($0) || padded.contains(" \($0)") }
    }

    public static let toolCallNudge =
        "Your last reply was plain text with no `execute_batch` call, so nothing ran. Call `execute_batch` now: continue with actions, or set done:true and put the message for the user in `say`."

    /// `escalate_deep` is only worth a second request when that request would differ:
    /// a different model, a different effort level, or thinking switched on.
    public static func shouldRerunForEscalation(modelChanges: Bool, effortChanges: Bool, thinkingChanges: Bool) -> Bool {
        modelChanges || effortChanges || thinkingChanges
    }
}
