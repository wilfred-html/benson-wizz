import Foundation

/// Keeps a skill's name from taking over something the user already says to Benson.
///
/// A skill runs when its name is said, so one called "save" or "open mail" would replace that command. Such a name is
/// refused when the skill is made or renamed, with a friendly question for another one.
public enum SkillNamePolicy {
    public enum Problem: Sendable, Equatable {
        case empty
        case tooLong
        /// It already does something ("save", "open mail", "stop").
        case alreadyACommand
        case voiceShortcut

        /// What Benson says, ending in a question.
        public func message(for name: String) -> String {
            let shown = "\u{201C}\(SkillText.short(name, 30))\u{201D}"
            switch self {
            case .empty: return "What should I call it?"
            case .tooLong: return "That is a long name. What should I call it, in a few words?"
            case .alreadyACommand: return "\(shown) already does something in Benson. What else should I call it?"
            case .voiceShortcut: return "\(shown) is already one of your voice shortcuts. What else should I call it?"
            }
        }
    }

    public static let maxWords = 6
    public static let maxCharacters = 48

    public static func problem(
        with name: String,
        wakeWord: String = "benson",
        shortcutTriggers: [String] = [],
        isInstalledApp: (String) -> Bool = SkillNamePolicy.isInstalledApp
    ) -> Problem? {
        let words = SkillText.words(name)
        guard !words.isEmpty, name.contains(where: \.isLetter) else { return .empty }
        if words.count > maxWords || name.count > maxCharacters { return .tooLong }
        if isOrdinaryCommand(name, wakeWord: wakeWord, isInstalledApp: isInstalledApp) { return .alreadyACommand }
        let plain = words.joined(separator: " ")
        if shortcutTriggers.contains(where: { SkillText.words($0).joined(separator: " ") == plain }) { return .voiceShortcut }
        return nil
    }

    /// Whether saying just this already means something to Benson.
    public static func isOrdinaryCommand(
        _ name: String,
        wakeWord: String = "benson",
        isInstalledApp: (String) -> Bool = SkillNamePolicy.isInstalledApp
    ) -> Bool {
        let low = SkillStore.normalizeName(name)
        let words = SkillText.words(low)
        guard let first = words.first else { return true }
        let plain = words.joined(separator: " ")

        // Yes, no, stop, continue, sleep, and Benson's own name.
        let voice = VoiceLexicon.active
        let answers = voice.stopWords.union(voice.confirmWords).union(voice.denyWords).union(voice.shortAnswerWords).union(voice.fillerWords)
        if words.count == 1, answers.contains(first) || commonVerbs.contains(first) { return true }
        if answers.contains(low) || voice.instantCommands.contains(low) || voice.sleepExact.contains(low) { return true }
        if PausePolicy.isResumeCommand(low, wakeWord: wakeWord) || WakeAndSTTManager.isDirectSleepCommand(low, wakeWord: wakeWord) { return true }
        if JarvisShortcutStore.isReservedTrigger(low, wakeWord: wakeWord) { return true }

        // Built-in instant commands.
        if builtInPhrases.contains(low) || builtInPhrases.contains(plain) || WakeAndSTTManager.shouldSkipCloudRefine(for: low) { return true }
        if JarvisOrchestrator.parseTabIndexDigit(from: low) != nil || JarvisOrchestrator.resolveDirectSearchURL(from: low) != nil
            || JarvisOrchestrator.parsePageFindQuery(from: low) != nil { return true }
        if DesktopCommand.matches(low) || DesktopCommand.isDesktopTarget(low) { return true }
        if LocalWatcherManager.isCancelWatchersCommand(low) || LocalWatcherManager.parseWatchCommand(low) != nil { return true }
        if JarvisMemoryStore.parseVoiceCommand(low) != nil || JarvisShortcutStore.parseVoiceCommand(low) != nil { return true }
        if ScreenRecorderEngine.parseCommand(low) != nil || ElementHintSession.parseOverlayTrigger(low) != nil { return true }
        if WakeAndSTTManager.parseLiveScroll(from: low, lastDirection: nil, inScrollFlow: false)?.isPureScroll == true { return true }
        if SkillLanguage.parse(low, names: [], wakeWord: wakeWord) != nil { return true }

        // "Open mail", "quit Slack": only when that app or site is really there, so "start my day" stays free.
        let target = Tier0Phrases.openTarget(fromCommand: low)
            ?? (["close", "quit", "exit", "kill"].contains(first) && words.count > 1 ? words.dropFirst().joined(separator: " ") : nil)
        if let target, !target.isEmpty {
            if WakeAndSTTManager.resolveSiteOrAppTarget(for: target) != nil || isInstalledApp(target) { return true }
        }
        // "Click send", "type hello", "search for shoes".
        return words.count > 1 && ["click", "press", "tap", "type", "dictate", "scroll", "google", "search"].contains(first)
    }

    public static func isInstalledApp(_ name: String) -> Bool {
        let file = name.trimmingCharacters(in: .whitespaces)
        guard !file.isEmpty, !file.contains("/") else { return false }
        return ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities"].contains {
            FileManager.default.fileExists(atPath: "\($0)/\(file).app")
        }
    }

    /// One word that is a request by itself.
    private static let commonVerbs: Set<String> = [
        "open", "close", "quit", "click", "press", "type", "search", "find", "send", "reply", "delete", "go", "back", "next", "previous",
        "down", "up", "left", "right", "help", "start", "run", "show", "hide", "print", "share", "submit", "select", "scroll", "zoom",
        "screenshot", "record", "dictate", "translate", "summarize", "summarise", "explain", "read", "write", "look", "wait", "skill", "skills"
    ]

    /// The phrases `tryLocalFastPath` answers by itself. `SkillNameTests` reads them from the source, so a new
    /// instant command can't be forgotten here.
    static let builtInPhrases: Set<String> = [
        "what time is it", "what's the time", "whats the time", "current time", "tell me the time", "what's the date",
        "whats the date", "what date is it", "what is today's date", "what's today's date", "what is the date", "today's date",
        "show last reply", "repeat that", "background mode on", "enable background mode", "turn on background mode",
        "background mode off", "disable background mode", "turn off background mode", "voice off", "voice replies off",
        "turn off voice", "mute voice", "disable voice", "voice pico", "use pico voice", "set voice to pico",
        "switch voice to pico", "voice nano", "use nano voice", "set voice to nano", "switch voice to nano", "voice clear",
        "use clear voice", "set voice to clear", "switch voice to clear", "voice on", "enable voice", "turn on voice",
        "voice replies on", "voice system", "use system voice", "set voice to system", "switch voice to system", "new session",
        "fresh start", "reset session", "clear session", "forget everything", "clear memory", "clear screen", "clear drawings",
        "erase drawings", "hide drawings", "clear annotations", "copy", "copy that", "cut", "cut that", "paste", "paste that",
        "undo", "undo that", "redo", "redo that", "select all", "save", "save file", "find next", "find previous", "address bar",
        "focus address bar", "scroll to top", "scroll to bottom", "next window", "new tab", "open new tab", "open a new tab",
        "open another tab", "new terminal tab", "open new terminal tab", "open a new terminal tab", "open another terminal tab",
        "open a new tab in terminal", "open a new tab in the terminal", "open a new terminal tab in the terminal",
        "open a new terminal tab in this terminal", "new window", "open new window", "open a new window", "new terminal window",
        "open new terminal window", "open a new terminal window", "close tab", "close this tab", "close the tab",
        "close current tab", "next tab", "switch tab", "right tab", "previous tab", "prev tab", "last tab", "left tab",
        "reopen tab", "reopen closed tab", "reopen last tab", "reopen the tab", "undo close tab", "zoom in", "make it bigger",
        "zoom out", "make it smaller", "reset zoom", "normal zoom", "actual size", "refresh", "reload", "reload page",
        "refresh page", "hard refresh", "hard reload", "go back", "go forward", "copy link", "copy url", "copy the link",
        "copy the url", "copy page url", "new incognito window", "open incognito", "open incognito window", "new private window",
        "open private window", "press enter", "hit enter", "enter", "return", "press escape", "escape", "switch app",
        "previous app", "switch window", "minimize", "minimize window", "minimize this window", "minimize app", "hide app",
        "hide window", "hide this app", "hide this window", "tile left", "snap left", "move window left", "window left half",
        "tile right", "snap right", "move window right", "window right half", "maximize window", "maximize this window",
        "fill screen", "pause", "play", "resume", "unpause", "pause video", "resume video", "play video", "unpause video",
        "pause the video", "play the video", "pause music", "resume music", "play music", "pause playback", "resume playback",
        "next track", "next song", "skip track", "skip song", "previous track", "previous song", "last track", "last song",
        "skip forward", "skip ahead", "skip 10 seconds", "forward 10 seconds", "rewind", "rewind 10 seconds", "skip back",
        "go back 10 seconds", "back 10 seconds", "full screen", "fullscreen", "go full screen", "make it full screen",
        "enter full screen", "exit full screen", "leave full screen", "captions", "captions on", "captions off", "toggle captions",
        "subtitles on", "subtitles off", "toggle subtitles", "volume up", "turn it up", "louder", "increase volume", "volume down",
        "turn it down", "quieter", "decrease volume", "mute", "mute audio", "mute sound", "unmute", "unmute audio",
        "brightness up", "brighter", "increase brightness", "screen brighter", "brightness down", "dimmer", "decrease brightness",
        "dim screen", "screen dimmer", "toggle dark mode", "switch theme", "dark mode on", "switch to dark mode",
        "enable dark mode", "dark mode off", "light mode", "switch to light mode", "disable dark mode", "take a screenshot",
        "take screenshot", "screenshot screen"
    ]
}
