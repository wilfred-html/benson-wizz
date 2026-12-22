import Foundation

/// Turns what Benson just did into a step a skill can repeat: by name, address or shortcut, never by position.
public enum SkillStepBuilder {
    /// What is known about a step once it has run.
    public struct Context: Sendable {
        /// Name of the element that was actually hit, and of its row or section when the name alone is not enough.
        public var label: String?
        public var role: String?
        public var near: String?
        /// Several elements have that name and nothing tells them apart.
        public var ambiguous: Bool
        public var app: String?
        /// `open_url`: the user asked for the site.
        public var siteWasAsked: Bool
        public var command: String
        public var hadTextFocus: Bool?
        /// The step's result ("pressed Switch "Wi-Fi", now on").
        public var detail: String
        /// Something was looked up earlier in the task, so text typed afterwards may be out of date next time.
        public var afterLookup: Bool

        public init(
            label: String? = nil, role: String? = nil, near: String? = nil, ambiguous: Bool = false, app: String? = nil,
            siteWasAsked: Bool = false, command: String = "", hadTextFocus: Bool? = nil, detail: String = "", afterLookup: Bool = false
        ) {
            self.label = label
            self.role = role
            self.near = near
            self.ambiguous = ambiguous
            self.app = app
            self.siteWasAsked = siteWasAsked
            self.command = command
            self.hadTextFocus = hadTextFocus
            self.detail = detail
            self.afterLookup = afterLookup
        }
    }

    public enum Build: Sendable, Equatable {
        case step(SemanticStep)
        /// It can't be repeated by itself: Benson looks at the screen for it. The text says why, in plain words.
        case look(String)
        /// It changed nothing (a look at the screen, a pause).
        case nothing
    }

    /// Steps that only read. Text typed after one of these may come from what was read.
    public static let lookupOps: Set<String> = [
        "web_search", "fetch_url", "read_text", "read_file", "find_files", "calendar_events", "find_contact"
    ]

    private static let ignoredOps: Set<String> = lookupOps.union([
        "zoom", "screen_history", "annotate", "draw", "clear_drawings", "list_tabs", "list_windows", "list_shortcuts",
        "wait_ms", "cancel_scheduled", "guide_steps"
    ])

    static let fieldRoles: Set<String> = ["textfield", "textarea", "searchfield", "combobox", "field", "input", "securetextfield"]

    public static func isField(_ role: String?) -> Bool {
        role.map { fieldRoles.contains(TargetResolver.normalizedRole($0)) } ?? false
    }

    public static func build(_ action: ActionStep, context: Context = Context()) -> Build {
        func clean(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        func isSafe(_ s: String?) -> Bool { s.map { PrivacyRedactor.redactText($0) == $0 } ?? true }
        let expect = clean(action.expect).flatMap { isSafe($0) ? $0 : nil }
        let app = clean(context.app)

        switch action.op {
        case let op where ignoredOps.contains(op):
            return .nothing

        case "open_url":
            guard let url = clean(action.url ?? action.target) else { return .nothing }
            guard let safe = SkillSecrets.withoutSecrets(url: url) else { return .look("the address it opened holds a private code") }
            return .step(SemanticStep(op: "open_url", url: safe, expect: expect, asked: context.siteWasAsked ? true : nil))

        case "open_app", "focus_window", "switch_tab", "close_tab", "open_system_settings", "ax_menu", "run_shortcut", "reveal_in_finder":
            guard let target = clean(action.target ?? action.path ?? action.label ?? action.query ?? action.url) else { return .nothing }
            guard isSafe(target), isSafe(action.text) else { return .look("it holds something private") }
            return .step(SemanticStep(
                op: action.op, target: target, text: action.op == "run_shortcut" ? clean(action.text) : nil,
                expect: expect, app: action.op == "ax_menu" ? app : nil
            ))

        case "arrange_window":
            // The side may come as the target; a target that names an app is `app` already, by its real name.
            let side = clean(action.layout).map { WindowArranger.Layout($0)?.rawValue ?? $0 }
            let layout = side ?? clean(action.target).flatMap { WindowArranger.Layout($0)?.rawValue } ?? "maximize"
            let desktop = app.flatMap { DesktopCommand.isDesktopTarget($0) ? $0 : nil }
            return .step(SemanticStep(op: "arrange_window", target: desktop, layout: layout, app: desktop == nil ? app : nil))

        case "press", "ocr_click", "ax_press", "click", "double_click", "right_click", "hover":
            let op = ["double_click", "right_click", "hover"].contains(action.op) ? action.op : "press"
            // "text": found by reading the screen, so a replay may do the same.
            let role = clean(context.role ?? action.role) ?? (action.op == "ocr_click" || (action.op == "press" && context.label == nil) ? "text" : nil)
            let label = clean(context.label) ?? clean(action.label) ?? (action.op == "press" || action.op == "ocr_click" ? clean(action.target) : nil)
            guard let label, label != "(unlabeled)", isSafe(label) else {
                // The only text box in a window needs no name.
                if op == "press", isField(role) {
                    return .step(SemanticStep(op: "press", role: "field", app: app))
                }
                return .look(op == "hover" ? "it pointed at something that has no name" : "it clicked something that has no name")
            }
            if context.ambiguous {
                return .look("there were several things called \u{201C}\(SkillText.short(label, 30))\u{201D}")
            }
            return .step(SemanticStep(
                op: op, label: label, role: role, near: clean(context.near ?? action.near).flatMap { isSafe($0) ? $0 : nil },
                expect: expect, app: app, state: switchState(in: context.detail)
            ))

        case "type_text", "ax_set_value":
            guard let text = action.text, !text.isEmpty else { return .nothing }
            let label = clean(context.label ?? action.label)
            if SkillSecrets.isSecret(text, label: label, role: context.role, command: context.command) {
                return .step(SemanticStep(op: "secret", app: app))
            }
            if context.afterLookup, !isMostlyFrom(command: context.command, text: text) {
                return .look("what it typed came from something it had looked up")
            }
            if action.op == "ax_set_value" {
                return .step(SemanticStep(op: "fill", label: label, role: "field", near: clean(context.near), text: text, expect: expect, app: app))
            }
            return .step(SemanticStep(op: "type_text", text: text, expect: expect, app: app, needsFocus: context.hadTextFocus))

        case "clipboard_set":
            guard let text = clean(action.text) else { return .nothing }
            guard !SkillSecrets.isSecret(text, label: nil, role: nil, command: context.command) else {
                return .look("it copied something private")
            }
            return .step(SemanticStep(op: "clipboard_set", text: text))

        case "key":
            guard let key = clean(action.key) else { return .nothing }
            return .step(SemanticStep(op: "key", key: key, expect: expect, app: app))

        case "hotkey":
            guard let keys = action.keys, !keys.isEmpty else { return .nothing }
            return .step(SemanticStep(op: "hotkey", keys: keys, expect: expect, app: app))

        case "scroll":
            return .step(SemanticStep(op: "scroll", app: app, dx: action.dx, dy: action.dy ?? -6))

        case "wait_for":
            guard let text = clean(action.text ?? action.label ?? action.target), isSafe(text) else { return .nothing }
            return .step(SemanticStep(op: "wait_for", text: text))

        case "shell", "applescript":
            guard let body = clean(action.op == "shell" ? action.command : action.script) else { return .nothing }
            guard isSafe(body) else { return .look("the command holds something private") }
            return .step(action.op == "shell"
                ? SemanticStep(op: "shell", command: body)
                : SemanticStep(op: "applescript", script: body))

        case "mcp_call":
            guard let tool = clean(action.tool), isSafe(action.arguments_json) else { return .look("it used a tool with something private") }
            return .step(SemanticStep(op: "mcp_call", server: action.server, tool: tool, arguments: action.arguments_json))

        case "cdp_eval":
            // Most page scripts only read; one that changes the page is not something to repeat blindly.
            let script = (action.script ?? "").lowercased()
            let changes = [".click(", ".submit(", ".value =", ".value=", "dispatchevent", "location", ".focus("]
            return changes.contains { script.contains($0) } ? .look("it changed the page with a script") : .nothing

        case "drag": return .look("it dragged something")
        case "replace_selection": return .look("it changed the text you had selected")
        case "create_reminder": return .look("it added a reminder with its own time")
        case "schedule", "watch_screen": return .look("it set something to happen later")
        case "create_folder", "move_file": return .look("it moved or made a file")
        default: return .look("it did something Benson can't repeat by itself")
        }
    }

    /// "…, now on", or "it is already on": how a switch or checkbox was left.
    static func switchState(in detail: String) -> String? {
        for state in ["on", "off"] where detail.contains(", now \(state)") || detail.contains("already \(state)") { return state }
        return nil
    }

    /// Whether typed text is the user's own words rather than something Benson looked up.
    static func isMostlyFrom(command: String, text: String) -> Bool {
        let said = Set(SkillText.words(command))
        let typed = SkillText.words(text).filter { $0.count >= 3 }
        guard !typed.isEmpty else { return true }
        return Double(typed.filter(said.contains).count) / Double(typed.count) >= 0.6
    }
}

/// Passwords, codes and keys never go into a skill.
public enum SkillSecrets {
    private static let secretWords: Set<String> = [
        "password", "passwords", "passcode", "passphrase", "passwort", "pin", "otp", "cvv", "cvc", "ssn", "secret", "token",
        "2fa", "iban", "contrasena", "contraseña"
    ]
    private static let secretPhrases = [
        "api key", "security code", "verification code", "access code", "login code", "card number", "account number",
        "social security", "recovery key", "recovery code", "private key", "one time code", "sort code", "routing number",
        "mot de passe"
    ]

    /// Whether a field's name or a command is about something secret.
    public static func mentionsSecret(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        let words = SkillText.words(text)
        if words.contains(where: secretWords.contains) { return true }
        let flat = " " + words.joined(separator: " ") + " "
        return secretPhrases.contains { flat.contains(" \($0) ") }
    }

    public static func isSecret(_ text: String, label: String?, role: String?, command: String) -> Bool {
        if PrivacyRedactor.redactText(text) != text { return true }
        if let role, TargetResolver.normalizedRole(role) == "securetextfield" { return true }
        if mentionsSecret(label) { return true }
        // "My password is …", or the command was about one and this is a single token.
        let isOneToken = !text.trimmingCharacters(in: .whitespacesAndNewlines).contains(where: \.isWhitespace)
        if mentionsSecret(text) && text.contains(where: \.isNumber) { return true }
        if mentionsSecret(command), isOneToken, Set(SkillText.words(label ?? "")).isDisjoint(with: openFields) { return true }
        if holdsCardNumber(text) { return true }
        // "Type the code 482913."
        let digits = text.filter(\.isNumber).count
        if isOneToken, digits == text.count, (4...8).contains(digits), SkillText.words("\(command) \(label ?? "")").contains("code") { return true }
        return text.split(whereSeparator: \.isWhitespace).contains { looksLikePassword(String($0)) }
    }

    /// Fields next to a password that are not secret themselves.
    private static let openFields: Set<String> = ["email", "mail", "username", "user", "name", "search", "website", "company", "address", "subject"]

    /// 13 to 19 digits in a row, spaced or not, that pass the check digit test cards have.
    static func holdsCardNumber(_ text: String) -> Bool {
        text.split { !$0.isNumber && $0 != " " && $0 != "-" }.contains { run in
            let digits = run.compactMap(\.wholeNumberValue)
            guard (13...19).contains(digits.count) else { return false }
            let sum = digits.reversed().enumerated().reduce(0) { total, item in
                guard item.offset % 2 == 1 else { return total + item.element }
                let double = item.element * 2
                return total + (double > 9 ? double - 9 : double)
            }
            return sum % 10 == 0
        }
    }

    /// One run of letters, digits and symbols that reads like a password or key rather than a word, address or name.
    static func looksLikePassword(_ raw: String) -> Bool {
        let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:()\"'\u{201C}\u{201D}"))
        guard token.count >= 8, token.count <= 200 else { return false }
        let low = token.lowercased()
        if low.contains("://") || low.hasPrefix("www.") || low.hasPrefix("/") || low.hasPrefix("~") { return false }
        // An email address or handle.
        if token.contains("@"), !token.hasSuffix("@"), low.contains(".") { return false }
        let hasLetter = token.contains(where: \.isLetter)
        let hasDigit = token.contains(where: \.isNumber)
        let hasSymbol = token.contains { "!@#$%^&*?+=~|<>".contains($0) }
        guard hasLetter, hasDigit else { return false }
        if hasSymbol { return true }
        // A long mix of letters and digits with no words in it.
        guard token.count >= 20, token.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else { return false }
        return token.filter(\.isNumber).count >= 4
    }

    private static let secretQueryKeys = ["token", "key", "sig", "signature", "password", "pass", "pwd", "code", "auth", "session", "sid", "secret", "ticket", "jwt"]

    /// The address without sign-in codes. Nil when the private part can't be taken out.
    public static func withoutSecrets(url: String) -> String? {
        guard var parts = URLComponents(string: url) else { return PrivacyRedactor.redactText(url) == url ? url : nil }
        if parts.user != nil || parts.password != nil {
            parts.user = nil
            parts.password = nil
        }
        if let items = parts.queryItems, !items.isEmpty {
            let kept = items.filter { item in
                let name = item.name.lowercased()
                let named = SkillText.words(name).contains(where: secretQueryKeys.contains) || secretQueryKeys.contains { name.hasSuffix("_\($0)") }
                return !named && PrivacyRedactor.redactText(item.value ?? "") == (item.value ?? "")
                    && !looksLikePassword(item.value ?? "")
            }
            if kept.count != items.count { parts.queryItems = kept.isEmpty ? nil : kept }
        }
        guard let out = parts.string, PrivacyRedactor.redactText(out) == out else { return nil }
        return out
    }
}

/// Skills and their steps in plain words.
public enum SkillText {
    public static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    public static func short(_ text: String, _ max: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > max else { return flat }
        return String(flat.prefix(max - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    private static func quoted(_ text: String, _ max: Int = 40) -> String { "\u{201C}\(short(text, max))\u{201D}" }

    public static func describe(_ step: SemanticStep) -> String {
        switch step.op {
        case "open_url": return "Open \(site(step.url ?? ""))"
        case "open_app":
            if let target = step.target, DesktopCommand.isDesktopTarget(target) { return "Go to the desktop" }
            return "Open \(step.target ?? "the app")"
        case "focus_window": return "Go to the window \(quoted(step.target ?? ""))"
        case "switch_tab": return "Go to the tab \(quoted(step.target ?? ""))"
        case "close_tab": return "Close the tab \(quoted(step.target ?? ""))"
        case "open_system_settings": return "Open System Settings, \(step.target ?? "")"
        case "reveal_in_finder": return "Show \(quoted(step.target ?? "")) in Finder"
        case "ax_menu": return "Choose \(step.target ?? "a menu item")"
        case "run_shortcut": return "Run the shortcut \(quoted(step.target ?? ""))"
        case "arrange_window":
            if step.target != nil { return "Show the desktop on the \(WindowArranger.Layout(step.layout ?? "") == .left ? "left" : "right")" }
            return arrangement(step.layout ?? "maximize")
        case "press":
            guard let label = step.label else { return "Click in the text box" }
            if let state = step.state { return "Turn \(state) \(quoted(label))" }
            return SkillStepBuilder.isField(step.role) ? "Click in \(quoted(label))" : "Click \(quoted(label))"
        case "double_click": return "Double-click \(quoted(step.label ?? ""))"
        case "right_click": return "Right-click \(quoted(step.label ?? ""))"
        case "hover": return "Point at \(quoted(step.label ?? ""))"
        case "fill": return "Fill in \(step.label.map { quoted($0) } ?? "the text box") with \(quoted(step.text ?? ""))"
        case "type_text": return "Type \(quoted(step.text ?? "", 60))"
        case "secret": return "You type something private, such as a password"
        case "clipboard_set": return "Copy \(quoted(step.text ?? ""))"
        case "key": return "Press \(keyNames([step.key ?? ""]))"
        case "hotkey": return "Press \(keyNames(step.keys ?? []))"
        case "scroll": return (step.dy ?? 0) > 0 ? "Scroll up" : "Scroll down"
        case "wait_for": return "Wait for \(quoted(step.text ?? ""))"
        case "shell": return "Run the command \(quoted(step.command ?? ""))"
        case "applescript": return "Run a script"
        case "mcp_call": return "Use the tool \(quoted(step.tool ?? ""))"
        case "instant":
            let said = short(step.command ?? "", 50)
            return said.prefix(1).uppercased() + said.dropFirst()
        case "look": return "Look at the screen: \(step.note ?? "this step has no fixed target")"
        default: return step.op.replacingOccurrences(of: "_", with: " ")
        }
    }

    /// The first few steps in one line, for the reply after saving.
    public static func summary(_ steps: [SemanticStep], max: Int = 4) -> String {
        let shown = steps.filter { $0.op != "wait_for" && $0.op != "scroll" }
        let parts = shown.prefix(max).map { step -> String in
            let text = describe(step)
            return text.prefix(1).lowercased() + text.dropFirst()
        }
        let more = shown.count - parts.count
        return parts.joined(separator: ", ") + (more > 0 ? ", and \(more) more" : "")
    }

    /// A skill's name as the bar can show it: letters and digits, at most 24 of them, cut at a word.
    public static func barName(_ name: String) -> String {
        var out = ""
        for word in name.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" }) {
            let clean = word.filter { $0.isLetter || $0.isNumber }
            guard !clean.isEmpty else { continue }
            let next = out.isEmpty ? String(clean) : out + " " + clean
            guard next.count <= 24 else { break }
            out = next
        }
        return out.isEmpty ? String(name.filter { $0.isLetter || $0.isNumber }.prefix(24)) : out
    }

    private static func site(_ url: String) -> String {
        guard let parts = URLComponents(string: url.contains("://") ? url : "https://\(url)"), var host = parts.host else { return short(url, 50) }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        let path = parts.path == "/" ? "" : parts.path
        return short(host + path, 50)
    }

    private static func arrangement(_ layout: String) -> String {
        let low = layout.lowercased()
        if low.contains("left") { return "Put the window on the left" }
        if low.contains("right") { return "Put the window on the right" }
        if low.contains("top") { return "Put the window at the top" }
        if low.contains("bottom") { return "Put the window at the bottom" }
        if low.contains("center") || low.contains("centre") { return "Center the window" }
        if low.contains("max") || low.contains("full") || low.contains("fill") { return "Make the window fill the screen" }
        return "Arrange the window (\(layout))"
    }

    private static func keyNames(_ keys: [String]) -> String {
        let names: [String: String] = [
            "cmd": "Command", "command": "Command", "ctrl": "Control", "control": "Control", "opt": "Option", "option": "Option",
            "alt": "Option", "shift": "Shift", "return": "Return", "enter": "Return", "escape": "Escape", "esc": "Escape",
            "space": "Space", "tab": "Tab", "delete": "Delete", "backspace": "Delete"
        ]
        var out: [String] = []
        for part in keys.flatMap({ $0.split(separator: "+") }) {
            let key = String(part)
            out.append(names[key.lowercased()] ?? (key.count == 1 ? key.uppercased() : key.capitalized))
        }
        return out.joined(separator: " ")
    }
}
