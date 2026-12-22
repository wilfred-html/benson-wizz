import Foundation

/// Remembers, in memory only, what the last commands did, so "save that as a skill" knows what to save.
///
/// Every finished command is one entry, whether Benson planned it or it was an instant one ("open Slack"). Nothing here
/// is written to disk; a skill is made only when the user asks for one.
@MainActor
public final class SkillRecorder {
    public static let shared = SkillRecorder()

    public struct Entry: Sendable, Equatable {
        public let command: String
        public var steps: [SemanticStep]
        public let start: Date
        public var end: Date
        /// False when the task was stopped or failed on the way.
        public var completed: Bool
        /// Set when the command ran a saved skill.
        public var skillName: String?
        let number: Int
    }

    public struct Selection: Sendable, Equatable {
        public var steps: [SemanticStep]
        public var commands: [String]
        /// A recent command that is not in the skill because it did not finish.
        public var leftOut: String?
        let numbers: [Int]
    }

    /// Commands closer together than this belong to one thing the user was doing.
    public static let maxGapSeconds: TimeInterval = 180
    public static let maxCommands = 15
    public static let maxSteps = 60
    private static let maxEntries = 60

    public private(set) var entries: [Entry] = []
    private var current: Entry?
    private var lookedSomethingUp = false
    private var nextNumber = 1
    private var saved: Selection?
    /// Replaced in tests.
    public var now: @MainActor () -> Date = { Date() }

    private let isOn: () -> Bool

    public init(isOn: @escaping () -> Bool = { SkillStore.shared.isOn() }) { self.isOn = isOn }

    // MARK: - Recording

    /// A planned task starts. Tasks that did not come from the user are never recorded.
    /// `done` are the steps a saved skill did before the planner took over, so the whole of it can be saved again.
    public func begin(command: String, fromUser: Bool = true, skill: String? = nil, done: [SemanticStep] = []) {
        if current != nil { finish(completed: false) }
        guard fromUser, isOn() else { return }
        lookedSomethingUp = false
        current = Entry(command: command, steps: done, start: now(), end: now(), completed: false, skillName: skill, number: takeNumber())
    }

    /// One step of the running task worked.
    public func record(_ action: ActionStep, context: SkillStepBuilder.Context = .init()) {
        guard let command = current?.command else { return }
        var context = context
        context.command = command
        context.afterLookup = lookedSomethingUp
        if SkillStepBuilder.lookupOps.contains(action.op) { lookedSomethingUp = true }
        switch SkillStepBuilder.build(action, context: context) {
        case .nothing: break
        case .step(let step): append(step)
        case .look(let why):
            append(SemanticStep(op: "look", app: context.app, command: safeCommand(command), note: why))
        }
    }

    public func record(_ step: SemanticStep) {
        append(step)
    }

    private func append(_ step: SemanticStep) {
        guard current != nil else { return }
        current?.steps.append(step)
    }

    public func finish(completed: Bool) {
        guard var entry = current else { return }
        current = nil
        guard !entry.steps.isEmpty else { return }
        entry.end = now()
        entry.completed = completed
        add(entry)
    }

    /// An instant command ran. `steps` is empty when all that is known is what the user said.
    public func instant(command: String, steps: [SemanticStep], app: String? = nil) {
        var steps = steps
        if steps.isEmpty {
            steps = [safeCommand(command) == nil
                ? SemanticStep(op: "look", app: app, note: "it had something private in it")
                : SemanticStep(op: "instant", app: app, command: command)]
        }
        add(Entry(command: command, steps: steps, start: now(), end: now(), completed: true, skillName: nil, number: takeNumber()))
    }

    /// An instant command finished. `actions` are its exact steps when they are known; otherwise the words themselves
    /// are repeated, unless they were about Benson, or answered with text.
    public func noteInstant(command: String, reply: String, actions: [ActionStep], app: String?) {
        guard isOn() else { return }
        if !actions.isEmpty {
            var steps: [SemanticStep] = []
            for action in actions {
                switch SkillStepBuilder.build(action, context: .init(app: app, siteWasAsked: true, command: command)) {
                case .step(let step): steps.append(step)
                case .look(let why): steps.append(SemanticStep(op: "look", app: app, command: safeCommand(command), note: why))
                case .nothing: break
                }
            }
            if !steps.isEmpty { instant(command: command, steps: steps) }
            return
        }
        guard reply.isEmpty, !Self.isAboutBenson(command) else { return }
        instant(command: command, steps: [], app: Self.isAboutTheMac(command) ? nil : app)
    }

    /// Commands for Benson itself (sleep, a new session, its drawings and numbers, recording) are not part of a task.
    static func isAboutBenson(_ command: String) -> Bool {
        let low = SkillStore.normalizeName(command)
        let words = Set(SkillText.words(low))
        if WakeAndSTTManager.isDirectSleepCommand(low, wakeWord: "benson") || VoiceLexicon.active.sleepExact.contains(low) { return true }
        if ScreenRecorderEngine.parseCommand(low) != nil || ElementHintSession.parseOverlayTrigger(low) != nil { return true }
        if LocalWatcherManager.isCancelWatchersCommand(low) || LocalWatcherManager.parseWatchCommand(low) != nil { return true }
        if JarvisMemoryStore.parseVoiceCommand(low) != nil || JarvisShortcutStore.parseVoiceCommand(low) != nil { return true }
        if PausePolicy.isResumeCommand(low, wakeWord: "benson") { return true }
        return !words.isDisjoint(with: ["session", "listening", "listen", "drawings", "drawing", "background", "effort", "numbers", "benson", "rewind"])
            || ["show last reply", "repeat that", "clear screen", "stop", "cancel", "abort"].contains(low)
    }

    /// Volume, music and the like work in every app.
    static func isAboutTheMac(_ command: String) -> Bool {
        !Set(SkillText.words(command)).isDisjoint(with: [
            "volume", "mute", "unmute", "louder", "quieter", "brightness", "brighter", "dimmer", "play", "pause", "music", "song", "track",
            "screenshot", "dark", "light", "wifi", "bluetooth", "lock", "desktop", "mission", "sound"
        ])
    }

    /// A saved skill ran by itself, from start to end.
    public func skillRan(_ skill: BensonSkill, command: String) {
        add(Entry(command: command, steps: skill.steps, start: now(), end: now(), completed: true, skillName: skill.name, number: takeNumber()))
    }

    /// The user took a task back ("undo all of that").
    public func forget(_ command: String?) {
        if let i = entries.lastIndex(where: { $0.command == command }) { entries.remove(at: i) }
    }

    public func clear() {
        entries = []
        current = nil
        saved = nil
    }

    private func add(_ entry: Entry) {
        entries.append(entry)
        if entries.count > Self.maxEntries { entries.removeFirst(entries.count - Self.maxEntries) }
    }

    private func takeNumber() -> Int {
        defer { nextNumber += 1 }
        return nextNumber
    }

    private func safeCommand(_ command: String) -> String? {
        SkillSecrets.isSecret(command, label: nil, role: nil, command: "") || SkillSecrets.mentionsSecret(command) ? nil : SkillText.short(command, 200)
    }

    // MARK: - What belongs in a skill

    /// The commands a new skill is made from.
    ///
    /// "What we just did" is the run of commands up to now, back to the first longer pause, the last skill that was
    /// saved or the last skill that ran. "The last two things" and "everything we did today" say it themselves.
    public func selection(_ scope: SkillScope) -> Selection? {
        // Right after saving, the same thing can be saved again (another name, a misheard one).
        let done = entries.filter(\.completed)
        guard let last = done.last else { return nil }
        if case .recent = scope, var again = saved, again.numbers.last == last.number {
            again.leftOut = entries.last { !$0.completed && $0.number > last.number }.flatMap { safeCommand($0.command) }
            return again
        }

        var picked: [Entry] = []
        switch scope {
        case .last(let count):
            picked = Array(done.suffix(max(1, count)))
        case .everything:
            picked = done.filter { $0.skillName == nil }
            if picked.isEmpty { picked = [last] }
        case .recent:
            picked = [last]
            if last.skillName == nil {
                let alreadySaved = Set(saved?.numbers ?? [])
                for entry in done.dropLast().reversed() {
                    guard entry.skillName == nil, !alreadySaved.contains(entry.number), picked.count < Self.maxCommands,
                          picked[0].start.timeIntervalSince(entry.end) <= Self.maxGapSeconds else { break }
                    picked.insert(entry, at: 0)
                }
            }
        }

        let firstNumber = picked[0].number
        let leftOut = entries.last { !$0.completed && $0.number > firstNumber }
            ?? entries.last { !$0.completed && $0.number > last.number }
        let commands = picked.compactMap { safeCommand($0.command) }
        return Selection(
            steps: Self.tidied(picked.flatMap(\.steps)), commands: commands,
            leftOut: leftOut.flatMap { safeCommand($0.command) }, numbers: picked.map(\.number)
        )
    }

    /// Notes that these commands are in a skill now, so the next one starts after them.
    public func markSaved(_ selection: Selection) {
        saved = selection
    }

    /// Leaves out what a replay does not need: the same thing twice in a row, and waiting for text when the next step
    /// waits for its own target anyway.
    static func tidied(_ steps: [SemanticStep]) -> [SemanticStep] {
        var out: [SemanticStep] = []
        let repeatable: Set<String> = ["open_app", "open_url", "arrange_window", "focus_window", "switch_tab", "look", "open_system_settings"]
        for (i, step) in steps.enumerated() {
            if step.op == "wait_for" {
                guard i + 1 < steps.count, ["key", "hotkey", "type_text", "scroll", "instant"].contains(steps[i + 1].op) else { continue }
            }
            if let last = out.last, repeatable.contains(step.op), last == step { continue }
            out.append(step)
        }
        return out
    }
}
