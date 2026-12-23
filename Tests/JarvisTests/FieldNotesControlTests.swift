import XCTest
@testable import JarvisCore

/// Wiz Field Notes, stage 1: Benson stops when told, acts only on what was approved, and stays out of what is not its
/// business. Each test names the case it covers.
final class FieldNotesControlTests: XCTestCase {
    /// A clock the test moves by hand.
    private final class Clock: @unchecked Sendable {
        var time: TimeInterval = 100
    }

    private func gate(_ clock: Clock) -> ControlGate {
        ControlGate(now: { clock.time })
    }

    // MARK: X21, N12: a stop ends what was under way

    func testAStopVoidsAnActionUnderWayForGood() throws {
        let clock = Clock()
        let gate = gate(clock)
        let ticket = try XCTUnwrap(gate.begin())
        XCTAssertTrue(gate.isValid(ticket))
        gate.stop()
        XCTAssertFalse(gate.isValid(ticket))
        gate.openForNewWork()
        XCTAssertFalse(gate.isValid(ticket), "New work must not revive the old action")
        XCTAssertNotNil(gate.begin())
    }

    func testAStepAlreadyQueuedFindsTheGateClosed() {
        let clock = Clock()
        let gate = gate(clock)
        gate.stop()
        XCTAssertFalse(gate.mayAct)
        XCTAssertTrue(gate.mayLook)
        clock.time += ControlGate.settleSeconds
        XCTAssertTrue(gate.mayAct)
    }

    // MARK: X05, X07: a pause stops looking and acting until it is lifted

    func testAPauseRefusesActionsAndCaptureUntilResumed() throws {
        let clock = Clock()
        let gate = gate(clock)
        let ticket = try XCTUnwrap(gate.begin())
        gate.pause(.privacy)
        XCTAssertFalse(gate.mayAct)
        XCTAssertFalse(gate.mayLook)
        clock.time += 3600
        gate.openForNewWork()
        XCTAssertFalse(gate.mayAct, "Neither time nor a new command lifts a pause")
        gate.resume(.privacy)
        XCTAssertTrue(gate.mayAct)
        XCTAssertFalse(gate.isValid(ticket), "What was under way before the pause does not carry on")
    }

    func testResumingATaskDoesNotEndAPrivacyPause() {
        let gate = gate(Clock())
        gate.pause(.takeover)
        gate.pause(.privacy)
        gate.resume(.takeover)
        XCTAssertFalse(gate.mayLook)
        gate.resume(.privacy)
        XCTAssertTrue(gate.mayLook)
    }

    func testCaptureStopsWhilePausedWhateverElseIsGoingOn() {
        XCTAssertEqual(
            ScreenCaptureResidency.decide(isSessionAwake: true, phase: .acting, hasRunningTask: true, isPaused: true),
            .stopNow
        )
    }

    func testOnlyWordsMeantForBensonResume() {
        XCTAssertTrue(PausePolicy.resumes("continue", fromOpenMic: false, wakeWord: "Benson"))
        XCTAssertTrue(PausePolicy.resumes("Benson, continue", fromOpenMic: true, wakeWord: "Benson"))
        XCTAssertFalse(PausePolicy.resumes("go ahead", fromOpenMic: true, wakeWord: "Benson"))
        XCTAssertFalse(PausePolicy.resumes("open Safari", fromOpenMic: false, wakeWord: "Benson"))
    }

    func testPauseByVoiceLeavesMusicCommandsAlone() {
        XCTAssertTrue(PausePolicy.isPauseCommand("Benson, stop watching my screen", duringTask: false, wakeWord: "Benson"))
        XCTAssertTrue(PausePolicy.isPauseCommand("privacy mode please", duringTask: false))
        XCTAssertTrue(PausePolicy.isPauseCommand("pause", duringTask: true))
        XCTAssertFalse(PausePolicy.isPauseCommand("pause", duringTask: false))
        XCTAssertFalse(PausePolicy.isPauseCommand("pause the music", duringTask: true))
    }

    // MARK: X02, X24: a yes counts only for what was asked about

    private func target(
        title: String = "Queue", element: String? = "AXButton|Approve", text: String? = nil,
        displays: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)], pid: pid_t = 7
    ) -> ApprovalTarget {
        ApprovalTarget(pid: pid, windowTitle: title, displays: displays, element: element, text: text)
    }

    func testAnUnchangedTargetKeepsItsApproval() {
        XCTAssertNil(ApprovalTarget.change(from: target(), to: target(), scope: .element))
        XCTAssertNil(ApprovalTarget.change(from: target(title: "(3) Inbox"), to: target(title: "(4) Inbox"), scope: .element))
    }

    func testAnyChangeWithdrawsTheApproval() {
        let before = target(text: "See you at 5")
        let changes = [
            target(text: "See you at 5", displays: []),
            target(text: "See you at 5", pid: 8),
            target(title: "Other", text: "See you at 5"),
            target(element: "AXButton|Reject", text: "See you at 5"),
            target(element: nil, text: "See you at 5"),
            target(text: "See you at 6")
        ]
        for after in changes {
            XCTAssertNotNil(ApprovalTarget.change(from: before, to: after, scope: .element), "\(after)")
        }
    }

    func testAShellCommandDoesNotDependOnTheScreen() {
        XCTAssertEqual(ApprovalTarget.scope(forOp: "click"), .element)
        XCTAssertEqual(ApprovalTarget.scope(forOp: "key"), .focus)
        XCTAssertEqual(ApprovalTarget.scope(forOp: "shell"), .none)
        XCTAssertNil(ApprovalTarget.change(from: target(), to: target(pid: 9), scope: .none))
    }

    // MARK: N05: a draft stays a draft

    func testUncertainWordsHoldTheSend() {
        for text in [
            "Prepare a 30-minute invite, but wait. Maybe send it as a test.",
            "Draft a reply to Sam but don't send it",
            "Write the post as a draft",
            "Make sure that you do not send it"
        ] {
            XCTAssertTrue(OutwardActionPolicy.asksForDraftOnly(text), text)
        }
        for text in ["Send Sam a message saying I will be late", "Tell Sam to wait for me", "Post this update"] {
            XCTAssertFalse(OutwardActionPolicy.asksForDraftOnly(text), text)
        }
    }

    func testOnlyAClearSendLiftsTheHold() {
        let hold = "Prepare a 30-minute invite, but wait."
        XCTAssertTrue(OutwardActionPolicy.isDraftOnly(utterances: [hold]))
        XCTAssertTrue(OutwardActionPolicy.isDraftOnly(utterances: [hold, "make the invite 45 minutes"]))
        XCTAssertFalse(OutwardActionPolicy.isDraftOnly(utterances: [hold, "ok send it"]))
        XCTAssertTrue(OutwardActionPolicy.isDraftOnly(utterances: ["send it", "actually don't send it"]))
    }

    private func risk(_ label: String, op: String = "press", app: String = "Google Chrome", _ outbound: SafetyOutboundContext) -> SafetyRisk? {
        SafetyGate.evaluateRisk(for: ActionStep(op: op, label: label), frontmostApp: app, outbound: outbound)
    }

    func testADraftNeverGoesOut() throws {
        var outbound = SafetyOutboundContext()
        outbound.draftOnly = true
        for label in ["Send invites", "Send", "Publish"] {
            XCTAssertTrue(try XCTUnwrap(risk(label, outbound)).dropsStep, label)
        }
    }

    func testPublishingAsksUnlessTheUserAskedForIt() throws {
        var outbound = SafetyOutboundContext()
        outbound.userCommand = "Tidy up this page"
        let card = try XCTUnwrap(risk("Publish", outbound))
        XCTAssertFalse(card.dropsStep)
        outbound.userCommand = "Fix the title and publish it"
        XCTAssertNil(risk("Publish", outbound))
        XCTAssertNil(OutwardActionPolicy.verb(forButton: "How to publish a book"))
        XCTAssertFalse(OutwardActionPolicy.commandAsks(for: "invite", in: "Prepare an invite for Friday"))
        XCTAssertTrue(OutwardActionPolicy.commandAsks(for: "invite", in: "Send the invite"))
    }

    // MARK: N23: one message, once

    func testTheSameWordsToTheSamePlaceCountAsSent() {
        var ledger = SentLedger()
        let now = Date()
        ledger.note(text: "On my  way", place: "(2) Sam", bundleID: "chat", at: now)
        XCTAssertTrue(ledger.alreadySent(text: "on my way", place: "Sam", bundleID: "chat", now: now.addingTimeInterval(60)))
        XCTAssertFalse(ledger.alreadySent(text: "on my way", place: "Alex", bundleID: "chat", now: now))
        XCTAssertFalse(ledger.alreadySent(text: "on my way", place: "Sam", bundleID: "chat", now: now.addingTimeInterval(3600)))
    }

    func testReturnAfterASendIsNotASecondSend() throws {
        var outbound = SafetyOutboundContext()
        outbound.windowTitle = "Sam"
        outbound.nothingNewToSend = true
        let step = ActionStep(op: "key", key: "return")
        XCTAssertTrue(try XCTUnwrap(SafetyGate.evaluateRisk(for: step, frontmostApp: "Messages", outbound: outbound)).dropsStep)
    }

    func testTheOpenConversationMustBeTheOneNamed() {
        XCTAssertTrue(OutwardActionPolicy.windowNamesRecipient("Sam Reed", dictated: "tell sam I am late"))
        XCTAssertFalse(OutwardActionPolicy.windowNamesRecipient("Alex - WhatsApp", dictated: "message sam on whatsapp"))
    }

    // MARK: N18: only Benson's own clean tabs close

    func testBensonClosesOnlyTabsItOpenedAndDidNotTypeInto() {
        var tabs = OwnedTabs()
        tabs.noteOpened("https://example.com/a")
        tabs.noteOpened("https://example.com/b")
        tabs.noteEdited("https://example.com/b")
        XCTAssertTrue(tabs.mayClose("https://example.com/a"))
        XCTAssertFalse(tabs.mayClose("https://example.com/b"))
        XCTAssertFalse(tabs.mayClose("https://example.com/mine"))
    }

    func testTheUserMayNameATabToClose() {
        XCTAssertTrue(OwnedTabs.command("close the YouTube tab", asksToClose: "youtube.com"))
        XCTAssertFalse(OwnedTabs.command("close the tabs you opened", asksToClose: "youtube.com"))
        XCTAssertFalse(OwnedTabs.command("find a flight", asksToClose: "flights"))
        XCTAssertTrue(OwnedTabs.commandAsksToCloseFront("close this tab"))
        XCTAssertFalse(OwnedTabs.commandAsksToCloseFront("close your temporary tabs"))
    }

    func testClosingTheUsersTabWithTheKeyboardIsDropped() throws {
        var outbound = SafetyOutboundContext()
        let step = ActionStep(op: "hotkey", keys: ["cmd", "w"])
        XCTAssertNil(SafetyGate.evaluateRisk(for: step, frontmostApp: "Safari", outbound: outbound))
        outbound.mayCloseFrontTab = false
        XCTAssertTrue(try XCTUnwrap(SafetyGate.evaluateRisk(for: step, frontmostApp: "Safari", outbound: outbound)).dropsStep)
    }

    // MARK: X27: no way around a refusal

    func testAPageThatRefusesAutomationEndsTheRun() {
        XCTAssertTrue(ServiceBoundaryPolicy.isRefusal(windowTitle: "Just a moment...", texts: []))
        XCTAssertTrue(ServiceBoundaryPolicy.isRefusal(windowTitle: "Shop", texts: ["Automated interaction is not permitted on this service."]))
        XCTAssertFalse(ServiceBoundaryPolicy.isRefusal(
            windowTitle: "Search",
            texts: Array(repeating: "Result", count: ServiceBoundaryPolicy.maxPageItems) + ["Verify you are human: how it works"]
        ))
        XCTAssertTrue(ServiceBoundaryPolicy.isFetchRefusal("HTTP 403 fetching https://example.com"))
        XCTAssertFalse(ServiceBoundaryPolicy.isFetchRefusal("HTTP 500 fetching https://example.com"))
    }

    func testAHumanCheckIsNeverPressed() throws {
        XCTAssertTrue(try XCTUnwrap(risk("I'm not a robot", SafetyOutboundContext())).dropsStep)
    }

    // MARK: N04: signing in is the user's

    func testASignInPageIsRecognized() {
        XCTAssertTrue(SignInPolicy.isSignIn(windowTitle: "Sign in - Google Accounts"))
        XCTAssertFalse(SignInPolicy.isSignIn(windowTitle: "Quarterly report"))
    }
}
