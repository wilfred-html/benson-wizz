import Darwin
import Foundation

/// One replayable semantic step recorded from an executed task (no raw fragile pixels unless unavoidable).
public struct SemanticStep: Codable, Sendable, Equatable {
    public let op: String
    public let label: String?
    public let role: String?
    public let near: String?
    public let target: String?
    public let url: String?
    public let text: String?
    public let key: String?
    public let keys: [String]?
    public let expect: String?
    public let layout: String?
    /// App that was in front when the step was recorded, so a replay acts in the same place.
    public var app: String?
    /// `open_url`: the user asked for this site themselves, as they do again by asking for the skill.
    public var asked: Bool?
    /// A switch or checkbox: what it was set to. Already like that means there is nothing to press.
    public var state: String?
    /// `scroll`
    public var dx: Int?
    public var dy: Int?
    /// `instant`: a built-in command in the user's words. `shell`: the command. `look`: what the step was part of.
    public var command: String?
    /// `applescript`
    public var script: String?
    /// `mcp_call`
    public var server: String?
    public var tool: String?
    public var arguments: String?
    /// `type_text`: a text field had the keyboard when this was typed, so a replay waits for one.
    public var needsFocus: Bool?
    /// `look`: why the step can't be repeated by itself, in plain words.
    public var note: String?

    public init(
        op: String,
        label: String? = nil,
        role: String? = nil,
        near: String? = nil,
        target: String? = nil,
        url: String? = nil,
        text: String? = nil,
        key: String? = nil,
        keys: [String]? = nil,
        expect: String? = nil,
        layout: String? = nil,
        app: String? = nil,
        asked: Bool? = nil,
        state: String? = nil,
        dx: Int? = nil,
        dy: Int? = nil,
        command: String? = nil,
        script: String? = nil,
        server: String? = nil,
        tool: String? = nil,
        arguments: String? = nil,
        needsFocus: Bool? = nil,
        note: String? = nil
    ) {
        self.op = op
        self.label = label
        self.role = role
        self.near = near
        self.target = target
        self.url = url
        self.text = text
        self.key = key
        self.keys = keys
        self.expect = expect
        self.layout = layout
        self.app = app
        self.asked = asked
        self.state = state
        self.dx = dx
        self.dy = dy
        self.command = command
        self.script = script
        self.server = server
        self.tool = tool
        self.arguments = arguments
        self.needsFocus = needsFocus
        self.note = note
    }

    /// The repeatable form of an executed step, or nil when it has none (a click on something without a name).
    /// `SkillStepBuilder` says why, so the user can be told.
    public static func from(action: ActionStep, resolvedLabel: String? = nil) -> SemanticStep? {
        if case .step(let step) = SkillStepBuilder.build(action, context: .init(label: resolvedLabel)) { return step }
        return nil
    }

    /// `expecting` false leaves out what should be on screen afterwards, so a slow page is not taken for a failed step.
    public func toActionStep(expecting: Bool = true) -> ActionStep {
        ActionStep(
            op: op,
            dx: dx,
            dy: dy,
            text: text,
            key: key,
            keys: keys,
            target: target,
            url: url,
            script: script,
            command: op == "shell" ? command : nil,
            label: label,
            role: role,
            near: near,
            expect: expecting ? expect : nil,
            path: op == "reveal_in_finder" ? target : nil,
            server: server,
            tool: tool,
            arguments_json: arguments,
            layout: layout
        )
    }
}

/// Reusable saved skill built from a completed `ActionJournal` sequence.
/// IMPORTANT: `useAutomatically` is ALWAYS `false` by default: skills run by explicit name ONLY unless the
/// user explicitly enables automatic triggering on that specific skill!
public struct BensonSkill: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var triggerPhrases: [String]
    public var steps: [SemanticStep]
    /// Per-skill opt-in switch (STRICTLY `false` by default; no global auto-skills toggle).
    public var useAutomatically: Bool
    public var failureCount: Int
    public var flaggedNeedsReview: Bool
    public let createdAt: Date
    /// What the user said when the skill was made, for the planner if a step can't be found.
    public var commands: [String]?

    public static let failureFlagThreshold = 3

    public init(
        id: UUID = UUID(),
        name: String,
        triggerPhrases: [String] = [],
        steps: [SemanticStep],
        useAutomatically: Bool = false,
        failureCount: Int = 0,
        flaggedNeedsReview: Bool = false,
        createdAt: Date = Date(),
        commands: [String]? = nil
    ) {
        self.id = id
        self.name = name
        self.triggerPhrases = triggerPhrases
        self.steps = steps
        self.useAutomatically = useAutomatically
        self.failureCount = failureCount
        self.flaggedNeedsReview = flaggedNeedsReview
        self.createdAt = createdAt
        self.commands = commands
    }

    /// Steps Benson has to look at the screen for.
    public var lookSteps: Int { steps.filter { $0.op == "look" }.count }
}

/// Local JSON store for reusable user skills at `~/Library/Application Support/Benson/skills.json` (`0600`).
/// - Every newly saved skill defaults to `useAutomatically = false` (explicit name only).
/// - Zero global auto-match toggle (each skill controls its own `useAutomatically` switch).
/// - Skills NEVER bypass `SafetyGate`: every step runs as an ordinary `ActionStep` (`SkillRunner`), and the planner
///   takes over when something on screen can't be found.
/// - Only the user's own words make, change or run a skill (`SkillLanguage`), never text from a page or a message.
public final class SkillStore: @unchecked Sendable {
    public static let shared = SkillStore(fileURL: sharedFileURL())
    /// Posted on the main thread after a change, so an open Settings page follows.
    public static let didChange = Notification.Name("BensonSkillsDidChange")
    public static let maxSkills = 200
    public static let isOnKey = "jarvis.usesSkills"

    public enum RenameResult: Sendable, Equatable { case renamed, notFound, nameTaken }

    /// Tests and off-screen renders never touch the user's own skills.
    private static func sharedFileURL() -> URL? {
        guard NSClassFromString("XCTestCase") != nil else { return nil }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("benson-test-skills-\(ProcessInfo.processInfo.processIdentifier).json")
    }

    private let lock = NSLock()
    private let fileURL: URL
    /// The switch in Settings. Off: no skill runs and none is made; the saved ones are kept.
    public let isOn: @Sendable () -> Bool
    private var loaded = false
    private var skills: [BensonSkill] = []

    public init(
        fileURL: URL? = nil,
        isOn: @escaping @Sendable () -> Bool = { UserDefaults.standard.object(forKey: SkillStore.isOnKey) as? Bool ?? true }
    ) {
        self.isOn = isOn
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("Benson", isDirectory: true)
                .appendingPathComponent("skills.json")
        }
    }

    public var url: URL { fileURL }

    public static func normalizeName(_ raw: String) -> String {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!?;:\"'"))
        return raw.trimmingCharacters(in: trim)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - CRUD & Lookup

    public func allSkills() -> [BensonSkill] {
        lock.withLock {
            loadUnlockedIfNeeded()
            return skills
        }
    }

    /// Saves a new skill, or replaces the one with the same name when `replaceExisting` is true (the caller asks the
    /// user first). Nil when nothing was saved: no steps, the name is taken, or the list is full.
    /// New skills always start with automatic use off.
    @discardableResult
    public func saveSkill(
        name: String,
        steps: [SemanticStep],
        triggerPhrases: [String] = [],
        useAutomatically: Bool = false,
        commands: [String]? = nil,
        replaceExisting: Bool = false
    ) -> BensonSkill? {
        let cleanName = PrivacyRedactor.redactText(name)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'.!?")))
        let norm = Self.normalizeName(cleanName)
        guard !norm.isEmpty, !steps.isEmpty else { return nil }

        return lock.withLock {
            loadUnlockedIfNeeded()
            let cleanTriggers = Array(Set(([cleanName] + triggerPhrases).map { Self.normalizeName($0) }.filter { !$0.isEmpty })).sorted()
            let before = skills
            let saved: BensonSkill
            if let idx = skills.firstIndex(where: { Self.normalizeName($0.name) == norm }) {
                guard replaceExisting else { return nil }
                skills[idx].name = cleanName
                skills[idx].steps = steps
                skills[idx].triggerPhrases = cleanTriggers
                skills[idx].commands = commands
                skills[idx].failureCount = 0
                skills[idx].flaggedNeedsReview = false
                saved = skills[idx]
            } else {
                guard skills.count < Self.maxSkills else { return nil }
                saved = BensonSkill(
                    name: cleanName,
                    triggerPhrases: cleanTriggers,
                    steps: steps,
                    useAutomatically: useAutomatically,
                    commands: commands
                )
                skills.append(saved)
            }
            guard persistUnlocked() else {
                skills = before
                return nil
            }
            return saved
        }
    }

    public var isFull: Bool {
        lock.withLock {
            loadUnlockedIfNeeded()
            return skills.count >= Self.maxSkills
        }
    }

    /// Gives a skill another name; never takes a name another skill has.
    @discardableResult
    public func renameSkill(from oldName: String, to newName: String) -> RenameResult {
        let old = Self.normalizeName(oldName)
        let clean = PrivacyRedactor.redactText(newName)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'.!?")))
        let new = Self.normalizeName(clean)
        guard !old.isEmpty, !new.isEmpty else { return .notFound }
        return lock.withLock {
            loadUnlockedIfNeeded()
            guard let idx = skills.firstIndex(where: { Self.normalizeName($0.name) == old }) else { return .notFound }
            guard !skills.enumerated().contains(where: { $0.offset != idx && Self.normalizeName($0.element.name) == new }) else {
                return .nameTaken
            }
            skills[idx].name = clean
            skills[idx].triggerPhrases = Array(Set(skills[idx].triggerPhrases.filter { $0 != old } + [new])).sorted()
            persistUnlocked()
            return .renamed
        }
    }

    @discardableResult
    public func setUseAutomatically(name: String, enabled: Bool) -> BensonSkill? {
        let norm = Self.normalizeName(name)
        guard !norm.isEmpty else { return nil }
        return lock.withLock {
            loadUnlockedIfNeeded()
            guard let idx = skills.firstIndex(where: { Self.normalizeName($0.name) == norm }) else { return nil }
            skills[idx].useAutomatically = enabled
            if enabled {
                skills[idx].flaggedNeedsReview = false
                skills[idx].failureCount = 0
            }
            persistUnlocked()
            return skills[idx]
        }
    }

    @discardableResult
    public func deleteSkill(name: String) -> Bool {
        let norm = Self.normalizeName(name)
        guard !norm.isEmpty else { return false }
        return lock.withLock {
            loadUnlockedIfNeeded()
            let before = skills.count
            skills.removeAll { Self.normalizeName($0.name) == norm }
            guard skills.count != before else { return false }
            persistUnlocked()
            return true
        }
    }

    /// Explicit by-name lookup (works regardless of `useAutomatically`).
    public func lookupByName(_ name: String) -> BensonSkill? {
        let norm = Self.normalizeName(name)
        guard !norm.isEmpty else { return nil }
        return lock.withLock {
            loadUnlockedIfNeeded()
            return skills.first { Self.normalizeName($0.name) == norm }
        }
    }

    /// Automatic match for a user utterance: ONLY matches skills whose per-skill `useAutomatically == true`
    /// AND `!flaggedNeedsReview`. Never auto-runs skills that have `useAutomatically == false`!
    public func autoMatch(command: String) -> BensonSkill? {
        guard isOn() else { return nil }
        let norm = Self.normalizeName(command)
        guard !norm.isEmpty else { return nil }
        let cmdWords = Set(norm.split(separator: " ").map(String.init))
        // "Cancel my morning check" names the skill but asks for something else.
        guard cmdWords.isDisjoint(with: SkillLanguage.wordsAgainstRunning) else { return nil }
        return lock.withLock {
            loadUnlockedIfNeeded()
            let eligible = skills.filter { $0.useAutomatically && !$0.flaggedNeedsReview }
            guard !eligible.isEmpty else { return nil }

            // 1. Exact trigger phrase match
            if let exact = eligible.first(where: { skill in
                Self.normalizeName(skill.name) == norm
                    || skill.triggerPhrases.contains(where: { Self.normalizeName($0) == norm })
            }) {
                return exact
            }
            // 2. Strong word-set overlap (all trigger words present, command at most 2 words longer)
            for skill in eligible {
                for phrase in [skill.name] + skill.triggerPhrases {
                    let pWords = Set(Self.normalizeName(phrase).split(separator: " ").map(String.init))
                    guard pWords.count >= 2 else { continue }
                    if pWords.isSubset(of: cmdWords) && cmdWords.count <= pWords.count + 2 {
                        return skill
                    }
                }
            }
            return nil
        }
    }

    /// Records a runtime failure/drift for a skill and flags it once it fails `failureFlagThreshold` times.
    @discardableResult
    public func recordFailure(id: UUID) -> BensonSkill? {
        lock.withLock {
            loadUnlockedIfNeeded()
            guard let idx = skills.firstIndex(where: { $0.id == id }) else { return nil }
            skills[idx].failureCount += 1
            if skills[idx].failureCount >= BensonSkill.failureFlagThreshold {
                skills[idx].flaggedNeedsReview = true
            }
            persistUnlocked()
            return skills[idx]
        }
    }

    public func recordSuccess(id: UUID) {
        lock.withLock {
            loadUnlockedIfNeeded()
            guard let idx = skills.firstIndex(where: { $0.id == id }) else { return }
            if skills[idx].failureCount != 0 || skills[idx].flaggedNeedsReview {
                skills[idx].failureCount = 0
                skills[idx].flaggedNeedsReview = false
                persistUnlocked()
            }
        }
    }

    public func clear() {
        lock.withLock {
            skills = []
            loaded = true
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    // MARK: - Atomic 0600 Persistence

    private func loadUnlockedIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([LossySkill].self, from: data) else {
            setAsideUnreadableFile()
            return
        }
        skills = entries.compactMap(\.skill)
        if skills.count != entries.count { setAsideUnreadableFile() }
    }

    /// One damaged entry must not take the others with it.
    private struct LossySkill: Decodable {
        let skill: BensonSkill?
        init(from decoder: Decoder) throws { skill = try? BensonSkill(from: decoder) }
    }

    /// Keeps a copy of a file that can't be read in full, so the next save does not wipe it.
    private func setAsideUnreadableFile() {
        let copy = fileURL.deletingPathExtension().appendingPathExtension("unreadable.json")
        try? FileManager.default.removeItem(at: copy)
        try? FileManager.default.copyItem(at: fileURL, to: copy)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
    }

    @discardableResult
    private func persistUnlocked() -> Bool {
        defer {
            DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: nil) }
        }
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(skills) else { return false }

        let tempURL = dir.appendingPathComponent(".skills-\(UUID().uuidString).tmp")
        let fd = Darwin.open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return false }
        let written = data.withUnsafeBytes { rawBuf -> Int in
            guard let base = rawBuf.baseAddress else { return 0 }
            return Darwin.write(fd, base, rawBuf.count)
        }
        _ = Darwin.close(fd)
        guard written == data.count, Darwin.rename(tempURL.path, fileURL.path) == 0 else {
            _ = Darwin.unlink(tempURL.path)
            return false
        }
        return true
    }
}
