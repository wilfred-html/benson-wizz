import Foundation

/// Pure rules for running one `execute_batch` in order (testable without UI):
/// - Every step result is prefixed `OK` or `ERR` so the model can tell outcomes apart at a glance.
/// - A batch stops at the first failed or skipped step. The steps after it are reported as not executed,
///   so a failed `ocr_click` can never be followed by typing and Return into whatever has focus.
/// - Keys are not sent after a click that changed nothing, unless a text input holds focus.
public enum BatchExecutionPolicy {
    /// Ops that send keystrokes to whatever currently has keyboard focus.
    public static let keyPressOps: Set<String> = ["key", "hotkey"]

    public static let notExecutedReason = "not executed: an earlier step in this batch failed"

    public static func resultLine(op: String, detail: String, failed: Bool) -> String {
        "\(failed ? "ERR" : "OK") \(op): \(detail)"
    }

    /// One line per step that was planned but never ran because the batch stopped early.
    public static func notExecutedLines(for actions: [ActionStep]) -> [String] {
        actions.map { "ERR \($0.op): \(notExecutedReason)" }
    }

    /// True when `nextOp` would press keys right after a click that left the pixels around it unchanged
    /// and no text input took focus. The click most likely missed, so the keys would land somewhere else.
    public static func shouldStopBeforeKeys(
        previousClickUnchanged: Bool,
        nextOp: String,
        focusIsTextInput: Bool
    ) -> Bool {
        previousClickUnchanged && keyPressOps.contains(nextOp) && !focusIsTextInput
    }

    // MARK: Smart waiting: a click or press that changed nothing

    /// Steps whose result says when they changed nothing on screen or in accessibility.
    public static let effectJudgedOps: Set<String> = ["click", "double_click", "ocr_click", "press", "ax_press"]

    /// Steps that change the screen (or wait for it), so they were planned on top of the step before them.
    public static let screenChangingOps: Set<String> = [
        "click", "double_click", "right_click", "ocr_click", "press", "drag", "hover", "scroll",
        "type_text", "replace_selection", "hotkey", "key", "ax_press", "ax_set_value", "ax_menu",
        "open_app", "open_url", "cdp_eval", "applescript", "shell", "wait_for"
    ]

    public static func noEffectDetail(withinMs ms: Int) -> String {
        "nothing changed on screen or in accessibility within \(max(0, ms)) ms"
    }

    public static let noEffectNote =
        "NOTE: A click changed nothing on screen or in accessibility. It may have missed, or hit a disabled or already selected control: check the red crosshair, or use zoom(x,y)."

    public static let noEffectStopNote =
        "ERR click: changed nothing on screen or in accessibility, so the steps after it were not run. If the target was already selected or focused, go on from the current screen; otherwise re-check the target."

    /// With smart waiting on, after a click or press that changed nothing the rest of the batch was planned
    /// on a screen that never appeared, so it stops and the planner hears it at once. Typing (and keys) into
    /// a text field that already has focus still go ahead: clicking an already focused field changes nothing.
    /// Steps that do not touch the screen (reading, searching, the clipboard) go ahead too.
    public static func shouldStopAfterNoEffect(nextOp: String, focusIsTextInput: Bool) -> Bool {
        if keyPressOps.contains(nextOp) || nextOp == "type_text" || nextOp == "replace_selection" {
            return !focusIsTextInput
        }
        return screenChangingOps.contains(nextOp)
    }

    public static let unchangedClickBeforeKeysNote =
        "ERR click: changed nothing on screen, so the following keys were not sent. If the target was already focused or selected, send the keys without clicking again; otherwise re-check the target."
}
