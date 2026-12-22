import Foundation

/// "Ask Gemini in this chat ..." is sometimes heard as "I'll ask Gemini in this chat ...", which reads as the user
/// saying what they will do themselves (pure, testable). When the rest asks or tells an AI assistant that is open
/// on screen, the lead is a mishearing and is dropped. Anything else ("I'll do it myself", "I'll ask him later")
/// is left alone.
public enum MisheardLeadPolicy {
    private static let leads: [[String]] = [
        ["i'll", "just"], ["i'll", "go", "ahead", "and"], ["i", "will"], ["i'll"], ["ill"], ["uh"], ["um"]
    ]
    private static let verbs: Set<String> = ["ask", "tell"]

    private static func words(_ text: String) -> [String] {
        text.replacingOccurrences(of: "\u{2019}", with: "'")
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            .map(String.init)
    }

    /// Cheap first check, before anything reads the screen.
    public static func mightBeMisheard(_ command: String) -> Bool {
        let ws = words(command)
        return leads.contains { lead in
            ws.count > lead.count + 1 && Array(ws.prefix(lead.count)) == lead && verbs.contains(ws[lead.count])
        }
    }

    /// The command without the misheard lead ("Ask Gemini in this chat ..."), or nil to keep it as said.
    /// `screenText` is the front app's name and window title.
    public static func strippedLead(_ command: String, screenText: String) -> String? {
        let ws = words(command)
        guard let lead = leads.first(where: { lead in
            ws.count > lead.count + 1 && Array(ws.prefix(lead.count)) == lead && verbs.contains(ws[lead.count])
        }) else { return nil }
        let object = ws[lead.count + 1]
        let screen = words(screenText)
        let paddedScreen = " " + screen.joined(separator: " ") + " "
        let assistantOnScreen = OutboundSendPolicy.assistantNames.contains { paddedScreen.contains(" \($0) ") }
        guard assistantOnScreen else { return nil }
        // "ask Gemini ..." needs Gemini on screen; "ask it ..." needs any assistant there.
        let namesAssistant = OutboundSendPolicy.assistantNames.contains { $0.split(separator: " ").first.map(String.init) == object }
        guard object == "it" || (namesAssistant && paddedScreen.contains(" \(object) ")) else { return nil }

        // Drop the lead's words from the original text, keeping its spelling and punctuation.
        var remaining = Substring(command.trimmingCharacters(in: .whitespacesAndNewlines))
        for _ in 0..<lead.count {
            remaining = remaining.drop { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" }
            remaining = remaining.drop { $0.isLetter || $0.isNumber || $0 == "'" || $0 == "\u{2019}" }
        }
        let rest = remaining.drop { !$0.isLetter && !$0.isNumber }.trimmingCharacters(in: .whitespaces)
        guard let first = rest.first else { return nil }
        return first.uppercased() + rest.dropFirst()
    }
}
