import Foundation
import SwiftUI

/// Agent-core settings. They live on `AppState` like every other setting, but are declared here as
/// UserDefaults-backed computed properties so adding one never touches `AppState`'s initializer.
/// Each setter publishes a change, so `$appState.someSetting` bindings work in SwiftUI as usual.
/// Former settings that are now fixed are read-only here and documented with their behaviour.
public extension AppState {
    private func agentCoreBool(_ key: String, default fallback: Bool) -> Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? fallback
    }

    private func setAgentCoreBool(_ value: Bool, key: String) {
        objectWillChange.send()
        UserDefaults.standard.set(value, forKey: key)
    }

    /// "Terminal and AppleScript commands" (Show advanced on Privacy & Safety): whether the model may run `shell`
    /// and `applescript` actions at all (each still asks first unless it is a read-only command in an untainted
    /// session). Default ON. It no longer depends on Benson's own instant app and tab shortcuts, which are always on.
    var allowShellCommands: Bool {
        get { agentCoreBool("jarvis.allowShellCommands", default: true) }
        set { setAgentCoreBool(newValue, key: "jarvis.allowShellCommands") }
    }

    /// Follows "Confirm before risky actions": a 3-second countdown (with the text and where it is going) before
    /// Return, Cmd+Return or a Send button delivers a message Benson typed, when that is on; none when it is off.
    /// After web or message content Benson still always asks.
    var confirmSends: Bool { requireVoiceConfirmation }

    /// Offer Anthropic's server-side web search tool on the Anthropic route: results arrive inside the same
    /// response instead of costing a second turn. It costs 10 USD per 1,000 searches on top of tokens, sends
    /// every turn with `tool_choice: auto`, and treats the session as web-tainted. Default OFF. Shown only while
    /// Anthropic is the provider.
    var anthropicServerWebSearch: Bool {
        get { agentCoreBool("jarvis.anthropicServerWebSearch", default: false) }
        set { setAgentCoreBool(newValue, key: "jarvis.anthropicServerWebSearch") }
    }

    /// Use GPT-6.1 Terra instead of GPT-6 Luna for screenshot turns on the OpenAI route. Terra is the stronger
    /// vision model and costs about ten times more per token. Default OFF. Shown only while OpenAI is the provider.
    var openAIUseTerraForVision: Bool {
        get { agentCoreBool("jarvis.openAIUseTerraForVision", default: false) }
        set { setAgentCoreBool(newValue, key: "jarvis.openAIUseTerraForVision") }
    }

    /// Always on: a screenshot goes with every interactive turn (except pure factual first-turn commands), not
    /// only in the visual-first apps. Native apps such as TextEdit, Notes, Mail and Finder failed without one.
    var screenshotEveryTurn: Bool { true }

    /// Developer experiment, no switch: screenshots at native resolution (one image pixel per screen point, up to
    /// 2,576 px and 4,784 visual tokens) for models on the high-resolution tier. Off unless a developer sets
    /// `defaults write com.kenveroworks.benson jarvis.highResScreenshots -bool YES`.
    var highResScreenshots: Bool { agentCoreBool("jarvis.highResScreenshots", default: false) }

    /// Always on: after a task that changed something reports done, Benson looks for the text the model said
    /// should be visible and speaks up only if it is missing. Local, no model call.
    var verifyCompletionLocally: Bool { true }

    /// Never: the extra model call that double-checked a finished task was removed.
    var modelCompletionCheck: Bool { false }

    /// Always on: a click that lands within 10 points of a button, link or field moves onto that control
    /// (checked against the live element first).
    var snapNearMissClicks: Bool { true }

    /// Draw numbered marks on screenshots sent to models other than Claude (a local or custom model, or a
    /// non-Claude model on OpenRouter), one per interactive element, so they can answer with an element id instead
    /// of pixel coordinates. Default OFF. Shown only while such a model is in use.
    var numberedMarksForCustomModels: Bool {
        get { agentCoreBool("jarvis.numberedMarksForCustomModels", default: false) }
        set { setAgentCoreBool(newValue, key: "jarvis.numberedMarksForCustomModels") }
    }

    /// Always on: a 3-second countdown before opening a link to a site the user did not ask for while web or
    /// message content is on screen (a prompt-injection guard).
    var guardUnrequestedLinks: Bool { true }
}
