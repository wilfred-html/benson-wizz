import XCTest
@testable import JarvisCore

/// The two switches in Settings. Off means nothing new is saved and nothing saved is used, and what is saved stays.
@MainActor
final class MemoryAndSkillsSwitchTests: XCTestCase {
    private final class Switch: @unchecked Sendable { var on = true }

    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("benson-switches-\(UUID().uuidString)")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    func testMemoryOffAddsNothingAndSendsNothing() {
        let memory = Switch()
        let store = JarvisMemoryStore(fileURL: folder.appendingPathComponent("memory.md"), isOn: { memory.on })
        XCTAssertNotNil(store.appendBullet("I prefer Apple Mail"))
        XCTAssertEqual(store.loadPromptSnippet(), "- I prefer Apple Mail")

        memory.on = false
        XCTAssertNil(store.loadPromptSnippet())
        XCTAssertNil(store.appendBullet("My team is in Lisbon"))

        memory.on = true
        XCTAssertEqual(store.loadPromptSnippet(), "- I prefer Apple Mail")

        // Clearing works either way.
        memory.on = false
        store.clear()
        memory.on = true
        XCTAssertNil(store.loadPromptSnippet())
    }

    func testSkillsOffRunNothingAndMakeNothing() async throws {
        let uses = Switch()
        let store = SkillStore(fileURL: folder.appendingPathComponent("skills.json"), isOn: { uses.on })
        let recorder = SkillRecorder(isOn: { uses.on })
        let skills = SkillAssistant(store: store, recorder: recorder)
        skills.isInstalledApp = { _ in false }
        skills.confirm = { _ in true }
        var ran: [String] = []
        func say(_ words: String) async -> String? { await skills.handle(words) { ran.append($0.name); return "" } }

        store.saveSkill(name: "morning setup", steps: [SemanticStep(op: "open_app", target: "Slack")])
        store.setUseAutomatically(name: "morning setup", enabled: true)

        uses.on = false
        for words in ["morning setup", "run the backup script", "open Slack", "save this file", "delete the last line"] {
            let reply = await say(words)
            XCTAssertNil(reply, words)
        }
        for words in ["run my morning setup skill", "save that as a skill called note time", "what skills do I have"] {
            let reply = await say(words)
            XCTAssertEqual(reply, "Skills are off. You can turn them on in Settings, under General.", words)
        }
        XCTAssertTrue(ran.isEmpty)

        recorder.noteInstant(command: "open Notes", reply: "", actions: [ActionStep(op: "open_app", target: "Notes")], app: "Finder")
        recorder.begin(command: "book the room")
        recorder.record(ActionStep(op: "open_url", url: "https://rooms.example.com"))
        recorder.finish(completed: true)
        XCTAssertTrue(recorder.entries.isEmpty)

        uses.on = true
        XCTAssertEqual(store.allSkills().map(\.name), ["morning setup"])
        _ = await say("morning setup")
        XCTAssertEqual(ran, ["morning setup"])
    }
}
