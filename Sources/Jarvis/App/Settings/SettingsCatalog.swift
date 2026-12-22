import Foundation

/// The pages of the Settings window, in sidebar order.
public enum SettingsPage: String, CaseIterable, Identifiable, Sendable {
    case general
    case voice
    case modelAndKeys
    case permissions
    case privacy
    case localModels
    case activity
    case about

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .general: return "General"
        case .voice: return "Voice"
        case .modelAndKeys: return "Model & Keys"
        case .permissions: return "Permissions"
        case .privacy: return "Privacy & Safety"
        case .localModels: return "Local Models"
        case .activity: return "Activity"
        case .about: return "About"
        }
    }

    /// SF Symbol shown in the sidebar tile and the page header.
    public var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .voice: return "waveform"
        case .modelAndKeys: return "key.fill"
        case .permissions: return "hand.raised.fill"
        case .privacy: return "lock.shield.fill"
        case .localModels: return "internaldrive.fill"
        case .activity: return "chart.bar.fill"
        case .about: return "info.circle.fill"
        }
    }

    /// One plain line under the page title.
    public var summary: String {
        switch self {
        case .general: return "Startup, shortcuts, updates and memory."
        case .voice: return "How Benson hears you and how it answers."
        case .modelAndKeys: return "The model Benson thinks with and the keys it uses."
        case .permissions: return "What macOS lets Benson do, and the browser extension."
        case .privacy: return "What Benson can see, and when it asks first."
        case .localModels: return "Models stored on this Mac, and the space they use."
        case .activity: return "Spending, the activity log and diagnostics."
        case .about: return "Version, links, credits and licences."
        }
    }
}

/// One searchable setting: its name, the page it lives on, and other words people might type.
public struct SettingsSearchEntry: Identifiable, Hashable, Sendable {
    /// Stable anchor used to scroll to the row on its page.
    public let id: String
    public let title: String
    public let page: SettingsPage
    public let keywords: [String]
    /// True when the row sits under the page's "Show advanced" section.
    public let isAdvanced: Bool

    public init(id: String, title: String, page: SettingsPage, keywords: [String] = [], isAdvanced: Bool = false) {
        self.id = id
        self.title = title
        self.page = page
        self.keywords = keywords
        self.isAdvanced = isAdvanced
    }
}

/// Every searchable setting. Pages tag their rows with these entries so a search result can
/// scroll to the right row (and open "Show advanced" first when it is needed).
public enum SettingsIndex {
    private static func entry(
        _ id: String,
        _ title: String,
        _ page: SettingsPage,
        _ keywords: [String] = [],
        advanced: Bool = false
    ) -> SettingsSearchEntry {
        SettingsSearchEntry(id: id, title: title, page: page, keywords: keywords, isAdvanced: advanced)
    }

    // MARK: General
    public static let launchAtLogin = entry("general.launchAtLogin", "Launch at login", .general, ["startup", "login items", "start automatically", "open at login"])
    public static let commandBarShortcut = entry("general.commandBarShortcut", "Command bar shortcut", .general, ["hotkey", "notch bar", "keyboard", "option space", "type a command"])
    public static let alwaysShowCommandBar = entry("general.alwaysShowCommandBar", "Always show command bar", .general, ["type bar", "resting bar", "idle", "top bar", "position", "drag", "move", "status pill"])
    public static let pushToTalk = entry("general.pushToTalk", "Push to talk", .general, ["hold to talk", "ptt", "fn", "globe", "right option", "key"])
    public static let pushToTalkMode = entry("general.pushToTalkMode", "Push-to-talk mode", .general, ["smart dictation", "voice command", "ptt"])
    public static let updateAutomatically = entry("general.updateAutomatically", "Update automatically", .general, ["auto update", "automatic updates", "install updates", "upgrade"])
    public static let updates = entry("general.updates", "Updates", .general, ["version", "release", "download", "new version", "github"])
    public static let skills = entry("general.skills", "Skills", .general, ["saved skills", "macros", "repeat a task", "automation", "rename", "delete", "automatic", "turn off"])
    public static let personalMemory = entry("general.personalMemory", "Personal memory", .general, ["memory.md", "remember", "instructions", "preferences", "clear", "turn off"])
    public static let voiceShortcuts = entry("general.voiceShortcuts", "Voice shortcuts", .general, ["shortcuts.md", "when i say", "macros", "clear"])
    public static let thingsToTry = entry("general.thingsToTry", "Things to try", .general, ["examples", "help", "tips", "how to stop", "commands", "demo"])
    public static let stopShortcut = entry("general.stopShortcut", "Stop shortcut", .general, ["abort", "escape", "esc twice", "halt", "cancel", "hotkey"], advanced: true)
    public static let rerunSetup = entry("general.rerunSetup", "Run setup again", .general, ["onboarding", "welcome", "first run", "voice pack", "demo"], advanced: true)
    public static let mcpServer = entry("general.mcpServer", "MCP server", .general, ["claude code", "cursor", "codex", "config", "integration", "--mcp"], advanced: true)

    // MARK: Voice
    public static let wakePhrase = entry("voice.wakePhrase", "Wake phrase", .voice, ["wake word", "hey benson", "name", "trigger", "custom"])
    public static let voicePack = entry("voice.voicePack", "Voice pack", .voice, ["speech recognition", "speech engine", "parakeet", "earlybird", "apple speech", "language", "languages", "download", "accuracy", "transcription", "speech detection", "silero"])
    public static let transcription = entry("voice.transcription", "Transcription", .voice, ["cloud", "hybrid", "on this mac", "openrouter", "elevenlabs", "scribe", "speech to text", "accuracy", "accurate", "private"])
    public static let replyVoice = entry("voice.replyVoice", "Speak replies", .voice, ["reply voice", "spoken replies", "tts", "text to speech", "system voice", "darian", "speak"])
    public static let soundChimes = entry("voice.chimes", "Sound chimes", .voice, ["sounds", "chime", "beep", "audio cues"])
    public static let microphone = entry("voice.microphone", "Microphone", .voice, ["input device", "mic", "audio input", "airpods", "bluetooth", "headset", "built-in mic", "call mode"])
    public static let voiceID = entry("voice.voiceID", "Voice ID", .voice, ["speaker verification", "speaker recognition", "my voice", "enroll", "fingerprint"])
    public static let echoCancellation = entry("voice.echoCancellation", "Echo cancellation", .voice, ["speech enhancer", "localvqe", "speakers", "music", "media", "aec"], advanced: true)
    public static let rememberMacAudio = entry("voice.rememberMacAudio", "Remember recent Mac audio", .voice, ["system audio", "buffer", "what did they say", "transcribe"], advanced: true)

    // MARK: Model & Keys
    public static let provider = entry("model.provider", "Provider", .modelAndKeys, ["anthropic", "openai", "openrouter", "local", "custom", "claude", "gpt", "api", "model", "ollama", "lm studio"])
    public static let apiKey = entry("model.apiKey", "API key", .modelAndKeys, ["key", "keychain", "token", "secret", "verify", "sk-"])
    public static let openRouterModel = entry("model.openRouterModel", "OpenRouter model", .modelAndKeys, ["model picker", "price", "models", "catalog"])
    public static let openRouterSignIn = entry("model.openRouterSignIn", "Sign in with OpenRouter", .modelAndKeys, ["openrouter", "log in", "login", "oauth", "account", "key"])
    public static let customEndpoint = entry("model.customEndpoint", "Local or custom endpoint", .modelAndKeys, ["ollama", "lm studio", "mlx", "omlx", "vllm", "vercel", "base url", "model id", "local model", "self-hosted"])
    public static let effort = entry("model.effort", "Effort", .modelAndKeys, ["reasoning", "thinking", "fast", "balanced", "thorough", "speed", "deep model", "sonnet", "sol", "boost"])
    public static let clickCoordinates = entry("model.clickCoordinates", "Click coordinates", .modelAndKeys, ["pixels", "0-1000", "normalized", "custom model", "grounding"], advanced: true)
    public static let numberedMarks = entry("model.numberedMarks", "Numbered marks", .modelAndKeys, ["set of marks", "labels", "custom model", "click by number"], advanced: true)
    public static let openAITerra = entry("model.openAITerra", "GPT-6.1 Terra for screenshots", .modelAndKeys, ["openai", "vision", "terra"], advanced: true)
    public static let serverWebSearch = entry("model.serverWebSearch", "Server-side web search", .modelAndKeys, ["search", "web", "anthropic"], advanced: true)
    public static let helperKeys = entry("model.helperKeys", "Helper keys", .modelAndKeys, ["gemini", "jev", "typesafe", "google ai studio", "speed", "accuracy"], advanced: true)

    public static let hermesAddress = entry("model.hermesAddress", "Wiz address", .modelAndKeys, ["hermes", "server", "vps", "tailscale", "remote agent", "connect"])
    public static let hermesKey = entry("model.hermesKey", "Wiz key", .modelAndKeys, ["hermes", "api_server_key", "keychain", "remote agent"])
    public static let hermesContext = entry("model.hermesContext", "Share context with Wiz", .modelAndKeys, ["hermes", "telegram", "memory", "history", "sync"])

    // MARK: Permissions
    public static let micPermission = entry("permissions.microphone", "Microphone access", .permissions, ["permission", "mic", "privacy", "allow"])
    public static let accessibilityPermission = entry("permissions.accessibility", "Accessibility access", .permissions, ["permission", "click", "type", "control", "allow"])
    public static let screenRecordingPermission = entry("permissions.screenRecording", "Screen Recording access", .permissions, ["permission", "screen capture", "see the screen", "allow"])
    public static let speechPermission = entry("permissions.speech", "Speech Recognition access", .permissions, ["permission", "apple speech", "dictation", "language", "allow"])
    public static let inputMonitoringPermission = entry("permissions.inputMonitoring", "Keyboard shortcuts access", .permissions, ["input monitoring", "esc twice", "push to talk", "event tap", "allow"])
    public static let browserExtension = entry("permissions.browserExtension", "Browser extension", .permissions, ["chrome", "brave", "edge", "arc", "vivaldi", "web pages", "extension", "connected"])

    // MARK: Privacy & Safety
    public static let hiddenApps = entry("privacy.hiddenApps", "Hidden apps and sites", .privacy, ["privacy shield", "blocked apps", "exclude", "1password", "bank", "banking", "password manager", "websites", "domains", "redact", "mask", "privacy"])
    public static let stealthOnScreenShare = entry("privacy.stealth", "Hide Benson when sharing your screen", .privacy, ["stealth", "zoom", "meet", "discord", "screen share"])
    public static let confirmRiskyActions = entry("privacy.confirmRisky", "Confirm before risky actions", .privacy, ["confirmation", "delete", "send", "safety", "message", "always allow", "deny"])
    public static let terminalCommands = entry("privacy.terminal", "Terminal and AppleScript commands", .privacy, ["shell", "scripts", "applescript", "terminal"], advanced: true)
    public static let backgroundMode = entry("privacy.backgroundMode", "Background mode", .privacy, ["cursor", "mouse", "accessibility", "scripts"], advanced: true)
    public static let browserCDP = entry("privacy.browserCDP", "Background browser control", .privacy, ["cdp", "chrome", "brave", "arc", "debug port", "devtools"], advanced: true)

    // MARK: Local Models
    public static let localVoicePack = entry("models.voicePack", "Voice pack", .localModels, ["parakeet", "speech detection", "silero", "smart turn", "download", "delete", "disk", "storage", "speech model"])
    public static let localVoiceID = entry("models.voiceID", "Voice ID model", .localModels, ["speaker", "wespeaker", "delete", "disk"])
    public static let localEchoCancellation = entry("models.echoCancellation", "Echo cancellation model", .localModels, ["localvqe", "delete", "disk"])

    // MARK: Activity
    public static let spending = entry("activity.spending", "Spending", .activity, ["cost", "usd", "price", "tokens", "30 days", "money", "usage", "cache"])
    public static let dailySpendingLimit = entry("activity.dailyLimit", "Daily spending limit", .activity, ["budget", "cost", "limit", "money", "spend", "cap", "runaway"])
    public static let activityLog = entry("activity.log", "Activity log", .activity, ["log", "history", "recent", "events", "clear"])
    public static let diagnostics = entry("activity.diagnostics", "Copy diagnostics", .activity, ["report", "bug", "github issue", "timings", "debug", "memory", "ram"])

    // MARK: About
    public static let version = entry("about.version", "Version", .about, ["about", "build", "release"])
    public static let links = entry("about.links", "Links", .about, ["github", "website", "source code", "issues", "report a problem"])
    public static let credits = entry("about.credits", "Credits and licences", .about, ["license", "licence", "open source", "attribution", "earlybird", "fluidaudio", "darian"])

    /// Every entry, in page order. Settings added by other features append their own entries here.
    public static let all: [SettingsSearchEntry] = [
        launchAtLogin, commandBarShortcut, alwaysShowCommandBar, pushToTalk, pushToTalkMode,
        updateAutomatically, updates, skills, personalMemory, voiceShortcuts, thingsToTry, stopShortcut, rerunSetup, mcpServer,

        wakePhrase, voicePack, transcription, replyVoice, soundChimes, microphone, voiceID, echoCancellation, rememberMacAudio,

        provider, apiKey, openRouterSignIn, openRouterModel, customEndpoint, effort,
        hermesAddress, hermesKey, hermesContext, clickCoordinates,
        numberedMarks, openAITerra, serverWebSearch, helperKeys,

        micPermission, accessibilityPermission, screenRecordingPermission, speechPermission,
        inputMonitoringPermission, browserExtension,

        hiddenApps, stealthOnScreenShare, confirmRiskyActions, terminalCommands, backgroundMode, browserCDP,

        localVoicePack, localVoiceID, localEchoCancellation,
    ] + LocalClickModelSlot.searchEntries + [
        spending, dailySpendingLimit, activityLog, diagnostics,

        version, links, credits,
    ]

    /// The entries whose rows the current provider shows. Rows for one provider (the OpenRouter model, the
    /// custom endpoint, GPT-6.1 Terra, server-side web search, numbered marks) are left out for the others, so a
    /// search never points at a row that is not there.
    public static func visibleEntries(
        provider: LLMProviderChoice,
        openRouterModelID: String,
        in entries: [SettingsSearchEntry] = all
    ) -> [SettingsSearchEntry] {
        entries.filter { isVisible($0, provider: provider, openRouterModelID: openRouterModelID) }
    }

    public static func isVisible(_ entry: SettingsSearchEntry, provider: LLMProviderChoice, openRouterModelID: String) -> Bool {
        switch entry.id {
        case openRouterModel.id, openRouterSignIn.id:
            return provider == .openRouter
        case customEndpoint.id, clickCoordinates.id:
            return provider == .custom
        case openAITerra.id:
            return provider == .openAI
        case serverWebSearch.id:
            return provider == .anthropic || provider == .auto
        case numberedMarks.id:
            return usesNonClaudeModel(provider: provider, openRouterModelID: openRouterModelID)
        default:
            return true
        }
    }

    /// True for a local or custom model, or a model on OpenRouter that is not Claude: the routes that can draw
    /// numbered marks on screenshots.
    public static func usesNonClaudeModel(provider: LLMProviderChoice, openRouterModelID: String) -> Bool {
        switch provider {
        case .custom: return true
        case .openRouter: return !OpenRouterCatalog.usesAnthropicMessagesAPI(modelID: openRouterModelID)
        case .anthropic, .openAI, .auto: return false
        }
    }

    public static func entry(withID id: String) -> SettingsSearchEntry? {
        all.first { $0.id == id }
    }
}

/// The search behind the Settings sidebar. Pure, so it can be tested without any UI.
public enum SettingsSearch {
    /// Lowercased, accent-free, single-spaced text for matching.
    public static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    /// The words of a query, normalized. An empty or blank query has no tokens.
    public static func tokens(_ query: String) -> [String] {
        normalized(query).split(separator: " ").map(String.init)
    }

    /// True when every word of the query appears in the setting's name or its other words.
    /// Page names are matched separately by `pages(matching:)`.
    public static func matches(_ entry: SettingsSearchEntry, query: String) -> Bool {
        let words = tokens(query)
        guard !words.isEmpty else { return false }
        let haystack = normalized(([entry.title] + entry.keywords).joined(separator: " "))
        return words.allSatisfy { haystack.contains($0) }
    }

    /// How well an entry matches (lower is better), or nil when it does not match.
    static func rank(_ entry: SettingsSearchEntry, query: String) -> Int? {
        guard matches(entry, query: query) else { return nil }
        let title = normalized(entry.title)
        let phrase = tokens(query).joined(separator: " ")
        if title.hasPrefix(phrase) { return 0 }
        let titleWords = title.split(separator: " ").map(String.init)
        let words = tokens(query)
        if words.allSatisfy({ word in titleWords.contains(where: { $0.hasPrefix(word) }) }) { return 1 }
        if words.allSatisfy({ title.contains($0) }) { return 2 }
        return 3
    }

    /// Settings that match the query, best matches first (ties keep page order). Empty for a blank query.
    public static func results(for query: String, in entries: [SettingsSearchEntry] = SettingsIndex.all) -> [SettingsSearchEntry] {
        entries.enumerated()
            .compactMap { offset, entry in rank(entry, query: query).map { (rank: $0, offset: offset, entry: entry) } }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
            .map(\.entry)
    }

    /// Pages to list in the sidebar: all of them for a blank query, otherwise the pages whose name
    /// matches (first), then those whose description matches, then those that hold a matching
    /// setting, each group in sidebar order.
    public static func pages(matching query: String, in entries: [SettingsSearchEntry] = SettingsIndex.all) -> [SettingsPage] {
        let words = tokens(query)
        guard !words.isEmpty else { return SettingsPage.allCases }
        let hits = Set(results(for: query, in: entries).map(\.page))
        func rank(_ page: SettingsPage) -> Int? {
            let title = normalized(page.title)
            if words.allSatisfy({ title.contains($0) }) { return 0 }
            let described = normalized(page.title + " " + page.summary)
            if words.allSatisfy({ described.contains($0) }) { return 1 }
            return hits.contains(page) ? 2 : nil
        }
        return SettingsPage.allCases.enumerated()
            .compactMap { offset, page in rank(page).map { (rank: $0, offset: offset, page: page) } }
            .sorted { ($0.rank, $0.offset) < ($1.rank, $1.offset) }
            .map(\.page)
    }
}
