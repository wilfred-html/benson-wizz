import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

/// Whole skills, from doing a task once to saying its name later, against a made-up Mac: apps take time to open, pages
/// take time to load, buttons appear late or move. Nothing here touches the real screen, apps, mouse or keyboard.
@MainActor
final class SkillPlaybackTests: XCTestCase {

    // MARK: - The made-up Mac

    /// Time only passes when something waits or acts, so the measured times are exact and the tests are instant.
    @MainActor
    final class Desk: SkillStage {
        struct App {
            var openMs = 300
            var windowMs = 100
            var elements: [AXNodeSnapshot] = []
            var hasWindow = false
        }

        var apps: [String: App] = [:]
        /// What a press, key or page does: "press Compose", "hotkey cmd+n", "open mail.example.com".
        var effects: [String: [(ms: Int, change: @MainActor (Desk) -> Void)]] = [:]
        var front = "Finder"
        var host: String?
        var loading = false
        var focusedField = false
        var texts: Set<String> = []
        /// What was done, in order, as "op target".
        var did: [String] = []
        var cards: [SafetyRisk] = []
        var approve = true
        var interruptions: [SkillInterruption] = []
        /// Called before each step; may make the user step in.
        var beforeStep: (@MainActor (Int) -> Void)?
        var privateTyping = 0
        var allowed: Set<String> = []
        var webTainted = false
        var typed = ""
        var failOnce: Set<String> = []
        var layouts: [String: String] = [:]

        static let lookMs = 12, pressMs = 25, keyMs = 15, typeMs = 40, openMs = 30

        private(set) var clock = 0
        private var later: [(at: Int, change: @MainActor (Desk) -> Void)] = []

        func pass(_ ms: Int) {
            let end = clock + ms
            while let next = later.min(by: { $0.at < $1.at }), next.at <= end {
                later.removeAll { $0.at == next.at }
                clock = max(clock, next.at)
                next.change(self)
            }
            clock = end
        }

        func after(_ ms: Int, _ change: @escaping @MainActor (Desk) -> Void) {
            var at = clock + ms
            while later.contains(where: { $0.at == at }) { at += 1 }
            later.append((at, change))
        }

        private func happen(_ event: String) {
            for effect in effects[event] ?? [] { after(effect.ms, effect.change) }
        }

        func uptime() -> Double { Double(clock) / 1000 }
        func frontApp() -> String { front }
        func interruption() -> SkillInterruption? { interruptions.first }
        func waitForResume() async -> Bool {
            pass(2_000)
            interruptions.removeAll()
            return true
        }
        func waitForPrivateTyping() async -> Bool {
            privateTyping += 1
            pass(3_000)
            return true
        }
        func find(_ target: SkillTarget) async -> SkillSighting {
            pass(Self.lookMs)
            return SkillTargetFinder.find(target, in: apps[front]?.elements ?? [])
        }
        func waitForChange(upToMs: Int) async -> Bool {
            guard let next = later.map(\.at).min(), next <= clock + upToMs else {
                pass(upToMs)
                return false
            }
            pass(next - clock)
            return true
        }
        func settle(before op: String) async { pass(30) }
        func hasWindow(_ app: String) async -> Bool {
            pass(4)
            return front == app && apps[app]?.hasWindow == true
        }
        func pageHost() async -> String? {
            pass(4)
            return host
        }
        func pageLoaded() async -> Bool? {
            pass(4)
            return !loading
        }
        func hasTextFocus() async -> Bool {
            pass(4)
            return focusedField
        }
        func isVisible(_ text: String) async -> Bool {
            pass(60)
            return texts.contains(text)
        }
        func allowSite(_ host: String) { allowed.insert(host) }

        func perform(_ action: ActionStep) async -> SkillOutcome {
            beforeStep?(did.count)
            if interruptions.first != nil { return .interrupted }
            let node = action.id.flatMap { id in apps[front]?.elements.first { $0.id == id } }
            let title = node?.title ?? action.label ?? action.target ?? ""
            // The real safety check, with what the real one would know.
            let risk = SafetyGate.evaluateRisk(
                for: action, frontmostApp: front, targetElementTitle: title, webTainted: webTainted, allowedWebHosts: allowed,
                outbound: SafetyOutboundContext(recentTypedText: typed)
            )
            if let risk {
                if risk.hardBlocked { return .blocked(risk.reason) }
                cards.append(risk)
                pass(1_500)
                if !approve { return .declined }
            }
            if failOnce.remove(title) != nil { return .notDone("could not press \(title)") }
            switch action.op {
            case "open_app":
                let name = action.target ?? ""
                guard apps[name] != nil else { return .notDone("no app called \(name)") }
                pass(Self.openMs)
                did.append("open_app \(name)")
                after(apps[name]!.hasWindow ? 40 : apps[name]!.openMs) { $0.front = name }
                after((apps[name]!.hasWindow ? 40 : apps[name]!.openMs) + apps[name]!.windowMs) { $0.apps[name]?.hasWindow = true }
                happen("open \(name)")
            case "open_url":
                pass(Self.openMs)
                did.append("open_url \(action.url ?? "")")
                webTainted = true
                loading = true
                let site = SkillRunner.host(action.url) ?? ""
                after(80) { $0.front = "Safari"; $0.apps["Safari", default: App()].hasWindow = true }
                happen("open \(site)")
            case "ax_press", "press", "ocr_click", "double_click", "right_click":
                pass(Self.pressMs)
                did.append("press \(title)")
                happen("press \(title)")
            case "ax_set_value":
                pass(Self.typeMs)
                did.append("fill \(title) = \(action.text ?? "")")
                typed = action.text ?? ""
            case "type_text":
                guard focusedField else { return .unsure("nothing to type in") }
                pass(Self.typeMs)
                did.append("type \(action.text ?? "")")
                typed = action.text ?? ""
            case "key", "hotkey":
                let keys = (action.keys ?? [action.key ?? ""]).joined(separator: "+")
                pass(Self.keyMs)
                did.append("\(action.op) \(keys)")
                happen("\(action.op) \(keys)")
            case "arrange_window":
                guard apps[front]?.hasWindow == true else { return .notDone("no window") }
                pass(20)
                layouts[front] = action.layout
                did.append("arrange \(front) \(action.layout ?? "")")
            default:
                pass(20)
                did.append("\(action.op) \(action.target ?? "")")
            }
            return .done
        }

        func say(_ command: String) async -> SkillOutcome {
            beforeStep?(did.count)
            pass(Self.keyMs)
            did.append("say \(command)")
            happen("say \(command)")
            return .done
        }
    }

    static func button(_ id: Int, _ title: String, role: String = "AXButton", value: String? = nil, x: Int = 100, y: Int? = nil,
                       enabled: Bool? = true, context: String? = nil) -> AXNodeSnapshot {
        AXNodeSnapshot(id: id, role: role, title: title, value: value, x: x, y: y ?? id * 40, w: 90, h: 26, isEnabled: enabled, context: context)
    }

    // MARK: - Doing it once and saving it by voice

    private var folder: URL!
    private var store: SkillStore!
    private var recorder: SkillRecorder!
    private var skills: SkillAssistant!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("benson-skill-tests-\(UUID().uuidString)")
        store = SkillStore(fileURL: folder.appendingPathComponent("skills.json"))
        recorder = SkillRecorder()
        skills = SkillAssistant(store: store, recorder: recorder)
        skills.confirm = { _ in true }
        skills.shortcutTriggers = { [] }
        skills.isInstalledApp = { ["mail", "slack", "calendar", "notes", "safari"].contains($0.lowercased()) }
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    /// A command Benson planned: its steps, each with the element it hit.
    private func planned(_ command: String, app: String, asked: Bool = true, _ steps: [(ActionStep, SkillStepBuilder.Context)]) {
        recorder.begin(command: command)
        for (action, context) in steps {
            var context = context
            context.app = context.app ?? app
            context.siteWasAsked = asked
            recorder.record(action, context: context)
        }
        recorder.finish(completed: true)
    }

    private func hit(_ label: String, _ role: String = "AXButton", near: String? = nil, app: String? = nil, detail: String = "") -> SkillStepBuilder.Context {
        .init(label: label, role: role, near: near, app: app, detail: detail)
    }

    private func say(_ words: String, on desk: Desk? = nil) async -> (reply: String?, run: SkillRun?) {
        var result: SkillRun?
        let reply = await skills.handle(words) { skill in
            guard let desk else { return "" }
            result = await SkillRunner(steps: skill.steps, stage: desk).run()
            return ""
        }
        return (reply, result)
    }

    private func report(_ name: String, _ run: SkillRun) {
        print("SKILL-TIME \(run.log(name: name))")
        for t in run.timings { print("SKILL-TIME    \(t.step + 1). \(t.text): waited \(t.waitMs) ms, did it in \(t.actMs) ms") }
    }

    // MARK: 1. Several apps and sites, asked for one after another

    func testMorningSetupIsSeveralCommandsInOneSkill() async throws {
        recorder.noteInstant(command: "open slack", reply: "", actions: [ActionStep(op: "open_app", target: "Slack")], app: "Finder")
        recorder.noteInstant(command: "open calendar", reply: "", actions: [ActionStep(op: "open_app", target: "Calendar")], app: "Slack")
        recorder.noteInstant(command: "go to mail.example.com", reply: "", actions: [ActionStep(op: "open_url", url: "https://mail.example.com")], app: "Calendar")
        planned("open our notes site", app: "Safari", [(ActionStep(op: "open_url", url: "https://notes.example.com/team"), .init())])

        let saved = await say("save that as a skill called morning setup")
        XCTAssertEqual(saved.reply, "Saved \u{201C}morning setup\u{201D}: open Slack, open Calendar, open mail.example.com, open notes.example.com/team.")

        let desk = Desk()
        desk.apps = ["Slack": .init(openMs: 900), "Calendar": .init(openMs: 500), "Finder": .init(hasWindow: true)]
        let run = try await XCTUnwrapAsync(await say("morning setup", on: desk).run)
        XCTAssertEqual(run.end, .finished)
        XCTAssertEqual(desk.did, ["open_app Slack", "open_app Calendar", "open_url https://mail.example.com", "open_url https://notes.example.com/team"])
        // Opening things needs no waiting in between.
        XCTAssertLessThan(run.waitMs, 50)
        report("morning setup", run)
    }

    // MARK: 2. Arranging windows

    func testWindowsAreArrangedOnlyOnceTheyAreThere() async throws {
        planned("put notes on the left and safari on the right", app: "Notes", [
            (ActionStep(op: "open_app", target: "Notes"), .init()),
            (ActionStep(op: "arrange_window", layout: "left_half"), .init()),
            (ActionStep(op: "open_app", target: "Safari"), .init()),
            (ActionStep(op: "arrange_window", layout: "right_half"), .init(app: "Safari"))
        ])
        _ = await say("make that a skill called side by side")

        let desk = Desk()
        desk.apps = ["Notes": .init(openMs: 1_400, windowMs: 600), "Safari": .init(openMs: 700, windowMs: 250)]
        let run = try await XCTUnwrapAsync(await say("side by side", on: desk).run)
        XCTAssertEqual(run.end, .finished)
        XCTAssertEqual(desk.layouts, ["Notes": "left", "Safari": "right"])
        // It waited for the windows (1400+600 and 700+250 ms) and hardly longer.
        XCTAssertLessThan(run.waitMs, 2_000 + 950 + 300)
        report("side by side", run)
    }

    // MARK: 3. Starting a document

    func testStartingADocumentTypesOnlyWhenTheTextBoxIsReady() async throws {
        planned("start a new note called standup notes", app: "Notes", [
            (ActionStep(op: "open_app", target: "Notes"), .init()),
            (ActionStep(op: "hotkey", keys: ["cmd", "n"]), .init()),
            (ActionStep(op: "type_text", text: "Standup notes"), .init(hadTextFocus: true)),
            (ActionStep(op: "key", key: "return"), .init()),
            (ActionStep(op: "type_text", text: "Yesterday:"), .init(hadTextFocus: true))
        ])
        _ = await say("turn what we just did into a skill called standup notes")

        let desk = Desk()
        desk.apps = ["Notes": .init(openMs: 600)]
        desk.effects["hotkey cmd+n"] = [(450, { $0.focusedField = true })]
        let run = try await XCTUnwrapAsync(await say("run standup notes", on: desk).run)
        XCTAssertEqual(run.end, .finished)
        XCTAssertEqual(desk.did, ["open_app Notes", "hotkey cmd+n", "type Standup notes", "key return", "type Yesterday:"])
        XCTAssertGreaterThanOrEqual(run.timings[2].waitMs, 430, "It must not type before the new note is there")
        XCTAssertLessThan(run.timings[2].waitMs, 560)
        report("standup notes", run)
    }

    // MARK: 4. A form that needs a yes

    private func saveInvoiceForm() async {
        planned("fill in the invoice form for Anna and submit it", app: "Safari", [
            (ActionStep(op: "open_url", url: "https://forms.example.com/invoice"), .init()),
            (ActionStep(op: "ax_set_value", id: 3, text: "Anna Petrov"), hit("Client", "AXTextField")),
            (ActionStep(op: "ax_set_value", id: 4, text: "450"), hit("Amount", "AXTextField")),
            (ActionStep(op: "press", label: "Send invoice"), hit("Send invoice"))
        ])
        _ = await say("save that as a skill called invoice Anna")
    }

    private func formDesk() -> Desk {
        let desk = Desk()
        desk.apps["Safari"] = .init()
        desk.host = "old.example.com"
        // The page that was open before also has such a button.
        desk.apps["Safari"]?.elements = [Self.button(1, "Send invoice")]
        desk.effects["open forms.example.com"] = [
            (700, { $0.host = "forms.example.com"; $0.apps["Safari"]?.elements = [] }),
            (1_600, {
                $0.loading = false
                $0.apps["Safari"]?.elements = [
                    Self.button(3, "Client", role: "AXTextField"), Self.button(4, "Amount", role: "AXTextField"), Self.button(5, "Send invoice")
                ]
            })
        ]
        return desk
    }

    func testAFormAsksEveryTimeBeforeItIsSent() async throws {
        await saveInvoiceForm()
        for _ in 0..<2 {
            let desk = formDesk()
            let run = try await XCTUnwrapAsync(await say("invoice Anna", on: desk).run)
            XCTAssertEqual(run.end, .finished)
            XCTAssertEqual(desk.did, ["open_url https://forms.example.com/invoice", "fill Client = Anna Petrov", "fill Amount = 450", "press Send invoice"])
            XCTAssertEqual(desk.cards.count, 1, "Sending asks, each time")
            XCTAssertEqual(desk.cards.first?.canAlwaysAllow, false, "A skill never turns sending into something that is always allowed")
            report("invoice Anna", run)
        }
    }

    func testSayingNoStopsTheSkill() async throws {
        await saveInvoiceForm()
        let desk = formDesk()
        desk.approve = false
        let run = try await XCTUnwrapAsync(await say("invoice Anna", on: desk).run)
        XCTAssertEqual(run.end, .declined(at: 3))
        XCTAssertFalse(desk.did.contains("press Send invoice"))
    }

    // MARK: 5. Something has moved

    func testAMovedButtonAndAChangedCountAreStillFound() async throws {
        planned("open the inbox and start an email to the team", app: "Mail", [
            (ActionStep(op: "open_app", target: "Mail"), .init()),
            (ActionStep(op: "click", x: 60, y: 200), hit("Inbox (3)", "AXRow")),
            (ActionStep(op: "click", x: 900, y: 40), hit("New Message")),
            (ActionStep(op: "type_text", text: "team@example.com"), .init(hadTextFocus: true))
        ])
        _ = await say("save this as a skill named team email")

        let desk = Desk()
        desk.apps["Mail"] = .init(openMs: 400, elements: [Self.button(1, "Inbox (12)", role: "AXRow", x: 700, y: 610)])
        // The button is somewhere else now, and only shows after the inbox has opened.
        desk.effects["press Inbox (12)"] = [(350, { $0.apps["Mail"]?.elements.append(Self.button(9, "New Message", x: 40, y: 700)) })]
        desk.effects["press New Message"] = [(200, { $0.focusedField = true })]
        let run = try await XCTUnwrapAsync(await say("team email", on: desk).run)
        XCTAssertEqual(run.end, .finished)
        XCTAssertEqual(desk.did, ["open_app Mail", "press Inbox (12)", "press New Message", "type team@example.com"])
        report("team email", run)
    }

    func testAButtonThatIsGoneIsHandedOverFromThereAndNothingIsSentTwice() async throws {
        planned("tell the team I'm in and then archive the thread", app: "Slack", [
            (ActionStep(op: "open_app", target: "Slack"), .init()),
            (ActionStep(op: "type_text", text: "I'm in, ping me if you need anything"), .init(hadTextFocus: true)),
            (ActionStep(op: "press", label: "Send"), hit("Send")),
            (ActionStep(op: "press", label: "Archive"), hit("Archive"))
        ])
        _ = await say("save that as a skill called say hi")

        let desk = Desk()
        desk.focusedField = true
        desk.apps["Slack"] = .init(elements: [Self.button(1, "Send"), Self.button(2, "Archive all")])
        let run = try await XCTUnwrapAsync(await say("say hi", on: desk).run)
        guard case .needsHelp(let at, let why) = run.end else { return XCTFail("\(run.end)") }
        XCTAssertEqual(at, 3)
        XCTAssertEqual(why, "\u{201C}Archive\u{201D} is not on the screen")
        XCTAssertFalse(desk.did.contains("press Archive all"), "Never the next best button")
        XCTAssertEqual(desk.cards.count, 1)

        let steps = try XCTUnwrap(store.lookupByName("say hi")).steps
        let handoff = SkillHandoff(name: "say hi", steps: steps, next: at, why: why)
        XCTAssertTrue(handoff.plannerCommand.contains("Already done, never do these again: 1. Open Slack; 2. Type"))
        XCTAssertTrue(handoff.plannerCommand.contains("Still to do, in this order: 4. Click"))
        // The planner may finish, but not send or type the same again.
        XCTAssertNotNil(handoff.refusal(for: ActionStep(op: "press", label: "Send"), typedSince: 0, finalSince: 0))
        XCTAssertNotNil(handoff.refusal(for: ActionStep(op: "click", x: 1, y: 1), targetTitle: "Send", typedSince: 0, finalSince: 0))
        XCTAssertNotNil(handoff.refusal(for: ActionStep(op: "type_text", text: "I'm in, ping me if you need anything"), typedSince: 0, finalSince: 0))
        XCTAssertNil(handoff.refusal(for: ActionStep(op: "press", label: "Archive all"), typedSince: 0, finalSince: 0))
    }

    // MARK: 6. A slow page, a switch, and the user stepping in

    func testASlowPageIsWaitedForAndAFastOneIsNot() async throws {
        planned("open the dashboard and export it", app: "Safari", [
            (ActionStep(op: "open_url", url: "https://stats.example.com"), .init()),
            (ActionStep(op: "press", label: "Export"), hit("Export"))
        ])
        _ = await say("create a skill from that and call it export stats")
        func run(ready ms: Int) async throws -> SkillRun {
            let desk = Desk()
            let arrives: @MainActor @Sendable (Desk) -> Void = { $0.host = "stats.example.com" }
            let loads: @MainActor @Sendable (Desk) -> Void = { $0.loading = false; $0.apps["Safari"]?.elements = [Self.button(2, "Export")] }
            desk.effects["open stats.example.com"] = [(min(ms, 300), arrives), (ms, loads)]
            let run = try await XCTUnwrapAsync(await say("export stats", on: desk).run)
            XCTAssertEqual(run.end, .finished)
            return run
        }
        let fast = try await run(ready: 350), slow = try await run(ready: 6_000)
        XCTAssertLessThan(fast.waitMs, 350 + 100)
        XCTAssertGreaterThan(slow.waitMs, 5_900)
        XCTAssertLessThan(slow.waitMs, 6_000 + 250)
        report("export stats, page ready after 350 ms", fast)
        report("export stats, page ready after 6000 ms", slow)
    }

    func testASwitchThatIsAlreadyRightIsLeftAlone() async throws {
        planned("turn on wifi calling", app: "System Settings", [
            (ActionStep(op: "press", label: "Wi-Fi Calling"), hit("Wi-Fi Calling", "AXSwitch", detail: "pressed Switch \"Wi-Fi Calling\", now on"))
        ])
        _ = await say("save that as a skill called calls on")
        for (value, presses) in [("on", 0), ("off", 1)] {
            let desk = Desk()
            desk.front = "System Settings"
            desk.apps["System Settings"] = .init(elements: [Self.button(1, "Wi-Fi Calling", role: "AXSwitch", value: value)], hasWindow: true)
            let run = try await XCTUnwrapAsync(await say("calls on", on: desk).run)
            XCTAssertEqual(run.end, .finished)
            XCTAssertEqual(desk.did.count, presses)
        }
    }

    func testTakingTheMousePausesAndTheStepIsNotLostOrDoubled() async throws {
        await saveInvoiceForm()
        let desk = formDesk()
        desk.beforeStep = { [weak desk] count in
            guard let desk, count == 2, desk.privateTyping == 0 else { return }
            desk.privateTyping = 1
            desk.interruptions = [.paused]
        }
        let run = try await XCTUnwrapAsync(await say("invoice Anna", on: desk).run)
        XCTAssertEqual(run.end, .finished)
        XCTAssertEqual(desk.did.filter { $0.hasPrefix("fill Amount") }.count, 1)
        XCTAssertEqual(desk.did.count, 4)
    }

    func testNewWordsStopTheSkillWhereItIs() async throws {
        await saveInvoiceForm()
        let desk = formDesk()
        desk.beforeStep = { [weak desk] count in if count == 2 { desk?.interruptions = [.newWords] } }
        let run = try await XCTUnwrapAsync(await say("invoice Anna", on: desk).run)
        XCTAssertEqual(run.end, .needsHelp(at: 2, why: "you said something new"))
        XCTAssertEqual(desk.did.count, 2)
    }

    // MARK: 7. Private text

    func testAPasswordIsNeverSavedAndTheUserTypesIt() async throws {
        planned("log in to the portal with my password hunter22x", app: "Safari", [
            (ActionStep(op: "open_url", url: "https://portal.example.com/login?token=abc123def456&lang=en"), .init()),
            (ActionStep(op: "ax_set_value", id: 1, text: "sam@example.com"), hit("Email", "AXTextField")),
            (ActionStep(op: "ax_set_value", id: 2, text: "hunter22x"), hit("Password", "AXSecureTextField")),
            (ActionStep(op: "press", label: "Log in"), hit("Log in"))
        ])
        let saved = await say("save that as a skill called portal")
        XCTAssertTrue(saved.reply?.contains("I didn't keep the private text") == true, saved.reply ?? "")
        let file = try String(contentsOf: store.url, encoding: .utf8)
        for secret in ["hunter22x", "abc123def456"] { XCTAssertFalse(file.contains(secret), secret) }

        let desk = Desk()
        desk.effects["open portal.example.com"] = [(400, {
            $0.host = "portal.example.com"
            $0.loading = false
            $0.apps["Safari"]?.elements = [Self.button(1, "Email", role: "AXTextField"), Self.button(3, "Log in")]
        })]
        let run = try await XCTUnwrapAsync(await say("open the portal skill", on: desk).run)
        XCTAssertEqual(run.end, .finished)
        XCTAssertEqual(desk.privateTyping, 1)
        XCTAssertEqual(desk.did.last, "press Log in")
    }

    // MARK: 8. Steps that can't be repeated

    func testAStepWithoutANameIsSaidWhenSavingAndHandedOver() async throws {
        planned("open the board and click the blue dot", app: "Safari", [
            (ActionStep(op: "open_url", url: "https://board.example.com"), .init()),
            (ActionStep(op: "click", x: 412, y: 300), .init()),
            (ActionStep(op: "press", label: "Share"), hit("Share"))
        ])
        let saved = await say("save that as a skill called board")
        XCTAssertTrue(saved.reply?.contains("I can't repeat step 2 exactly, because it clicked something that has no name") == true, saved.reply ?? "")
        XCTAssertEqual(store.lookupByName("board")?.steps.count, 3, "No step goes missing")
        let desk = Desk()
        desk.effects["open board.example.com"] = [(100, { $0.host = "board.example.com"; $0.loading = false })]
        let run = try await XCTUnwrapAsync(await say("board skill", on: desk).run)
        XCTAssertEqual(run.end, .needsHelp(at: 1, why: "it clicked something that has no name"))
        XCTAssertEqual(desk.did.count, 1)
    }

    func testAStepThatFailsOnceIsTriedAgainButOneThatMayHaveWorkedIsNot() async throws {
        await saveInvoiceForm()
        let desk = formDesk()
        desk.failOnce = ["Send invoice"]
        let retried = try await XCTUnwrapAsync(await say("invoice Anna", on: desk).run)
        XCTAssertEqual(retried.end, .finished)
        XCTAssertEqual(desk.did.filter { $0 == "press Send invoice" }.count, 1)

        XCTAssertEqual(SkillOutcome.read(op: "shell", results: ["ERR shell: exit 1"], failed: true, privateField: false), .unsure("exit 1"))
        XCTAssertEqual(SkillOutcome.read(op: "ax_press", results: ["ERR ax_press: gone"], failed: true, privateField: false), .notDone("gone"))
        XCTAssertEqual(SkillOutcome.read(op: "press", results: ["CANCELLED by user safety gate: Send"], failed: false, privateField: false), .declined)
        XCTAssertEqual(SkillOutcome.read(op: "shell", results: ["BLOCKED by security policy: no"], failed: true, privateField: false), .blocked("no"))
        XCTAssertEqual(SkillOutcome.read(op: "press", results: [], failed: false, privateField: false), .interrupted)
    }
}

/// The way from a skill to `executeBatch` and SafetyGate, with steps that touch nothing: a pause, and an address that
/// is always refused.
@MainActor
final class SkillBridgeTests: XCTestCase {
    func testStepsGoThroughExecuteBatchAndTheSafetyGate() async throws {
        let state = AppState.shared
        let chimes = state.enableChimes
        state.enableChimes = false
        StatusPillController.shared.isDisplayEnabled = false
        defer {
            state.enableChimes = chimes
            StatusPillController.shared.isDisplayEnabled = true
            state.dismissReply()
            state.liveStatusText = ""
            state.phase = .sleeping
            SkillRecorder.shared.clear()
        }
        let pauses = BensonSkill(name: "two pauses", steps: [SemanticStep(op: "wait_ms"), SemanticStep(op: "wait_ms")])
        let playing = Task { await JarvisOrchestrator.shared.playSkillInTests(pauses) }
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(state.liveStatusText, "Loaded")
        XCTAssertEqual(state.liveStatusTarget, "two pauses")
        let reply = await playing.value
        XCTAssertEqual(reply, "")
        XCTAssertEqual(SkillRecorder.shared.entries.last?.skillName, "two pauses")
        let line = try XCTUnwrap(state.recentLog.first { $0.contains("Skill \"two pauses\": 2 steps in") })
        print("SKILL-TIME \(line)")

        let unsafe = BensonSkill(name: "bad link", steps: [SemanticStep(op: "wait_ms"), SemanticStep(op: "open_url", url: "file:///etc/passwd", asked: true)])
        let refused = await JarvisOrchestrator.shared.playSkillInTests(unsafe)
        XCTAssertTrue(refused.hasPrefix("\u{201C}bad link\u{201D} stopped at step 2:"), refused)
        XCTAssertEqual(SkillRecorder.shared.entries.last?.skillName, "two pauses", "A skill that was stopped has not run")
    }
}

/// `XCTUnwrap` for a value that is awaited.
@MainActor
func XCTUnwrapAsync<T: Sendable>(_ value: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let result = try await value()
    return try XCTUnwrap(result, file: file, line: line)
}
