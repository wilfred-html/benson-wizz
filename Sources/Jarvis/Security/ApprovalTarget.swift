import AppKit
import Foundation

/// What an approval was given for: the app, window, control and displays in front of the user when the card opened.
///
/// A yes used to be good for whatever sat at the old position once it was given. Now the same facts are read again
/// after the yes, and if any of them changed the step does not run: Benson looks again and asks about what is there.
public struct ApprovalTarget: Equatable, Sendable {
    public enum Scope: Sendable {
        /// The control the pointer or press lands on.
        case element
        /// Whatever holds the keyboard.
        case focus
        /// A command, link or file: nothing on the screen decides where it goes.
        case none
    }

    public var pid: pid_t
    public var windowTitle: String
    public var displays: [CGRect]
    /// Role and name of the control, or nil when it could not be read.
    public var element: String?
    /// The text about to be sent or submitted, or nil when it could not be read. Compared here only, never logged.
    public var text: String?

    public init(pid: pid_t = 0, windowTitle: String = "", displays: [CGRect] = [], element: String? = nil, text: String? = nil) {
        self.pid = pid
        self.windowTitle = windowTitle
        self.displays = displays
        self.element = element
        self.text = text
    }

    public static func scope(forOp op: String) -> Scope {
        switch op {
        case "click", "double_click", "right_click", "drag", "hover", "press", "ocr_click", "ax_press", "ax_set_value":
            return .element
        case "key", "hotkey", "type_text", "replace_selection", "ax_menu":
            return .focus
        default:
            return .none
        }
    }

    /// Why an approval given for `approved` does not cover `now`, or nil when it still does.
    public static func change(from approved: ApprovalTarget, to now: ApprovalTarget, scope: Scope) -> String? {
        guard scope != .none else { return nil }
        if approved.displays != now.displays { return "the displays changed" }
        if approved.pid != now.pid { return "another app came to the front" }
        if normalizedTitle(approved.windowTitle) != normalizedTitle(now.windowTitle) { return "the window or page changed" }
        if let before = approved.element {
            // A control that can no longer be found is gone. Focus is often unreadable for a moment, so only a
            // different control counts there.
            if scope == .element, now.element != before { return "a different control is there now" }
            if scope == .focus, let after = now.element, after != before { return "the cursor moved to another field" }
        }
        if let before = approved.text, let after = now.text, before != after { return "the text changed" }
        return nil
    }

    /// Unread counts and activity marks come and go in a title without the page changing: "(3) Inbox", "* Notes".
    static func normalizedTitle(_ raw: String) -> String {
        var title = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        title = title.replacingOccurrences(of: #"[\(\[]\d+\+?[\)\]]"#, with: "", options: .regularExpression)
        title = String(title.drop { !$0.isLetter && !$0.isNumber })
        return title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Reads the target as it is now, off the main thread.
    static func read(scope: Scope, rect: CGRect?) async -> ApprovalTarget {
        guard scope != .none else { return ApprovalTarget() }
        return await Task.detached(priority: .high) {
            let engine = AccessibilityEngine.shared
            let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            var target = ApprovalTarget(
                pid: pid,
                windowTitle: engine.focusedWindowHint(for: pid)?.title ?? "",
                displays: activeDisplays()
            )
            switch scope {
            case .element:
                if let rect, let hit = engine.hitTestElementDetailed(at: CGPoint(x: rect.midX, y: rect.midY)),
                   !hit.role.isEmpty {
                    target.element = "\(hit.role)|\(hit.title.trimmingCharacters(in: .whitespacesAndNewlines))"
                }
            case .focus:
                target.element = engine.focusedElementDescription()
            case .none:
                break
            }
            target.text = engine.focusedTextInputState()?.value
            return target
        }.value
    }

    private static func activeDisplays() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).sorted().map(CGDisplayBounds)
    }
}

/// The answer to a confirmation, including the case where nobody refused but the step must not run.
public enum ApprovalOutcome: Equatable, Sendable {
    case approved
    case denied
    /// The step is dropped and the task goes on with a fresh look. The text says why.
    case notRun(String)
}
