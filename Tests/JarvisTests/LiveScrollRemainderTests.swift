import XCTest
@testable import JarvisCore

/// Scrolling starts while the words are still coming in. Once the whole command is known, only what has not happened
/// yet is done, and only what is left is handed on.
final class LiveScrollRemainderTests: XCTestCase {

    private func left(_ text: String, done: Int, last: LiveScrollDirection? = nil, flow: Bool = false) -> LiveScrollRemainder {
        LiveScrollRemainder.of(text, done: done, lastDirection: last, inScrollFlow: flow)
    }

    func testNothingScrolledYetLeavesTheCommandAlone() {
        for text in ["Scroll down.", "Scroll down, scroll down, sleep.", "Open Slack and scroll down"] {
            XCTAssertEqual(left(text, done: 0), .init(scrolls: [], command: text, alreadyScrolled: 0), text)
        }
    }

    func testAllOfItHappenedWhileListening() {
        for (text, count) in [("Scroll down.", 1), ("Scroll down, scroll down.", 2), ("Scroll up, scroll up, scroll up", 3)] {
            XCTAssertEqual(left(text, done: count), .init(scrolls: [], command: nil, alreadyScrolled: 0), text)
        }
    }

    func testOnlyTheMissingScrollsAreDone() {
        let one = left("Scroll down, scroll down, scroll up.", done: 1)
        XCTAssertEqual(one.scrolls.map(\.direction), [.down, .up])
        XCTAssertNil(one.command)
        // More ran than was said, a word heard twice: nothing is undone and nothing is added.
        XCTAssertEqual(left("Scroll down.", done: 2), .init(scrolls: [], command: nil, alreadyScrolled: 0))
    }

    func testAnInstantCommandBehindTheScrollsGoesOnAlone() {
        for (text, rest) in [("Scroll down, scroll down, sleep.", "sleep."), ("Scroll down. Go back.", "Go back."),
                             ("Scroll up and pause", "pause")] {
            let steps = text.lowercased().components(separatedBy: "scroll").count - 1
            let result = left(text, done: steps)
            XCTAssertEqual(result.command, rest, text)
            XCTAssertEqual(result.alreadyScrolled, 0, text)
            XCTAssertTrue(result.scrolls.isEmpty, text)
        }
    }

    /// What the model has to carry out keeps its words, with the number of scrolls it must not repeat.
    func testALongerCommandKeepsItsWordsAndSaysWhatHappened() {
        for text in ["Scroll down and open the second link", "Scroll down to the comments and like the first one",
                     "Scroll down until you see the price"] {
            let result = left(text, done: 1)
            XCTAssertEqual(result.command, text)
            XCTAssertEqual(result.alreadyScrolled, 1, text)
            XCTAssertTrue(result.scrolls.isEmpty, text)
        }
        // The one that was missed runs first, so the model finds both done.
        let missed = left("Scroll down, scroll down, and open the second link", done: 1)
        XCTAssertEqual(missed.scrolls.count, 1)
        XCTAssertEqual(missed.alreadyScrolled, 2)
    }

    /// The live words said "scroll down"; the better ones say something else entirely.
    func testAScrollThatWasNeverSaidIsToldToTheModel() {
        let result = left("Go down to the second section and copy it", done: 1)
        XCTAssertEqual(result.command, "Go down to the second section and copy it")
        XCTAssertEqual(result.alreadyScrolled, 1)
    }

    /// The live words were right and the later ones are not: "scroll out" for "scroll up".
    func testAScrollHeardWorseTheSecondTimeIsOver() {
        XCTAssertEqual(left("Scroll out.", done: 1), .init(scrolls: [], command: nil, alreadyScrolled: 0))
        // A command of its own stays one.
        XCTAssertEqual(left("Go back.", done: 1).command, "Go back.")
        XCTAssertEqual(left("Close the window", done: 1).command, "Close the window")
    }

    func testShortCuesCountInsideAScrollFlow() {
        XCTAssertEqual(left("More, more.", done: 2, last: .down, flow: true), .init(scrolls: [], command: nil, alreadyScrolled: 0))
        XCTAssertEqual(left("More, more.", done: 1, last: .up, flow: true).scrolls.map(\.direction), [.up])
    }

    func testWhatFollowsTheScrollsStandsAloneOnlyAfterABreak() {
        func rest(_ text: String) -> String? {
            WakeAndSTTManager.parseLiveScroll(from: text, lastDirection: nil, inScrollFlow: false)?.rest
        }
        XCTAssertEqual(rest("Scroll down, then open Slack"), "open Slack")
        XCTAssertEqual(rest("Scroll down. Open Slack."), "Open Slack.")
        XCTAssertNil(rest("Scroll down to the comments"))
        XCTAssertNil(rest("Scroll down."))
    }

    func testAScrollIsACompleteCommand() {
        for text in ["Scroll down.", "scroll up a bit", "Scroll down, scroll down."] {
            XCTAssertTrue(VoiceEndpointPolicy.isCompleteInstantCommand(text), text)
        }
        for text in ["Scroll down and", "Scroll down to the", "Scroll", "Scroll down and open the first"] {
            XCTAssertFalse(VoiceEndpointPolicy.isCompleteInstantCommand(text), text)
        }
    }

    func testTheModelIsToldNotToScrollAgain() {
        XCTAssertNil(JarvisOrchestrator.scrolledNote(0))
        XCTAssertTrue(JarvisOrchestrator.scrolledNote(1)?.contains("the first scroll of this command") == true)
        XCTAssertTrue(JarvisOrchestrator.scrolledNote(3)?.contains("the first 3 scrolls") == true)
    }
}
