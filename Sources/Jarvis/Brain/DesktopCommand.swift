import Foundation

/// "Switch back to my desktop", "show the desktop", "minimise everything": done on this Mac, with no model call.
///
/// From an app's full-screen Space it goes to an ordinary desktop; on an ordinary desktop it uncovers the desktop. It
/// presses no keys, so it does not depend on shortcuts the user may have changed or switched off. Every method is
/// checked against what macOS reports afterwards, and the next one is tried when nothing came of it.
public enum DesktopCommand {

    // MARK: - The words

    private static let leadIns: Set<String> = [
        "now", "then", "please", "just", "and", "so", "okay", "ok", "hey", "benson", "can", "could", "would", "you", "quickly"
    ]
    private static let courtesies: [[String]] = [
        ["for", "me"], ["real", "quick"], ["right", "now"], ["thank", "you"], ["please"], ["now"], ["again"], ["quick"],
        ["quickly"], ["thanks"]
    ]

    /// Getting there: "switch back to", "go to", "take me back to", "back to".
    private static let ways: Set<String> = [
        "switch to", "switch back to", "switch over to", "go to", "go back to", "get back to", "get to", "jump to",
        "jump back to", "return to", "come back to", "head to", "head back to", "move to", "move back to", "back to",
        "take me to", "take me back to", "bring me to", "bring me back to", "get me to", "get me back to",
        "send me to", "send me back to", "put me on", "put me back on", "show", "show me", "reveal", "bring up", "pull up"
    ]
    private static let desktops: Set<String> = [
        "desktop", "my desktop", "the desktop", "our desktop", "desk top", "my desk top", "the desk top",
        "the mac desktop", "my mac desktop", "the normal desktop", "my normal desktop"
    ]
    private static let minimising: Set<String> = ["minimise", "minimize", "hide"]
    private static let everything: Set<String> = [
        "everything", "all windows", "all the windows", "all my windows", "all of my windows", "all of the windows",
        "all these windows", "every window", "all apps", "all the apps", "all my apps", "all open windows"
    ]

    /// True when `command`, whole, asks for the desktop. The name has to end the sentence and stand alone: "the Claude
    /// desktop app", "my desktop folder", "the desktop site", "GitHub Desktop" and "desktop 2" are something else.
    public static func matches(_ command: String) -> Bool {
        var words = command.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "'") })
            .map(String.init)
        guard words.count <= 14 else { return false }
        while words.count > 1, leadIns.contains(words[0]) { words.removeFirst() }
        var trimmed = true
        while trimmed {
            trimmed = false
            for tail in courtesies where words.count > tail.count && Array(words.suffix(tail.count)) == tail {
                words.removeLast(tail.count)
                trimmed = true
                break
            }
        }
        let said = words.joined(separator: " ")
        for desktop in desktops where said.hasSuffix(" " + desktop) {
            if ways.contains(String(said.dropLast(desktop.count + 1))) { return true }
        }
        guard let first = words.first, minimising.contains(first) else { return false }
        return everything.contains(words.dropFirst().joined(separator: " "))
    }

    /// What a model may name as an app to open when it means the desktop.
    public static func isDesktopTarget(_ target: String) -> Bool {
        let name = target.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return desktops.contains(name) || name == "show desktop"
    }

    // MARK: - What macOS reports

    public struct ScreenState: Equatable, Sendable {
        /// The Space in front belongs to a full-screen app.
        public var inFullScreenSpace: Bool
        /// How much of the screen windows cover, 0 to 1. Nil when it could not be read.
        public var covered: Double?
        /// A coarse picture of the screen (`ScreenVisionEngine.currentRingHash`), 0 when there is none.
        public var picture: UInt64

        public init(inFullScreenSpace: Bool, covered: Double? = nil, picture: UInt64 = 0) {
            self.inFullScreenSpace = inFullScreenSpace
            self.covered = covered
            self.picture = picture
        }
    }

    // MARK: - How

    public enum Method: String, Sendable, Equatable {
        /// Brings the Finder forward: macOS follows it to a desktop.
        case finder
        /// The same as clicking the Finder in the Dock, which opens a window on a desktop when it has none.
        case finderWindow
        /// Takes the app in front out of full screen, back to its desktop.
        case leaveFullScreen
        /// macOS's own Show Desktop, asked for directly instead of through its shortcut.
        case showDesktop
        /// Hides every app's windows.
        case hideApps
    }

    public static func methods(from state: ScreenState) -> [Method] {
        if state.inFullScreenSpace { return [.finder, .finderWindow, .leaveFullScreen] }
        // Nothing covers it: Show Desktop would bring the windows back.
        if let covered = state.covered, covered <= clearlyUncovered { return [] }
        return [.showDesktop, .hideApps]
    }

    /// Up to this much of the screen may still be covered (a small window's edge, a floating panel).
    static let clearlyUncovered = 0.05
    /// Bits of the coarse picture that differ when most of the screen does.
    static let differentPictureBits = 14

    /// Whether `now` is what was asked for, going by the state and never by words on screen.
    public static func succeeded(from before: ScreenState, now: ScreenState) -> Bool {
        if now.inFullScreenSpace { return false }
        if before.inFullScreenSpace { return true }
        if let covered = now.covered {
            if covered <= clearlyUncovered { return true }
            if let was = before.covered, was > 0, covered < was * 0.3 { return true }
        }
        guard before.picture != 0, now.picture != 0 else { return false }
        return (before.picture ^ now.picture).nonzeroBitCount >= differentPictureBits
    }

    public enum Outcome: Equatable, Sendable {
        case alreadyThere
        case done(Method)
        case failed(stillFullScreen: Bool)

        public var worked: Bool {
            if case .failed = self { return false }
            return true
        }

        /// Said when it did not work; nothing is said when it did.
        public var reply: String {
            switch self {
            case .alreadyThere, .done: return ""
            case .failed(let stillFullScreen):
                return stillFullScreen
                    ? "I couldn't get out of the full-screen app."
                    : "I couldn't show your desktop."
            }
        }

        /// The result line a model reads.
        public var detail: String {
            switch self {
            case .alreadyThere: return "the desktop was already showing"
            case .done: return "on the desktop now (checked)"
            case .failed(let stillFullScreen):
                return stillFullScreen ? "still in the full-screen Space" : "windows still cover the desktop"
            }
        }
    }

    /// A Space change animates for most of a second.
    static let checkSeconds = 1.3
    static let checkEverySeconds = 0.06

    /// Tries each method in turn until the state says it worked.
    @MainActor
    public static func run(on desktop: any DesktopActing) async -> Outcome {
        let before = await desktop.state()
        let methods = methods(from: before)
        guard !methods.isEmpty else { return .alreadyThere }
        var last = before
        for method in methods {
            guard !Task.isCancelled else { break }
            guard await desktop.perform(method) else { continue }
            var waited = 0.0
            while waited < checkSeconds {
                last = await desktop.state()
                if succeeded(from: before, now: last) { return .done(method) }
                await desktop.pause(seconds: checkEverySeconds)
                waited += checkEverySeconds
            }
        }
        return .failed(stillFullScreen: last.inFullScreenSpace)
    }
}

/// What `DesktopCommand.run` does to the Mac, behind a protocol so tests never switch a Space or move a window.
@MainActor
public protocol DesktopActing {
    func state() async -> DesktopCommand.ScreenState
    /// False when this method cannot be tried here.
    func perform(_ method: DesktopCommand.Method) async -> Bool
    func pause(seconds: Double) async
}
