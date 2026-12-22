import Foundation
import SwiftUI
import XCTest
@testable import JarvisCore

/// What people say about skills, and what they say that is not about skills.
final class SkillLanguageTests: XCTestCase {

    private func plain(_ s: String?) -> String { (s ?? "").lowercased().filter { $0.isLetter || $0.isNumber } }

    private func summary(_ intent: SkillIntent?) -> (kind: String, name: String?, to: String?) {
        switch intent {
        case nil: return ("ordinary", nil, nil)
        case .save(let name, _): return ("save", name, nil)
        case .add(let name): return ("add", name, nil)
        case .run(let name): return ("run", name, nil)
        case .unknown(let name): return ("unknown", name, nil)
        case .which: return ("which", nil, nil)
        case .list: return ("list", nil, nil)
        case .describe(let name): return ("describe", name, nil)
        case .rename(let old, let new): return ("rename", old, new)
        case .delete(let name, _): return ("delete", name, nil)
        case .deleteAll: return ("deleteAll", nil, nil)
        case .automatic(let name, let on): return (on ? "automatic_on" : "automatic_off", name, nil)
        case .edit(let name): return ("edit", name, nil)
        case .help: return ("help", nil, nil)
        case .doItFirst: return ("doItFirst", nil, nil)
        }
    }

    /// Not understood yet: Benson asks which skill, says it has none with that name, or takes it as an ordinary command.
    private static let notUnderstood: Set<String> = [
        "could you go through my morning setup for me", "Um, what was it called, invoice Anna, yeah, run that skill.",
        "new skill please, save this one", "run the wheat lee report skill"
    ]

    func testRequestsAboutSkillsAreUnderstood() {
        for line in SkillWordings.requests {
            let parts = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard !Self.notUnderstood.contains(parts[3]) else { continue }
            let got = summary(SkillLanguage.parse(parts[3], names: SkillWordings.saved))
            XCTAssertEqual(got.kind, parts[0], parts[3])
            XCTAssertEqual(plain(got.name), plain(parts[1]), parts[3])
            if !parts[2].isEmpty { XCTAssertEqual(plain(got.to), plain(parts[2]), parts[3]) }
        }
    }

    func testOrdinaryCommandsStayOrdinary() {
        for words in SkillWordings.ordinary {
            XCTAssertNil(SkillLanguage.parse(words, names: SkillWordings.saved), words)
        }
    }

    func testSavingAFileNeverMakesASkill() {
        for words in ["save this as budget", "save what we just did as morning setup", "save that as notes", "save it as final version",
                      "save the document as weekly report", "save this page as a PDF"] {
            XCTAssertNil(SkillLanguage.parse(words, names: ["budget", "morning setup"]), words)
        }
        XCTAssertEqual(SkillLanguage.parse("save this as a skill called budget", names: []), .save(name: "budget", scope: .recent))
    }

    func testHowFarBack() {
        XCTAssertEqual(SkillLanguage.parse("save the last three things as a skill called wrap up", names: []), .save(name: "wrap up", scope: .last(3)))
        XCTAssertEqual(SkillLanguage.parse("save that as a skill called wrap up", names: []), .save(name: "wrap up", scope: .recent))
    }

    func testMisheardNamesAreStillFound() {
        for (heard, name) in [("morning set up", "morning setup"), ("stand up", "standup"), ("weakly report", "weekly report"), ("focus mowed", "focus mode")] {
            XCTAssertEqual(SkillLanguage.parse("run the \(heard) skill", names: SkillWordings.saved), .run(name), heard)
        }
        XCTAssertEqual(SkillLanguage.parse("run the gardening skill", names: SkillWordings.saved), .unknown("gardening"))
    }
}

final class SkillNameTests: XCTestCase {
    private let installed: (String) -> Bool = { ["mail", "slack", "notes", "calendar"].contains($0.lowercased()) }

    private func problem(_ name: String) -> SkillNamePolicy.Problem? {
        SkillNamePolicy.problem(with: name, shortcutTriggers: ["ship it"], isInstalledApp: installed)
    }

    func testNamesThatAlreadyDoSomethingAreRefused() {
        for name in ["save", "copy", "Paste", "open mail", "open Slack", "quit notes", "stop", "yes", "no", "continue", "go to sleep", "undo that",
                     "new tab", "volume up", "scroll down", "click send", "search for shoes", "list my skills", "what time is it", "benson", "mute",
                     "show the desktop", "switch back to my desktop", "minimise everything", "desktop"] {
            XCTAssertEqual(problem(name), .alreadyACommand, name)
        }
        XCTAssertEqual(problem("ship it"), .voiceShortcut)
        XCTAssertEqual(problem("  "), .empty)
        XCTAssertEqual(problem("the thing I do every single monday before work"), .tooLong)
    }

    func testOrdinaryNamesAreFine() {
        for name in ["morning setup", "budget", "standup", "end of day", "start my day", "open the office", "invoice Anna", "focus mode", "send invoice", "wind down"] {
            XCTAssertNil(problem(name), name)
        }
    }

    /// Reads the instant commands from the source, so a new one can't be forgotten in `SkillNamePolicy`.
    func testEveryInstantCommandIsRefused() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Jarvis/Brain/JarvisOrchestrator.swift"), encoding: .utf8)
        let start = try XCTUnwrap(source.range(of: "private func runLocalFastPath("))
        let end = try XCTUnwrap(source.range(of: "\n    }\n", range: start.upperBound..<source.endIndex))
        let phrases = source[start.upperBound..<end.lowerBound].split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("case \"") && $0.contains("\":") }
            .flatMap { line in line.components(separatedBy: "\"").enumerated().filter { $0.offset % 2 == 1 }.map(\.element) }
            .filter { $0.contains(where: \.isLetter) && !$0.contains("\\") && !$0.contains("_") }
        XCTAssertGreaterThan(phrases.count, 60)
        for phrase in phrases { XCTAssertEqual(problem(phrase), .alreadyACommand, phrase) }
    }
}

@MainActor
final class SkillMakingTests: XCTestCase {
    private var folder: URL!
    private var store: SkillStore!
    private var recorder: SkillRecorder!
    private var skills: SkillAssistant!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var cards: [SafetyRisk] = []
    private var yes = true
    private var ran: [String] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("benson-skill-tests-\(UUID().uuidString)")
        store = SkillStore(fileURL: folder.appendingPathComponent("skills.json"))
        recorder = SkillRecorder()
        skills = SkillAssistant(store: store, recorder: recorder)
        clock = Date(timeIntervalSince1970: 1_800_000_000)
        cards = []
        ran = []
        yes = true
        recorder.now = { self.clock }
        skills.now = { self.clock }
        skills.confirm = { self.cards.append($0); return self.yes }
        skills.shortcutTriggers = { [] }
        skills.isInstalledApp = { ["mail", "slack", "calendar", "notes"].contains($0.lowercased()) }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func say(_ words: String, openSession: Bool = false) async -> String? {
        await skills.handle(words, fromOpenSession: openSession) { self.ran.append($0.name); return "" }
    }

    private func open(_ app: String, after seconds: TimeInterval = 5) {
        clock += seconds
        recorder.noteInstant(command: "open \(app)", reply: "", actions: [ActionStep(op: "open_app", target: app)], app: "Finder")
    }

    private func apps(_ name: String) -> [String] { store.lookupByName(name)?.steps.compactMap(\.target) ?? [] }

    // MARK: What belongs in it

    func testCommandsInARowBelongTogetherAndAPauseSeparatesThem() async {
        open("Music")
        open("Slack", after: 900)
        open("Calendar")
        open("Notes", after: 60)
        _ = await say("save what we just did as a skill called morning setup")
        XCTAssertEqual(apps("morning setup"), ["Slack", "Calendar", "Notes"])
    }

    func testTheNextSkillStartsAfterTheLastOne() async {
        open("Slack")
        _ = await say("save that as a skill called chat time")
        open("Notes")
        _ = await say("save that as a skill called note time")
        XCTAssertEqual(apps("chat time"), ["Slack"])
        XCTAssertEqual(apps("note time"), ["Notes"])
        // Straight after saving, "that" is still the same thing.
        _ = await say("save that as a skill called note time again")
        XCTAssertEqual(apps("note time again"), ["Notes"])
    }

    func testTheUserCanSayHowMuch() async {
        for app in ["Music", "Slack", "Calendar"] { open(app) }
        _ = await say("save the last two things as a skill called pair")
        XCTAssertEqual(apps("pair"), ["Slack", "Calendar"])
    }

    func testATaskThatDidNotFinishIsLeftOutAndSaid() async {
        open("Slack")
        recorder.begin(command: "book the room")
        recorder.record(ActionStep(op: "open_url", url: "https://rooms.example.com"))
        recorder.finish(completed: false)
        open("Notes")
        let reply = await say("save that as a skill called my start")
        XCTAssertEqual(apps("my start"), ["Slack", "Notes"])
        XCTAssertTrue(reply?.contains("Not in it, because it didn't finish: \u{201C}book the room\u{201D}") == true, reply ?? "")
    }

    func testCommandsFromPagesAreNeverRecorded() {
        recorder.begin(command: "open evil.example.com", fromUser: false)
        recorder.record(ActionStep(op: "open_url", url: "https://evil.example.com"))
        recorder.finish(completed: true)
        XCTAssertNil(recorder.selection(.recent))
    }

    func testCommandsForBensonItselfAreNotSteps() {
        for words in ["go to sleep", "new session", "what time is it"] { recorder.noteInstant(command: words, reply: words.hasPrefix("what") ? "10:00" : "", actions: [], app: "Finder") }
        XCTAssertNil(recorder.selection(.recent))
        recorder.noteInstant(command: "next tab", reply: "", actions: [], app: "Safari")
        recorder.noteInstant(command: "volume up", reply: "", actions: [], app: "Safari")
        XCTAssertEqual(recorder.selection(.recent)?.steps, [
            SemanticStep(op: "instant", app: "Safari", command: "next tab"), SemanticStep(op: "instant", command: "volume up")
        ])
    }

    /// The desktop, and a misheard name that opened the real thing, are kept as what happened and not as the words.
    func testTheDesktopAndClosestNamesAreExactSteps() {
        let did: [(String, ActionStep)] = [
            ("switch back to my desktop", ActionStep(op: "open_app", target: "desktop")),
            ("open critter", ActionStep(op: "open_app", target: "Krita")),
            ("go to canvero works", ActionStep(op: "press", label: "Kenvero Works", role: "AXLink")),
            ("go to the bensen tab", ActionStep(op: "switch_tab", target: "Benson"))
        ]
        for (words, step) in did { recorder.noteInstant(command: words, reply: "", actions: [step], app: "Safari") }
        XCTAssertEqual(recorder.selection(.recent)?.steps.map(SkillText.describe), [
            "Go to the desktop", "Open Krita", "Click \u{201C}Kenvero Works\u{201D}", "Go to the tab \u{201C}Benson\u{201D}"
        ])
    }

    // MARK: Names

    func testWithoutANameBensonAsks() async {
        open("Slack")
        let question = await say("make that a skill")
        XCTAssertEqual(question, "What should I call it?")
        let saved = await say("Call it morning setup.")
        XCTAssertEqual(saved, "Saved \u{201C}morning setup\u{201D}: open Slack.")
        XCTAssertEqual(apps("morning setup"), ["Slack"])
    }

    func testAnOrdinaryCommandInsteadOfANameIsStillDone() async {
        open("Slack")
        _ = await say("make that a skill")
        let next = await say("open mail")
        XCTAssertNil(next, "It is the next command, not a name")
        let later = await say("wind down")
        XCTAssertNil(later, "The question is over")
        XCTAssertTrue(store.allSkills().isEmpty)
    }

    func testTheQuestionEndsAfterAWhileAndOnNo() async {
        open("Slack")
        _ = await say("make that a skill")
        clock += 120
        let late = await say("wind down")
        XCTAssertNil(late)
        _ = await say("make that a skill")
        let no = await say("never mind")
        XCTAssertEqual(no, "OK, not saved.")
        XCTAssertTrue(store.allSkills().isEmpty)
    }

    func testANameThatIsACommandIsRefusedKindly() async {
        open("Slack")
        let reply = await say("save that as a skill called open mail")
        XCTAssertEqual(reply, "\u{201C}open mail\u{201D} already does something in Benson. What else should I call it?")
        _ = await say("mail time")
        XCTAssertEqual(store.allSkills().map(\.name), ["mail time"])
    }

    func testAnExistingSkillIsOnlyReplacedAfterAYes() async {
        open("Slack")
        _ = await say("save that as a skill called budget")
        open("Notes")
        yes = false
        let kept = await say("save that as a skill called budget")
        XCTAssertEqual(kept, "Kept \u{201C}budget\u{201D} as it was.")
        XCTAssertEqual(apps("budget"), ["Slack"])
        XCTAssertEqual(cards.first?.ignoresGlobalToggle, true, "It asks even when confirming is off")
        XCTAssertEqual(cards.first?.canAlwaysAllow, false)
        yes = true
        _ = await say("save that as a skill called budget")
        XCTAssertEqual(apps("budget"), ["Notes"])
        XCTAssertNil(store.saveSkill(name: "Budget", steps: [SemanticStep(op: "open_app", target: "X")]), "The store refuses by itself too")
    }

    // MARK: Running

    func testSkillsRunByNameOnly() async {
        open("Slack")
        _ = await say("save that as a skill called standup")
        for words in ["standup", "run standup", "do my standup skill", "stand up"] {
            ran = []
            let reply = await say(words)
            XCTAssertEqual(reply, "", words)
            XCTAssertEqual(ran, ["standup"], words)
        }
        ran = []
        for words in ["when is standup", "add standup to my calendar", "write notes for standup"] {
            let reply = await say(words)
            XCTAssertNil(reply, words)
        }
        let stray = await say("standup", openSession: true)
        XCTAssertNil(stray, "One stray word in an open conversation is not a request")
        XCTAssertTrue(ran.isEmpty)
    }

    func testAutomaticUseIsOffUntilTurnedOnForThatSkill() async {
        open("Slack")
        _ = await say("save that as a skill called morning setup")
        let before = await say("time for the usual morning setup")
        XCTAssertFalse(store.lookupByName("morning setup")!.useAutomatically)
        _ = before
        ran = []
        _ = await say("let the morning setup skill start automatically")
        XCTAssertTrue(store.lookupByName("morning setup")!.useAutomatically)
        XCTAssertTrue(ran.isEmpty)
        let cancelled = await say("cancel my morning setup")
        XCTAssertNil(cancelled)
        XCTAssertTrue(ran.isEmpty, "Naming it to cancel it does not run it")
    }

    func testAnOldSkillNamedLikeACommandDoesNotTakeItOver() async {
        store.saveSkill(name: "save", steps: [SemanticStep(op: "open_app", target: "Slack")])
        let plain = await say("save")
        XCTAssertNil(plain)
        let asked = await say("run my save skill")
        XCTAssertEqual(asked, "")
        XCTAssertEqual(ran, ["save"])
    }

    // MARK: Changing

    func testRenameDeleteListAndDescribe() async {
        open("Slack")
        open("Calendar")
        _ = await say("save that as a skill called budget")
        let steps = await say("what does the budget skill do")
        XCTAssertEqual(steps, "\u{201C}budget\u{201D}: open Slack, open Calendar.")
        let renamed = await say("rename the budget skill to money talk")
        XCTAssertEqual(renamed, "\u{201C}budget\u{201D} is now \u{201C}money talk\u{201D}.")
        let list = await say("what skills do I have")
        XCTAssertEqual(list, "You have one skill: \u{201C}money talk\u{201D}.")
        let bad = await say("rename the money talk skill to copy")
        XCTAssertTrue(bad?.contains("already does something") == true)
        _ = await say("never mind")
        let deleted = await say("delete the money talk skill")
        XCTAssertEqual(deleted, "Deleted \u{201C}money talk\u{201D}.")
        let empty = await say("list my skills")
        XCTAssertTrue(empty?.hasPrefix("You have no skills yet.") == true)
    }

    func testNothingToSaveIsSaid() async {
        let reply = await say("save that as a skill called x ray")
        XCTAssertEqual(reply, "There is nothing to save yet. Do the task first, then say \u{201C}save that as a skill\u{201D}.")
        recorder.begin(command: "click the red dot")
        recorder.record(ActionStep(op: "click", x: 4, y: 5))
        recorder.finish(completed: true)
        let none = await say("save that as a skill called dot")
        XCTAssertEqual(none, "I can't make a skill from that: it clicked something that has no name.")
        XCTAssertTrue(store.allSkills().isEmpty)
    }

    // MARK: The file

    func testAFileThatCannotBeReadIsKept() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("[{\"broken\": true}".utf8).write(to: store.url)
        XCTAssertNotNil(store.saveSkill(name: "new one", steps: [SemanticStep(op: "open_app", target: "Slack")]))
        let copy = folder.appendingPathComponent("skills.unreadable.json")
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "[{\"broken\": true}")
        let mode = try FileManager.default.attributesOfItem(atPath: store.url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testSkillsMadeBeforeStillLoad() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = """
        [{"id":"7B1E1C1C-0000-4000-8000-000000000001","name":"Budget","triggerPhrases":["budget"],"steps":[{"op":"press","label":"Sum"}],
          "useAutomatically":false,"failureCount":0,"flaggedNeedsReview":false,"createdAt":0}]
        """
        try Data(old.utf8).write(to: store.url)
        XCTAssertEqual(store.lookupByName("budget")?.steps, [SemanticStep(op: "press", label: "Sum")])
    }
}

final class SkillStepTests: XCTestCase {
    private func built(_ action: ActionStep, _ context: SkillStepBuilder.Context = .init()) -> SkillStepBuilder.Build {
        SkillStepBuilder.build(action, context: context)
    }

    func testAClickIsKeptByTheNameOfWhatItHit() {
        guard case .step(let step) = built(ActionStep(op: "click", x: 10, y: 20), .init(label: "Compose", role: "AXButton", app: "Mail")) else { return XCTFail() }
        XCTAssertEqual(step, SemanticStep(op: "press", label: "Compose", role: "AXButton", app: "Mail"))
        XCTAssertEqual(built(ActionStep(op: "click", x: 10, y: 20)), .look("it clicked something that has no name"))
        XCTAssertEqual(built(ActionStep(op: "click", x: 1, y: 2), .init(label: "Edit", ambiguous: true)), .look("there were several things called \u{201C}Edit\u{201D}"))
        XCTAssertEqual(built(ActionStep(op: "drag")), .look("it dragged something"))
        XCTAssertEqual(built(ActionStep(op: "zoom")), .nothing)
    }

    func testWhatWasLookedUpIsNotTypedAgain() {
        let context = SkillStepBuilder.Context(command: "tell Sam tomorrow's weather", afterLookup: true)
        XCTAssertEqual(built(ActionStep(op: "type_text", text: "Sunny, 24 degrees with light wind"), context), .look("what it typed came from something it had looked up"))
        guard case .step = built(ActionStep(op: "type_text", text: "running late, start without me"), .init(command: "tell Sam I'm running late, start without me", afterLookup: true)) else { return XCTFail() }
    }

    func testSecretsAreNeverKept() {
        let secret = SkillStepBuilder.Build.step(SemanticStep(op: "secret"))
        XCTAssertEqual(built(ActionStep(op: "type_text", text: "Tr0ub4dor&3")), secret)
        XCTAssertEqual(built(ActionStep(op: "ax_set_value", text: "kittens"), .init(label: "Password")), secret)
        XCTAssertEqual(built(ActionStep(op: "ax_set_value", text: "kittens"), .init(role: "AXSecureTextField")), secret)
        XCTAssertEqual(built(ActionStep(op: "type_text", text: "4417"), .init(command: "type my pin")), secret)
        XCTAssertEqual(built(ActionStep(op: "type_text", text: "4111 1111 1111 1111")), secret)
        XCTAssertEqual(built(ActionStep(op: "type_text", text: "482913"), .init(command: "type the code 482913")), secret)
        XCTAssertFalse(SkillSecrets.isSecret("anna@example.com", label: "Email", role: "AXTextField", command: "log in with my password"))
        XCTAssertEqual(SkillSecrets.withoutSecrets(url: "https://a.example.com/x?code=99aa&tab=2"), "https://a.example.com/x?tab=2")
        for fine in ["Meeting at 10:30 with Anna", "sam@example.com", "Q3 2026 budget", "Covid19 update", "https://example.com/a1b2"] {
            XCTAssertFalse(SkillSecrets.isSecret(fine, label: "Subject", role: "AXTextField", command: "write it"), fine)
        }
    }

    func testFindingByNameOnly() {
        func node(_ id: Int, _ title: String, _ role: String = "AXButton", x: Int = 0, y: Int, enabled: Bool = true, context: String? = nil) -> AXNodeSnapshot {
            AXNodeSnapshot(id: id, role: role, title: title, value: nil, x: x, y: y, w: 80, h: 24, isEnabled: enabled, context: context)
        }
        func found(_ target: SkillTarget, _ nodes: [AXNodeSnapshot]) -> String {
            switch SkillTargetFinder.find(target, in: nodes) {
            case .found(let n): return "\(n.id)"
            case .onScreen: return "text"
            case .notReady: return "not ready"
            case .several(let n): return "several \(n)"
            case .missing: return "missing"
            }
        }
        let rows = [node(1, "Edit", y: 0, context: "Anna"), node(2, "Edit", y: 100, context: "Bram"), node(3, "Save as template", y: 200)]
        XCTAssertEqual(found(.init(label: "Edit", near: "Bram"), rows), "2")
        XCTAssertEqual(found(.init(label: "Edit"), rows), "several 2")
        XCTAssertEqual(found(.init(label: "Save"), rows), "missing")
        XCTAssertEqual(found(.init(label: "Send"), [node(1, "Send", y: 0, enabled: false)]), "not ready")
        XCTAssertEqual(found(.init(label: "Inbox (3)"), [node(1, "Inbox, 5 unread", "AXRow", y: 0)]), "1")
        XCTAssertEqual(found(.init(label: "July 5"), [node(1, "July 6", y: 0)]), "missing")
        XCTAssertEqual(SkillTargetFinder.neighbour(of: rows[1], in: rows, anchors: []), "Bram")
    }

    /// The bar shows a skill's name after "Loaded".
    func testTheBarSaysWhichSkillWasLoaded() {
        XCTAssertEqual(SkillText.barName("morning setup"), "morning setup")
        XCTAssertEqual(SkillText.barName("Anna's invoice, the big one for March"), "Annas invoice the big")
    }
}

/// Pictures of the Skills section, in light and dark. Opt-in: `BENSON_SKILLS_SNAPSHOT_DIR=/path swift test --filter SkillSnapshotTests`.
@MainActor
final class SkillSnapshotTests: XCTestCase {
    func testRenderSkillsSection() throws {
        guard let path = ProcessInfo.processInfo.environment["BENSON_SKILLS_SNAPSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set BENSON_SKILLS_SNAPSHOT_DIR to render the Skills section.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("benson-skill-pictures-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = SkillStore(fileURL: file)
        try picture(SkillsSettingsView(store: store), height: 190, to: folder, name: "skills-empty")

        let morning = try XCTUnwrap(store.saveSkill(name: "morning setup", steps: [
            SemanticStep(op: "open_app", target: "Slack"), SemanticStep(op: "arrange_window", layout: "left", app: "Slack"),
            SemanticStep(op: "open_url", url: "https://calendar.google.com"), SemanticStep(op: "press", label: "Week", role: "AXButton"),
            SemanticStep(op: "look", note: "it clicked something that has no name")
        ]))
        store.saveSkill(name: "invoice Anna", steps: [SemanticStep(op: "open_app", target: "Numbers"), SemanticStep(op: "key", key: "return")])
        store.setUseAutomatically(name: "invoice Anna", enabled: true)
        let old = try XCTUnwrap(store.saveSkill(name: "weekly report", steps: [SemanticStep(op: "open_app", target: "Pages")]))
        for _ in 0..<3 { store.recordFailure(id: old.id) }
        try picture(SkillsSettingsView(store: store, open: [morning.id]), height: 600, to: folder, name: "skills")
        try picture(SkillsSettingsView(isOn: .constant(false), store: store), height: 190, to: folder, name: "skills-off")
    }

    private func picture(_ view: SkillsSettingsView, height: CGFloat, to folder: URL, name: String) throws {
        for (mode, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            let form = Form { view }.formStyle(.grouped).environmentObject(SettingsNavigator())
            let host = NSHostingView(rootView: form)
            let frame = NSRect(x: 0, y: 0, width: 640, height: height)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            window.orderOut(nil)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name)-\(mode).png"))
        }
    }
}
