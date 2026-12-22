import XCTest
@testable import JarvisCore

/// A "done" after a step that did nothing: the model hears it and gets one try at another way.
final class TurnEffectPolicyTests: XCTestCase {
    private func verdict(_ op: String, keys: String = "", stateChanged: Bool = false, screen: TurnEffectPolicy.Screen,
                         expectation: TurnEffectPolicy.Expectation = .none, sent: Bool = false, typing: Bool = false) -> TurnEffectPolicy.Verdict {
        TurnEffectPolicy.verdict(.init(op: op, keys: keys, stateChanged: stateChanged, screen: screen, expectation: expectation,
                                       sent: sent, textFieldHasFocus: typing))
    }

    /// The owner's case: F11 in a full-screen Space, on a page that never stops moving, looking for the word "Desktop"
    /// that was already on the page.
    func testShowDesktopThatDidNothingOnAMovingPage() {
        XCTAssertEqual(verdict("key", keys: "f11", screen: .unclear, expectation: .wasAlreadyThere), .tryAnotherWay)
        XCTAssertEqual(verdict("key", keys: "f11", screen: .unclear, expectation: .notSeen), .tryAnotherWay)
        XCTAssertEqual(verdict("key", keys: "f11", stateChanged: true, screen: .unclear, expectation: .wasAlreadyThere), .finish)
    }

    func testAStepThatVisiblyWorkedEndsTheTask() {
        for op in ["click", "press", "key", "hotkey", "ax_menu"] {
            XCTAssertEqual(verdict(op, screen: .changed, expectation: .notSeen), .finish, op)
            XCTAssertEqual(verdict(op, stateChanged: true, screen: .nothingChanged), .finish, op)
            XCTAssertFalse(TurnEffectPolicy.needsLook(op: op, keys: "", stateChanged: true, screen: .nothingChanged, sent: false), op)
            XCTAssertFalse(TurnEffectPolicy.needsLook(op: op, keys: "", stateChanged: false, screen: .changed, sent: false), op)
        }
    }

    func testAClickThatChangedNothing() {
        XCTAssertEqual(verdict("click", screen: .nothingChanged), .tryAnotherWay)
        XCTAssertEqual(verdict("press", screen: .nothingChanged, expectation: .notSeen), .tryAnotherWay)
        XCTAssertEqual(verdict("click", screen: .nothingChanged, typing: true), .finish, "The field already had the keyboard")
        XCTAssertEqual(verdict("click", screen: .nothingChanged, expectation: .appeared), .finish)
        XCTAssertEqual(verdict("click", screen: .unclear, expectation: .notSeen), .finish, "A click is judged where it landed")
    }

    func testKeysThatWorkUnseen() {
        for keys in ["cmd+c", "Command+C", "cmd + s", "volumeup", "volume_up", "down", "shift+down", "playpause", "cmd+shift+4"] {
            XCTAssertTrue(TurnEffectPolicy.worksUnseen(keys: keys), keys)
            XCTAssertEqual(verdict("key", keys: keys, screen: .nothingChanged, expectation: .notSeen), .finish, keys)
        }
        for keys in ["f11", "cmd+t", "cmd+f3", "escape", "return", "cmd+m", ""] {
            XCTAssertFalse(TurnEffectPolicy.worksUnseen(keys: keys), keys)
        }
    }

    func testNoEvidenceEitherWayEndsTheTask() {
        XCTAssertEqual(verdict("key", keys: "f11", screen: .unclear), .finish)
        XCTAssertEqual(verdict("key", keys: "return", screen: .nothingChanged, expectation: .notSeen, sent: true), .finish,
                       "A sent message has its own check")
    }

    func testStepsThatReportTheirOwnResultAreNotJudged() {
        for op in ["open_app", "open_url", "applescript", "shell", "scroll", "type_text", "hover", "drag", "switch_tab"] {
            XCTAssertFalse(TurnEffectPolicy.isJudged(op: op), op)
            XCTAssertEqual(verdict(op, screen: .nothingChanged, expectation: .notSeen), .finish, op)
        }
    }

    func testWordsAlreadyOnScreenProveNothing() {
        XCTAssertTrue(TurnEffectPolicy.wasShown("Desktop", in: ["Home", "Claude for desktop is here"]))
        XCTAssertFalse(TurnEffectPolicy.wasShown("Desktop", in: ["Home", "Desktops of 2026"]))
        XCTAssertFalse(TurnEffectPolicy.wasShown("", in: ["Home"]))
        XCTAssertFalse(TurnEffectPolicy.wasShown("Desktop", in: []))
    }

    func testTheNoteIsBensonsOwnAndTrusted() {
        let parts = TaskStateLedger.partitionResults(["OK key: pressed f11", TurnEffectPolicy.tryAnotherWayNote])
        XCTAssertTrue(parts.trustedStatus.contains(TurnEffectPolicy.tryAnotherWayNote))
        XCTAssertFalse(parts.externalToolOutputs.contains(TurnEffectPolicy.tryAnotherWayNote))
    }

    /// The loop's rule, played out: the first way fails, the model hears it and the second way works. It is asked once.
    func testTheFirstWayFailsAndTheSecondWorks() {
        struct Turn { var op: String, keys: String, stateChanged: Bool, screen: TurnEffectPolicy.Screen, expectation: TurnEffectPolicy.Expectation }
        func play(_ turns: [Turn]) -> (used: Int, notes: Int) {
            var asked = false, notes = 0
            for (index, t) in turns.enumerated() {
                let v = verdict(t.op, keys: t.keys, stateChanged: t.stateChanged, screen: t.screen, expectation: t.expectation)
                if v == .tryAnotherWay, !asked { asked = true; notes += 1; continue }
                return (index + 1, notes)
            }
            return (turns.count, notes)
        }
        let f11 = Turn(op: "key", keys: "f11", stateChanged: false, screen: .unclear, expectation: .wasAlreadyThere)
        let menu = Turn(op: "ax_menu", keys: "", stateChanged: true, screen: .changed, expectation: .none)
        XCTAssertEqual(play([f11, menu, menu]).used, 2)
        XCTAssertEqual(play([f11, menu, menu]).notes, 1)
        XCTAssertEqual(play([menu, menu]).used, 1, "A first step that works costs no extra turn")
        XCTAssertEqual(play([f11, f11, f11]).used, 2, "Asked once, then the task ends")
    }

    // MARK: - The prompt

    func testTheFullScreenFactIsSaidOnlyWhenTrue() {
        func text(_ inFullScreen: Bool) -> String {
            JarvisOrchestrator.composeTurnText(
                command: "switch to notes", preOpenedNote: nil, turn: 1, defaultBrowser: "Safari",
                desktop: DesktopContextSnapshot(
                    appName: "Brave Browser", bundleID: "com.brave.Browser", pid: 1, windowTitle: "Home", windowFrame: .zero,
                    screenSize: CGSize(width: 1440, height: 900), elements: [], secureFieldRects: [], elapsedMs: 1
                ),
                cdpSummary: nil, frame: nil, cursorGlobal: .zero, previousResults: [], liveSteering: [], unchangedStreak: 0,
                repetitionHint: nil, shellAllowed: false, backgroundMode: false, privacyEnabled: false,
                inFullScreenSpace: inFullScreen
            )
        }
        XCTAssertTrue(text(true).contains(JarvisOrchestrator.fullScreenSpaceFact))
        XCTAssertFalse(text(false).contains("FULL-SCREEN"))
        XCTAssertLessThan(JarvisOrchestrator.fullScreenSpaceFact.count, 90)
    }
}
