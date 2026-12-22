import Foundation

/// Behaviour that used to be a setting and now just works. Each one is fixed, or follows another setting or
/// what is installed; none has a switch, and `SettingsMigration` deleted the values people had saved. The names
/// stay so the code that reads them did not change.
public extension AppState {
    // MARK: Voice

    /// Earlybird hears the wake phrase and the voice pack transcribes commands; Apple's on-device speech
    /// recognition takes over only when the Earlybird weights are missing. For a language the voice pack does not
    /// cover, Apple's speech recognition transcribes commands in that language (see `SpeechLanguagePlan`).
    var sttMode: STTProviderMode { isEarlybirdAvailable ? .earlybird : .appleLocal }

    /// Always on: follow-ups that sound like talk with someone else are dropped on this Mac.
    var useLocalAddresseeFilter: Bool { true }

    /// Always on, with or without echo cancellation: while another app plays sound the microphone can hear, follow-ups
    /// need the wake word (`OpenMicMediaPolicy`). The bar and the menu bar panel say so when it happens.
    var requireWakeWordDuringMedia: Bool { true }

    /// Always on: listening pauses while the Mac is locked or the display sleeps.
    var pauseListeningWhenLocked: Bool { true }

    /// Always on: Silero speech detection (downloaded with the voice pack; basic detection covers the gap).
    var useSileroVAD: Bool { true }

    /// "Remember recent Mac audio" keeps the last 90 seconds.
    var systemAudioBufferSeconds: Int { 90 }

    // MARK: Model

    /// Always on: a step that stalls thinks harder for one turn.
    var autoEffortBump: Bool { true }

    /// Part of Thorough: hard or stuck turns go to the deep model (Sonnet 5.5 or Sol). Fast and Balanced never do.
    var useDeepEscalation: Bool { SimpleEffortLevel(effort: reasoningEffort) == .thorough }

    /// On exactly when a helper key that runs the open-mic check (Gemini Decision 2 or Jev Turbo) is saved: the
    /// model starts while that check runs.
    var useSpeculativeTriageOverlap: Bool { hasGeminiDecisionKey || hasJevKey }

    /// The last 3 screenshots stay in the conversation.
    var screenshotHistoryTurns: Int { 3 }

    /// Screenshots show the whole display, which gives the model context.
    var preferActiveWindowCrop: Bool { false }

    // MARK: Privacy & Safety

    /// Always on. The Hidden apps and sites list is the control people need.
    var enablePrivacyShield: Bool { true }

    /// Always on: Benson's own scripts for switching apps and reusing browser tabs ("Instant app and tab
    /// shortcuts"). Separate from "Terminal and AppleScript commands" (`allowShellCommands`).
    var enableShellAndAppleScript: Bool { true }

    /// The browser's debugging port for background browser control: read from the browser's
    /// `DevToolsActivePort` file, else 9222.
    var cdpPort: Int { CDPPortDiscovery.port() }
}

/// Finds the debugging port a Chromium browser was started with, from the `DevToolsActivePort` file it writes in
/// its profile folder (first line: the port). Falls back to 9222, the usual `--remote-debugging-port`.
public enum CDPPortDiscovery {
    public static let defaultPort = 9222

    /// Profile folders under `~/Library/Application Support` that hold `DevToolsActivePort`.
    static let profileFolders = [
        "Google/Chrome", "Google/Chrome Beta", "Google/Chrome Canary", "BraveSoftware/Brave-Browser",
        "Microsoft Edge", "Arc/User Data", "Chromium", "Vivaldi"
    ]

    private static let cache = CacheBox()

    private final class CacheBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (port: Int, at: Date)?
        func get(maxAge: TimeInterval) -> Int? {
            lock.withLock { value.flatMap { Date().timeIntervalSince($0.at) < maxAge ? $0.port : nil } }
        }
        func set(_ port: Int) { lock.withLock { value = (port, Date()) } }
    }

    /// The port in use, read at most every few seconds.
    public static func port() -> Int {
        if let cached = cache.get(maxAge: 5) { return cached }
        let found = discover(
            in: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        ) ?? defaultPort
        cache.set(found)
        return found
    }

    /// The port in the most recently written `DevToolsActivePort` under `supportFolder`, or nil.
    static func discover(in supportFolder: URL, fileManager: FileManager = .default) -> Int? {
        var best: (port: Int, modified: Date)?
        for folder in profileFolders {
            let file = supportFolder.appendingPathComponent(folder).appendingPathComponent("DevToolsActivePort")
            guard let text = try? String(contentsOf: file, encoding: .utf8),
                  let port = parse(text) else { continue }
            let modified = (try? fileManager.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? .distantPast
            if best == nil || modified > best!.modified {
                best = (port, modified)
            }
        }
        return best?.port
    }

    /// The port on the first line of a `DevToolsActivePort` file, when it is a usable local port.
    public static func parse(_ text: String) -> Int? {
        guard let first = text.split(whereSeparator: \.isNewline).first,
              let port = Int(first.trimmingCharacters(in: .whitespaces)),
              (1024...65535).contains(port) else { return nil }
        return port
    }
}
