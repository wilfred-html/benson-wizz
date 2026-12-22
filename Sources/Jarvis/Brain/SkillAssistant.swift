import Foundation

/// Answers everything the user says about their skills: making, running, listing, renaming and deleting them.
///
/// It only ever sees the user's own words. Text from a page, a message or a file never gets here.
@MainActor
public final class SkillAssistant {
    public static let shared = SkillAssistant()

    private let store: SkillStore
    private let recorder: SkillRecorder
    /// Replaced in tests.
    public var now: @MainActor () -> Date = { Date() }
    public var confirm: @MainActor (SafetyRisk) async -> Bool = { await SafetyGate.shared.requestVerbalConfirmation(for: $0) }
    public var shortcutTriggers: @MainActor () -> [String] = { JarvisShortcutStore.shared.allShortcuts().map(\.trigger) }
    public var isInstalledApp: (String) -> Bool = SkillNamePolicy.isInstalledApp

    /// Benson asked for a name and waits a short while for it.
    private enum Question {
        case save(SkillRecorder.Selection)
        case rename(String)
    }
    private var question: (about: Question, until: Date)?
    public static let answerSeconds: TimeInterval = 45

    /// The skill that was last saved, run or changed, for "rename it" and "delete that skill".
    private var lastSkill: String?

    public init(store: SkillStore = .shared, recorder: SkillRecorder = .shared) {
        self.store = store
        self.recorder = recorder
    }

    /// Whether Benson has just asked for a name, so the next words are the answer.
    public var isWaitingForName: Bool { question.map { now() < $0.until } ?? false }

    /// Whether these words are about skills. Changes nothing.
    public func isAboutSkills(_ raw: String, wakeWord: String = "benson") -> Bool {
        isWaitingForName || SkillLanguage.parse(raw, names: store.allSkills().map(\.name), wakeWord: wakeWord) != nil
            || store.autoMatch(command: raw) != nil
    }

    /// Benson's reply, or nil when the words are an ordinary command. An empty reply means there is nothing to say.
    public func handle(
        _ raw: String,
        fromOpenSession: Bool = false,
        wakeWord: String = "benson",
        run: @MainActor (BensonSkill) async -> String
    ) async -> String? {
        guard store.isOn() else {
            question = nil
            // A saved name is an ordinary command now; only words that are plainly about skills get an answer.
            guard SkillLanguage.saysSkill(raw),
                  SkillLanguage.parse(raw, names: store.allSkills().map(\.name), wakeWord: wakeWord) != nil else { return nil }
            return "Skills are off. You can turn them on in Settings, under General."
        }
        let skills = store.allSkills()
        let intent = SkillLanguage.parse(raw, names: skills.map(\.name), wakeWord: wakeWord)

        if let asked = question {
            question = nil
            if intent == nil, now() < asked.until, let reply = await answer(raw, to: asked.about, wakeWord: wakeWord) { return reply }
        }

        guard let intent else {
            // Automatic use, only for skills the user turned it on for.
            guard let skill = store.autoMatch(command: raw) else { return nil }
            return await start(skill, run: run)
        }

        switch intent {
        case .run(let name):
            guard let skill = store.lookupByName(name) else { return nil }
            let words = SkillText.words(raw)
            let bare = words.count <= SkillText.words(name).count + 1
            // An older skill named like a command never takes that command over: it needs "run" or "skill".
            if bare, SkillNamePolicy.isOrdinaryCommand(name, wakeWord: wakeWord, isInstalledApp: isInstalledApp) { return nil }
            // One stray word in open conversation is not a request.
            if fromOpenSession, words.count == 1 { return nil }
            return await start(skill, run: run)
        case .unknown(let name):
            let names = skills.map(\.name)
            return "You have no skill called \(quoted(name))." + (names.isEmpty ? " " + Self.howTo : " You have \(Self.listed(names)).")
        case .which:
            return skills.isEmpty ? "You have no skills yet. " + Self.howTo : "Which one? You have \(Self.listed(skills.map(\.name)))."
        case .list:
            guard !skills.isEmpty else { return "You have no skills yet. " + Self.howTo }
            return (skills.count == 1 ? "You have one skill: " : "Your skills: ") + Self.listed(skills.map(\.name)) + "."
        case .describe(let name):
            guard let skill = store.lookupByName(name) else { return nil }
            lastSkill = skill.name
            return "\(quoted(skill.name)): \(SkillText.summary(skill.steps, max: 8))."
        case .help: return Self.howTo
        case .doItFirst: return "Show me once. Do the task, then say \u{201C}save that as a skill\u{201D}."
        case .edit(let name):
            return "I can't change one step yet. Do the task the new way, then say \u{201C}save that as the \(name) skill\u{201D}."

        case .save(let name, let scope): return await save(name, scope, wakeWord: wakeWord)
        case .add(let name): return add(to: name)
        case .rename(let old, let new): return await rename(old, to: new, wakeWord: wakeWord)
        case .delete(let name, let sure): return await delete(name, sure: sure)
        case .deleteAll: return await deleteAll(skills)
        case .automatic(let name, let enabled):
            guard let name = name ?? lastSkill, store.setUseAutomatically(name: name, enabled: enabled) != nil else {
                return skills.isEmpty ? "You have no skills yet. " + Self.howTo : "Which skill? You have \(Self.listed(skills.map(\.name)))."
            }
            lastSkill = name
            return enabled
                ? "\(quoted(name)) can now start when what you say is close to its name."
                : "\(quoted(name)) now runs only when you ask for it by name."
        }
    }

    static let howTo = "Do a task once, then say \u{201C}save that as a skill called morning setup\u{201D}. After that, just say \u{201C}morning setup\u{201D}."

    private func quoted(_ name: String) -> String { "\u{201C}\(SkillText.short(name, 40))\u{201D}" }

    private static func listed(_ names: [String], max: Int = 10) -> String {
        let shown = names.prefix(max).map { "\u{201C}\(SkillText.short($0, 40))\u{201D}" }
        let more = names.count - shown.count
        guard shown.count > 1 || more > 0 else { return shown.first ?? "" }
        return more > 0
            ? shown.joined(separator: ", ") + " and \(more) more"
            : shown.dropLast().joined(separator: ", ") + " and " + shown.last!
    }

    private func start(_ skill: BensonSkill, run: @MainActor (BensonSkill) async -> String) async -> String {
        lastSkill = skill.name
        return await run(skill)
    }

    // MARK: - Names

    private func ask(_ about: Question, _ text: String) -> String {
        question = (about, now().addingTimeInterval(Self.answerSeconds))
        return text
    }

    private func answer(_ raw: String, to about: Question, wakeWord: String) async -> String? {
        let words = SkillText.words(raw)
        let voice = VoiceLexicon.active
        if !words.isEmpty, voice.denyWords.contains(words.joined(separator: " ")) || ["never mind", "nevermind", "forget it", "cancel", "stop", "no", "nothing"].contains(words.joined(separator: " ")) {
            if case .save = about { return "OK, not saved." }
            return "OK, the name stays."
        }
        guard let name = SkillLanguage.nameAnswer(raw, wakeWord: wakeWord) else { return nil }
        // "Open Slack" is the next command, not a name.
        if SkillNamePolicy.problem(with: name, wakeWord: wakeWord, shortcutTriggers: shortcutTriggers(), isInstalledApp: isInstalledApp) != nil { return nil }
        switch about {
        case .save(let selection): return await save(selection, as: name, wakeWord: wakeWord)
        case .rename(let old): return await rename(old, to: name, wakeWord: wakeWord)
        }
    }

    // MARK: - Making

    private func save(_ name: String?, _ scope: SkillScope, wakeWord: String) async -> String {
        guard let selection = recorder.selection(scope) else {
            return "There is nothing to save yet. Do the task first, then say \u{201C}save that as a skill\u{201D}."
        }
        let canRepeat = selection.steps.contains { $0.op != "look" && $0.op != "secret" }
        guard canRepeat else {
            let why = selection.steps.first?.note ?? "nothing in it stays the same"
            return "I can't make a skill from that: \(why)."
        }
        guard let name else { return ask(.save(selection), "What should I call it?") }
        return await save(selection, as: name, wakeWord: wakeWord)
    }

    private func save(_ selection: SkillRecorder.Selection, as name: String, wakeWord: String) async -> String {
        if let problem = SkillNamePolicy.problem(with: name, wakeWord: wakeWord, shortcutTriggers: shortcutTriggers(), isInstalledApp: isInstalledApp),
           store.lookupByName(name) == nil {
            return ask(.save(selection), problem.message(for: name))
        }
        let old = store.lookupByName(name)
        if let old {
            let approved = await confirm(SafetyRisk(
                reason: "You already have this skill. The new steps take the place of the old ones.",
                summary: "Replace the skill \"\(SkillText.short(old.name, 40))\"",
                preview: "New: \(SkillText.summary(selection.steps, max: 6))",
                ignoresGlobalToggle: true
            ))
            guard approved else { return "Kept \(quoted(old.name)) as it was." }
        } else if store.isFull {
            return "You have \(SkillStore.maxSkills) skills, the most I can keep. Delete one first."
        }
        guard let skill = store.saveSkill(name: name, steps: selection.steps, commands: selection.commands, replaceExisting: old != nil) else {
            return "I couldn't save \(quoted(name))."
        }
        recorder.markSaved(selection)
        lastSkill = skill.name
        var reply = "Saved \(quoted(skill.name)): \(SkillText.summary(skill.steps))."
        reply += Self.warnings(skill.steps)
        if let left = selection.leftOut { reply += " Not in it, because it didn't finish: \(quoted(left))." }
        return reply
    }

    /// What a replay can't do by itself, said when the skill is saved.
    static func warnings(_ steps: [SemanticStep]) -> String {
        var out = ""
        let looks = steps.enumerated().filter { $0.element.op == "look" }
        if let first = looks.first {
            let why = first.element.note ?? "it has no fixed target"
            out += looks.count == 1
                ? " I can't repeat step \(first.offset + 1) exactly, because \(why), so I'll look at the screen for that one."
                : " I can't repeat \(looks.count) of the steps exactly, so I'll look at the screen for those."
        }
        if steps.contains(where: { $0.op == "secret" }) { out += " I didn't keep the private text, so you type that part each time." }
        return out
    }

    private func add(to name: String) -> String {
        guard let skill = store.lookupByName(name) else { return "You have no skill called \(quoted(name))." }
        guard let selection = recorder.selection(.recent) else { return "There is nothing to add yet. Do the task first." }
        guard store.saveSkill(
            name: skill.name, steps: skill.steps + selection.steps, triggerPhrases: skill.triggerPhrases,
            commands: (skill.commands ?? []) + selection.commands, replaceExisting: true
        ) != nil else { return "I couldn't change \(quoted(skill.name))." }
        recorder.markSaved(selection)
        lastSkill = skill.name
        return "Added to \(quoted(skill.name)): \(SkillText.summary(selection.steps))." + Self.warnings(selection.steps)
    }

    // MARK: - Changing

    private func rename(_ old: String?, to new: String?, wakeWord: String) async -> String {
        guard let old = old ?? lastSkill, let skill = store.lookupByName(old) else {
            let names = store.allSkills().map(\.name)
            return names.isEmpty ? "You have no skills yet. " + Self.howTo : "Which skill? You have \(Self.listed(names))."
        }
        guard let new else { return ask(.rename(skill.name), "What should I call \(quoted(skill.name))?") }
        if SkillStore.normalizeName(new) != SkillStore.normalizeName(skill.name),
           let problem = SkillNamePolicy.problem(with: new, wakeWord: wakeWord, shortcutTriggers: shortcutTriggers(), isInstalledApp: isInstalledApp) {
            return ask(.rename(skill.name), problem.message(for: new))
        }
        switch store.renameSkill(from: skill.name, to: new) {
        case .renamed:
            lastSkill = new
            return "\(quoted(skill.name)) is now \(quoted(new))."
        case .nameTaken: return ask(.rename(skill.name), "You already have \(quoted(new)). What else should I call it?")
        case .notFound: return "I couldn't rename \(quoted(skill.name))."
        }
    }

    private func delete(_ name: String?, sure: Bool) async -> String {
        guard let name = name ?? lastSkill, let skill = store.lookupByName(name) else {
            let names = store.allSkills().map(\.name)
            return names.isEmpty ? "You have no skills to delete." : "Which skill? You have \(Self.listed(names))."
        }
        if !sure {
            let approved = await confirm(SafetyRisk(
                reason: "This can't be undone.", summary: "Delete the skill \"\(SkillText.short(skill.name, 40))\"",
                preview: SkillText.summary(skill.steps, max: 6), ignoresGlobalToggle: true
            ))
            guard approved else { return "Kept \(quoted(skill.name))." }
        }
        guard store.deleteSkill(name: skill.name) else { return "I couldn't delete \(quoted(skill.name))." }
        if lastSkill == skill.name { lastSkill = nil }
        return "Deleted \(quoted(skill.name))."
    }

    private func deleteAll(_ skills: [BensonSkill]) async -> String {
        guard !skills.isEmpty else { return "You have no skills to delete." }
        let approved = await confirm(SafetyRisk(
            reason: "This can't be undone.", summary: skills.count == 1 ? "Delete your only skill" : "Delete all \(skills.count) skills",
            preview: skills.map(\.name).joined(separator: ", "), ignoresGlobalToggle: true
        ))
        guard approved else { return "Kept your skills." }
        for skill in skills { store.deleteSkill(name: skill.name) }
        lastSkill = nil
        return "Deleted all your skills."
    }
}
