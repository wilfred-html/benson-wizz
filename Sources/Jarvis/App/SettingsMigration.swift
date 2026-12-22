import Foundation

/// One-time clean-up for the settings that became automatic or were removed. Their saved values are deleted, so
/// an old choice can never switch an automatic behaviour back (see `AutomaticBehaviour.swift`). It runs once per
/// version; a developer can still set an experiment's key again with `defaults write` afterwards.
public enum SettingsMigration {
    public static let versionKey = "jarvis.settingsMigrationVersion"
    public static let currentVersion = 1

    /// Keys whose saved value means nothing any more.
    public static let retiredKeys: [String] = [
        // Voice: the speech engine, voice pack and listening rules pick themselves.
        "jarvis.sttMode", "jarvis.parakeetModelChoice", "jarvis.enableTTSBargeIn",
        "jarvis.useLocalAddresseeFilter", "jarvis.requireWakeWordDuringMedia", "jarvis.pauseListeningWhenLocked",
        "jarvis.useSileroVAD", "jarvis.systemAudioBufferSeconds",
        // Model & Keys: effort is the only thinking control; screenshots, speed and accuracy are fixed.
        "jarvis.autoEffortBump", "jarvis.useDeepEscalation", "jarvis.useSpeculativeTriageOverlap",
        "jarvis.trimAccessibilityList", "jarvis.useOpenAIFastMode", "jarvis.useOpenAIWebSocket",
        "jarvis.preferActiveWindowCrop", "jarvis.screenshotHistoryTurns", "jarvis.screenshotEveryTurn",
        "jarvis.skipNavigationScreenshot", "jarvis.dropEarlierCommandScreenshots", "jarvis.highResScreenshots",
        "jarvis.verifyCompletionLocally", "jarvis.modelCompletionCheck", "jarvis.snapNearMissClicks",
        // Privacy & Safety: the shield, the countdowns and Benson's own shortcuts are always on.
        "jarvis.enablePrivacyShield", "jarvis.confirmSends", "jarvis.guardUnrequestedLinks", "jarvis.enableShell",
        "jarvis.cdpPort",
        // Local Models: the "all clicks" comparison is a developer experiment.
        "jarvis.localClickAllClicks"
    ]

    /// Applies the migration once. Safe to call on every launch.
    public static func run(_ defaults: UserDefaults) {
        guard defaults.integer(forKey: versionKey) < currentVersion else { return }

        // Effort: Low was the same as Lowest, Max the same as High; both fold into Fast and Thorough. A value from
        // a newer or broken build becomes Fast.
        if let raw = defaults.string(forKey: "jarvis.reasoningEffort") {
            let level = ReasoningEffortLevel(rawValue: raw) ?? .lowest
            defaults.set(SimpleEffortLevel(effort: level).effort.rawValue, forKey: "jarvis.reasoningEffort")
        }

        // "Terminal and AppleScript commands" used to follow "Instant app and tab shortcuts" until it was set on its
        // own. Keep what people had: shell commands stay off for anyone whose shortcuts switch turned them off.
        if defaults.object(forKey: "jarvis.allowShellCommands") == nil,
           let shortcuts = defaults.object(forKey: "jarvis.enableShell") as? Bool {
            defaults.set(shortcuts, forKey: "jarvis.allowShellCommands")
        }

        // The provider list is Anthropic, OpenAI, OpenRouter and Local or custom ("auto" is read as Anthropic).
        if let raw = defaults.string(forKey: "jarvis.providerChoice"), LLMProviderChoice(rawValue: raw) == nil {
            defaults.removeObject(forKey: "jarvis.providerChoice")
        }

        for key in retiredKeys {
            defaults.removeObject(forKey: key)
        }
        defaults.set(currentVersion, forKey: versionKey)
    }
}
