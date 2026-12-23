import SwiftUI

/// The words on the confirmation card: a plain question, one plain sentence on why Benson asks, and exactly
/// what will be sent or run. `SafetyGate` writes its summaries and reasons for the log; this turns them into
/// words anyone can read. A reason it does not know is shown as it is, so a new warning is never hidden.
struct ConfirmCopy: Equatable {
    var title: String
    var message: String
    var detail: String
    /// Commands and scripts are shown in a fixed-width font, messages in the normal one.
    var detailIsCode: Bool

    init(summary: String, reason: String, preview: String) {
        let summary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        let question = Self.question(summary, hasPreview: !preview.isEmpty)
        title = question.text
        // The other explanations are about this Mac. A command on the server keeps the reason Hermes gave for it.
        message = summary == Self.serverCommand ? reason : Self.explanation(reason)
        detailIsCode = question.isCode
        // The title already says it: no box repeating the same word.
        detail = question.text.contains("“\(preview)”") ? "" : preview
    }

    /// The summary of a command Wiz wants to run (`HermesRunManager`).
    static let serverCommand = "Run a command on the Wiz server"

    private static func question(_ summary: String, hasPreview: Bool) -> (text: String, isCode: Bool) {
        let low = summary.lowercased()
        func rest(_ prefix: String) -> String? {
            guard low.hasPrefix(prefix) else { return nil }
            let tail = summary.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return tail.isEmpty ? nil : tail
        }
        if summary == serverCommand { return ("Let Wiz run this on your server?", hasPreview) }
        if low == "run applescript action" { return ("Run this script?", true) }
        if low == "run browser script" { return ("Run this script on the page?", true) }
        if low == "watch screen" { return ("Keep watching your screen?", false) }
        if low == "schedule a reminder" { return ("Set this reminder?", false) }
        if low == "search contacts" { return ("Search your contacts?", false) }
        if low == "read calendar events" { return ("Read your calendar?", false) }
        if hasPreview, low.hasPrefix("run "), !low.hasPrefix("run shortcut"), summary.contains(":") {
            return ("Run this command?", true)
        }
        if hasPreview, rest("schedule:") != nil { return ("Do this later, by itself?", false) }
        if hasPreview, let tail = rest("type into "), let colon = tail.firstIndex(of: ":") {
            return ("Type this into \(tail[..<colon])?", true)
        }
        if let place = rest("send in ") { return ("Send this in \(place)?", false) }
        if let host = rest("open url on ") ?? rest("open local url ") { return ("Open \(host)?", false) }
        if let host = rest("fetch ") { return ("Read \(host)?", false) }
        if let item = rest("menu ") { return ("Choose \(curly(item))?", false) }
        if let tail = rest("mcp "), let colon = tail.firstIndex(of: ":") {
            let tool = tail[tail.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return ("Use \(tool) from \(tail[..<colon])?", false)
        }
        if let name = rest("run shortcut ") { return ("Run the \(curly(name)) shortcut?", false) }
        if low == "press cmd+shift+delete" { return ("Press ⇧⌘⌫?", false) }
        if low == "press cmd+delete in finder" { return ("Move this to the Trash?", false) }
        if low == "press cmd+q" { return ("Quit this app?", false) }
        guard let last = summary.last else { return ("Go ahead?", false) }
        return (curly(summary) + ("?!".contains(last) ? "" : "?"), false)
    }

    /// Straight quotes around a name become curly ones.
    private static func curly(_ text: String) -> String {
        var open = false
        return String(text.map { ch -> Character in
            guard ch == "\"" else { return ch }
            open.toggle()
            return open ? "“" : "”"
        })
    }

    /// The more serious a warning, the earlier it is matched.
    private static let explanations: [(match: [String], text: String)] = [
        (["submits a form"], "This sends the form. You may not be able to take it back."),
        (["url data exfiltration"], "This link may carry your information to another site."),
        (["encoded-looking subdomain"], "This link looks suspicious, and you didn’t ask for it."),
        (["unrequested", "did not ask for"], "You didn’t ask for this site. It came up while Benson was reading a page."),
        (["cookies/storage"], "It can read or send information from this page."),
        (["private-network"], "This address may be on your own network. It came up while Benson was reading a page."),
        (["after web", "web-tainted", "after viewing", "after reading web", "web or message content"],
         "Benson was just reading a page or message, so it’s checking that this is really what you want."),
        (["irreversible delete"], "This can’t be undone."),
        (["to trash"], "You can still get it back from the Trash."),
        (["sends this message"], "It goes out as soon as you allow it."),
        (["moving or renaming"], "This moves or renames a file on your computer."),
        (["apple shortcut"], "A shortcut can do anything it was built to do."),
        (["mcp tool"], "This uses a tool outside Benson."),
        (["run later by itself"], "Benson will run it later without asking again."),
        (["follow-up command"], "When it sees what you described, Benson will act on it."),
        (["ui action", "menu item"], "This might send, delete or pay for something."),
        (["data-exfiltrating"], "This could delete something, change your computer or send your information elsewhere."),
        (["destructive", "applescript"], "This could delete or change something on your computer."),
        (["metacharacters", "non-read-only", "buffered command"], "This could change something on your computer.")
    ]

    private static func explanation(_ reason: String) -> String {
        let low = reason.lowercased()
        return explanations.first { $0.match.contains(where: low.contains) }?.text
            ?? reason.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The card next to the bar when Benson needs a yes: one question, two big buttons. The buttons carry the same
/// words the user can say out loud. "Always allow" is click only, because a misheard word must not become a
/// lasting yes.
struct ConfirmCard: View {
    nonisolated static let width: CGFloat = 340

    let copy: ConfirmCopy
    /// False for the first moment, so a click meant for something else cannot approve it.
    let isReady: Bool
    let canSay: Bool
    let onDeny: () -> Void
    let onAllow: () -> Void
    /// `nil` when the action must be asked about every time.
    let onAlwaysAllow: (() -> Void)?

    /// Benson's blue, a step deeper than the icon so white text on it is easy to read.
    private static let blue = Color(red: 0.04, green: 0.43, blue: 0.93)
    private static let quiet = Color.white.opacity(0.14)
    private static let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    /// How tall the card is for this text.
    @MainActor
    static func height(copy: ConfirmCopy, canSay: Bool, canAlwaysAllow: Bool) -> CGFloat {
        let card = ConfirmCard(copy: copy, isReady: true, canSay: canSay, onDeny: {}, onAllow: {},
                               onAlwaysAllow: canAlwaysAllow ? {} : nil)
        return ceil(NSHostingView(rootView: card).fittingSize.height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(copy.title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            if !copy.message.isEmpty {
                Text(copy.message)
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineSpacing(1.5)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
            }
            if !copy.detail.isEmpty { detail.padding(.top, 14) }
            buttons.padding(.top, 18)
            if canSay {
                Text(SpeakerVerifierController.shared.isReadyForVerification
                    ? "Or just say “allow” or “deny”."
                    : "Or say “\(AppState.shared.wakeWord.capitalized), allow” or “deny”.")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity)
                    .padding(.top, 13)
            }
        }
        .padding(20)
        .frame(width: Self.width)
        .background(Self.shape.fill(.black).overlay(Self.shape.strokeBorder(.white.opacity(0.13), lineWidth: 1)))
        .clipShape(Self.shape)
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Button("Deny", action: onDeny)
                    .buttonStyle(ConfirmCardButton(fill: Self.quiet))
                    .help("Control Option Escape")
                    .accessibilityLabel("Deny")
                Button("Allow", action: onAllow)
                    .buttonStyle(ConfirmCardButton(fill: Self.blue))
                    .opacity(isReady ? 1 : 0.6)
                    .help("Control Option Return")
                    .accessibilityLabel("Allow once")
            }
            if let onAlwaysAllow {
                Button("Always allow", action: onAlwaysAllow)
                    .buttonStyle(ConfirmCardButton(fill: Self.quiet))
                    .opacity(isReady ? 1 : 0.6)
                    .help("Benson won’t ask about this again. Change it in Settings, under Privacy & Safety.")
                    .accessibilityLabel("Always allow. Benson will not ask about this again.")
            }
        }
        .animation(.easeOut(duration: 0.12), value: isReady)
    }

    /// Long commands scroll, so nothing in them is ever cut off unseen.
    @ViewBuilder
    private var detail: some View {
        let text = Text(copy.detail)
            .font(copy.detailIsCode ? .system(size: 12, design: .monospaced) : .system(size: 13))
            .foregroundStyle(.white.opacity(0.92))
            .lineSpacing(2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
        ViewThatFits(in: .vertical) {
            text
            ScrollView { text }
        }
        .frame(maxHeight: 104)
        .fixedSize(horizontal: false, vertical: true)
        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .accessibilityLabel(copy.detailIsCode ? "Command to run: \(copy.detail)" : copy.detail)
    }
}

private struct ConfirmCardButton: ButtonStyle {
    let fill: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(fill, in: Capsule())
            .contentShape(Capsule())
            .brightness(configuration.isPressed ? -0.12 : 0)
    }
}
