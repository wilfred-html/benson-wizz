import Foundation

/// Commands addressed to Wiz, the Hermes Agent running on the user's own server. Recognized locally, and only
/// when the sentence starts by naming Wiz, so every other command stays on Benson's normal path.
public enum HermesVoiceCommand: Equatable, Sendable {
    /// Work on this now and show the answer here.
    case ask(String)
    /// Work on this unattended and deliver the answer to Telegram.
    case background(String)
    case status
    case stop
    /// Wiz was named with nothing to do.
    case incomplete

    /// Spellings speech recognizers produce for "Wiz".
    private static let name = "(?:wiz|wizz|whiz|whizz|hermes)"
    private static let lead = "^(?:ask|tell|have|get)\\s+(?:my\\s+)?\(name)(?=[\\s,:]|$)[\\s,:]*"
    private static let stopPhrases: Set<String> = [
        "stop", "cancel", "stop that", "cancel that", "stop working", "never mind", "nevermind"
    ]

    /// True once a sentence is clearly meant for Wiz, even while it is still being spoken.
    public static func isAddressed(_ raw: String) -> Bool {
        range(of: lead, in: raw.trimmingCharacters(in: .whitespacesAndNewlines)) != nil || parse(raw) != nil
    }

    public static func parse(_ raw: String) -> HermesVoiceCommand? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let bare = text
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".!?,;:")))
            .replacingOccurrences(of: "\u{2019}", with: "'")

        if range(of: "^(?:stop|cancel|abort)\\s+\(name)$", in: bare) != nil { return .stop }
        if range(of: "^(?:what|how)(?:'s|\\s+is)\\s+\(name)\\s+(?:doing|up to|working on|getting on)(?:\\s+(?:right\\s+)?now)?$", in: bare) != nil
            || range(of: "^(?:\(name)\\s+status|status\\s+of\\s+\(name))$", in: bare) != nil {
            return .status
        }

        guard let addressed = range(of: lead, in: text) else { return nil }
        var request = String(text[addressed.upperBound...])
        if let filler = range(of: "^(?:please\\s+)?to\\s+", in: request) {
            request = String(request[filler.upperBound...])
        }
        let bareRequest = request
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
            .lowercased()
        if bareRequest.isEmpty || bareRequest == "to" { return .incomplete }
        if stopPhrases.contains(bareRequest) { return .stop }

        if let work = backgroundRequest(request) { return .background(work) }
        return .ask(request.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The request without its "in the background" or "send it to Telegram" wording, or nil when it has neither.
    private static func backgroundRequest(_ request: String) -> String? {
        let markers = [
            "^in the background[\\s,]+(?:to\\s+)?",
            "[\\s,]+in the background[\\s.!]*$",
            "[\\s,]+(?:and\\s+)?(?:send|text|message)\\s+(?:it|me|it to me|the\\s+(?:answer|results?))\\s+(?:to|on|via|in)\\s+telegram[\\s.!]*$"
        ]
        for marker in markers {
            guard let found = range(of: marker, in: request) else { continue }
            var work = request
            work.removeSubrange(found)
            work = work.trimmingCharacters(in: .whitespacesAndNewlines)
            if !work.isEmpty { return work }
        }
        return nil
    }

    private static func range(of pattern: String, in text: String) -> Range<String.Index>? {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive])
    }
}
