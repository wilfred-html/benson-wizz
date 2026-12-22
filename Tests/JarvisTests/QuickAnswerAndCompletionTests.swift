import CoreGraphics
import Foundation
import XCTest
@testable import JarvisCore

/// Instant answers (which commands go the fast way), the prompt rules for searching and staying quiet, and the
/// completion check that no longer doubts a send that went through.
final class QuickAnswerAndCompletionTests: XCTestCase {

    // MARK: - Classification

    func testQuestionsAnsweredFromKnowledge() {
        let answers = [
            "what are the three ways to become articulate",
            "What are the three ways to become articulate?",
            "um so what's the capital of Australia",
            "Benson, how do I become a better public speaker",
            "who was Ada Lovelace",
            "why is the sky blue",
            "how many feet are in a mile",
            "what time is it in Tokyo",
            "what's the difference between affect and effect",
            "should I learn Swift or Rust first",
            "is it going to rain tomorrow",
            "can dogs eat grapes",
            "can you explain how vaccines work",
            "could you tell me a fun fact about octopuses",
            "tell me a joke",
            "give me three tips for sleeping better",
            "explain quantum entanglement simply",
            "define serendipity",
            "translate good morning into Spanish",
            "convert 5 miles to kilometers",
            "what's 15 percent of 80",
            "write me a haiku about rain",
            "help me understand compound interest",
            "summarize the plot of Hamlet",
            "what's the best way to learn piano as an adult",
            "how do I open a terminal on a Mac",
            "what are the pros and cons of electric cars",
            "who won the world cup in 2022 and what was the score",
            "what's the weather like this weekend",
            "do you know who invented the telephone",
            "thanks",
            "thank you Benson",
            "how are you",
            "what can you do",
        ]
        for q in answers {
            XCTAssertEqual(QuickAnswerPolicy.classify(q, wakeWord: "benson"), .answer, q)
        }
    }

    func testQuestionsAboutTheScreen() {
        let screen = [
            "what's on my screen",
            "what is this",
            "what does this email say",
            "summarize this page",
            "summarize the article",
            "who is that guy",
            "what does that mean",
            "translate this to French",
            "explain this code",
            "what am I looking at",
            "what does the error mean",
            "how do I fix it",
            "what's the weather here",
            "what is in my clipboard",
            "what just happened",
            "read me what I selected",
            "is this correct",
            "what's under my cursor",
        ]
        for q in screen {
            XCTAssertEqual(QuickAnswerPolicy.classify(q), .screenQuestion, q)
        }
    }

    func testCommandsAndPersonalDataStayOnTheNormalPath() {
        let tasks = [
            "open YouTube",
            "take me to X.",
            "can you open Safari",
            "search YouTube for lofi and play the first one",
            "play some jazz",
            "send an email to Sam about the meeting",
            "turn on dark mode",
            "set a timer for ten minutes",
            "remind me to call mom at 5",
            "look up the capital of Peru",
            "what's on my calendar today",
            "do I have any meetings tomorrow",
            "how much battery do I have",
            "what's my IP address",
            "how many tabs are open",
            "what song is playing",
            "is my wifi on",
            "what did John say in his last email",
            "what's the capital of France and open its Wikipedia page",
            "write an email to my boss",
            "tell Sam I'm running late",
            "why don't you open the settings",
            "circle the submit button",
            "no, the other one",
            "yes",
            "if I say stop, it stops",
        ]
        for c in tasks {
            XCTAssertNotEqual(QuickAnswerPolicy.classify(c), .answer, c)
        }
        XCTAssertEqual(QuickAnswerPolicy.classify("open YouTube"), .task)
        XCTAssertEqual(QuickAnswerPolicy.classify("what's on my calendar today"), .task)
    }

    func testAnswerTextShowsFromItsFirstWord() {
        XCTAssertFalse(QuickAnswerPolicy.shouldPublishAnswerText("Thr"))
        XCTAssertTrue(QuickAnswerPolicy.shouldPublishAnswerText("Three "))
        XCTAssertTrue(QuickAnswerPolicy.shouldPublishAnswerText("Yes,"))
        XCTAssertTrue(QuickAnswerPolicy.shouldPublishAnswerText("Three ways"))
        // The normal gate still holds short action notes back.
        XCTAssertFalse(JarvisOrchestrator.shouldPublishStreamingSay("Three ways"))
    }

    func testAnswerStaysTextOnlyWhileItOnlySearches() {
        XCTAssertTrue(QuickAnswerPolicy.continuesTextOnly(afterOps: []))
        XCTAssertTrue(QuickAnswerPolicy.continuesTextOnly(afterOps: ["web_search"]))
        XCTAssertTrue(QuickAnswerPolicy.continuesTextOnly(afterOps: ["web_search", "fetch_url"]))
        XCTAssertFalse(QuickAnswerPolicy.continuesTextOnly(afterOps: ["web_search", "open_url"]))
        XCTAssertFalse(QuickAnswerPolicy.continuesTextOnly(afterOps: ["click"]))
    }

    func testAnswerTurnListsAFewElementsAndKeepsTheFocusedOne() {
        let elements = (1...40).map { i in
            AXNodeSnapshot(id: i, role: "AXButton", title: "Button \(i)", value: nil, x: i, y: i, w: 10, h: 10, isFocused: i == 30)
        }
        let desktop = DesktopContextSnapshot(
            appName: "Safari", bundleID: "com.apple.Safari", pid: 1, windowTitle: "Home",
            windowFrame: .zero, screenSize: CGSize(width: 1440, height: 900),
            elements: elements, secureFieldRects: [], elapsedMs: 0
        )
        let trimmed = desktop.listing(atMost: QuickAnswerPolicy.accessibilityElements)
        XCTAssertEqual(trimmed.elements.count, QuickAnswerPolicy.accessibilityElements)
        XCTAssertEqual(trimmed.elements.first?.id, 30, "the focused element stays")
        XCTAssertEqual(trimmed.windowTitle, "Home")
    }

    func testFirstTurnCarriesTheLocalTime() {
        let tz = TimeZone(secondsFromGMT: 2 * 3600)!
        let date = Date(timeIntervalSince1970: 1_798_000_000)
        let text = JarvisOrchestrator.localTimeString(date, timeZone: tz)
        XCTAssertTrue(text.hasSuffix("UTC+02:00"), text)
        XCTAssertEqual(text.count, "17:42 UTC+02:00".count)
        XCTAssertEqual(JarvisOrchestrator.localTimeString(date, timeZone: TimeZone(secondsFromGMT: -(5 * 3600 + 1800))!).suffix(9), "UTC-05:30")

        let desktop = DesktopContextSnapshot(
            appName: "Notes", bundleID: "com.apple.Notes", pid: 1, windowTitle: "",
            windowFrame: .zero, screenSize: CGSize(width: 1440, height: 900),
            elements: [], secureFieldRects: [], elapsedMs: 0
        )
        let turn = JarvisOrchestrator.composeTurnText(
            command: "what time is it in Tokyo", preOpenedNote: nil, turn: 1, defaultBrowser: "Safari",
            desktop: desktop, cdpSummary: nil, frame: nil, cursorGlobal: .zero, previousResults: [],
            liveSteering: [], unchangedStreak: 0, repetitionHint: nil, shellAllowed: false,
            backgroundMode: false, privacyEnabled: true
        )
        XCTAssertTrue(turn.contains("| TIME: "), turn)
    }

    func testTimingRecordsAnAnswersFirstWordAndRoundTrips() {
        final class Clock: @unchecked Sendable { var t = 10.0 }
        let clock = Clock()
        let recorder = StageTimingRecorder(now: { clock.t })
        recorder.beginTurn(source: "wake", wordCount: 8)
        recorder.mark(.dispatch)
        recorder.noteAnswerTurn()
        var rec = LLMRequestRecord(provider: "OpenRouter", api: "messages", model: "m", streaming: true)
        rec.startUptime = 10.1
        rec.sentMs = 5
        recorder.noteModelRequest(rec)
        clock.t = 10.9
        recorder.mark(.firstWord)
        clock.t = 11.5
        recorder.mark(.firstWord)
        recorder.noteModelRequest(rec)
        let turn = recorder.finishTurn()
        XCTAssertEqual(turn?.answer, true)
        XCTAssertEqual(turn?.firstWordMs, 900, "the first time the reply showed text")
        XCTAssertEqual(turn?.modelRequests, 2)
        XCTAssertEqual(turn?.requestSentMs, 105, "the first request stays on the timeline")
        XCTAssertTrue(StageTimingRecorder.summaryLine(turn!).contains("first word 900 ms"))
    }

    // MARK: - Prompt rules

    func testPromptAnswersFromKnowledgeAndStaysQuietAfterActions() {
        let prompt = JarvisPrompts.systemPrompt
        XCTAssertTrue(prompt.contains("Answer from your own knowledge"))
        XCTAssertTrue(prompt.contains("only for current or changing facts (news, prices, schedules, scores, recent releases)"))
        XCTAssertTrue(prompt.contains("never for timeless knowledge"))
        XCTAssertTrue(prompt.contains("never summarize or narrate a page or your progress unless asked"))
        XCTAssertFalse(prompt.contains("\u{2014}"))
        XCTAssertLessThan(prompt.count, 2500)
        let say = ((JarvisPrompts.executeBatchJSONSchema["properties"] as? [String: Any])?["say"] as? [String: Any])?["description"] as? String
        XCTAssertTrue(say?.contains("never summarize or narrate a page unless asked") ?? false)
    }

    // MARK: - Completion check

    func testSentPromptThatAnAssistantRestylesIsNotDoubted() {
        // Gemini shows the prompt in its own style and starts streaming an answer.
        let keys = CompletionCheck.keyWords(for: "Why should one learn history")
        XCTAssertEqual(Set(keys), ["learn", "history"])
        let streaming = CompletionCheck.LocalEvidence(screenStillChanging: true, sent: true)
        XCTAssertEqual(CompletionCheck.localVerdict(streaming), .confirmed("the page is still changing, likely a reply streaming in"))
        let emptied = CompletionCheck.LocalEvidence(inputEmptied: true)
        if case .confirmed = CompletionCheck.localVerdict(emptied) {} else { XCTFail("an emptied input means it was sent") }
        let keyWords = CompletionCheck.LocalEvidence(keyWordsSeen: 2, keyWordsTotal: 2)
        if case .confirmed = CompletionCheck.localVerdict(keyWords) {} else { XCTFail("its key words on screen count") }
    }

    /// "Switch back to my desktop" was confirmed by a page that kept moving and by the word "Desktop" on it.
    func testAMovingPageOrOldWordsDoNotConfirmAGoalThatSentNothing() {
        let moving = CompletionCheck.localVerdict(.init(screenStillChanging: true))
        XCTAssertEqual(moving, .unsure("the expected text is not visible"))
        let oldWord = CompletionCheck.localVerdict(.init(expectedSeen: true, screenStillChanging: true, expectedSeenBefore: true))
        XCTAssertEqual(oldWord, .unsure("the expected text was there before"))
        // Neither is said to the user: it only stops being written down as proof.
        XCTAssertFalse(CompletionCheck.shouldTellUser(moving))
        XCTAssertFalse(CompletionCheck.shouldTellUser(oldWord))
        // Words that are new, or that came with another app, window or page, still count.
        for e in [CompletionCheck.LocalEvidence(expectedSeen: true),
                  .init(expectedSeen: true, expectedSeenBefore: true, stateChanged: true),
                  .init(expectedSeen: true, sent: true, expectedSeenBefore: true)] {
            guard case .confirmed = CompletionCheck.localVerdict(e) else { XCTFail("\(e)"); continue }
        }
    }

    func testUnsureStaysInTheLogAndOnlyAClearFailureIsTold() {
        let unsure = CompletionCheck.localVerdict(CompletionCheck.LocalEvidence(keyWordsSeen: 1, keyWordsTotal: 3))
        XCTAssertEqual(unsure, .unsure("the expected text is not visible"))
        // Nothing is said and nothing is added to the conversation, so the next turn has no doubt to report on.
        XCTAssertFalse(CompletionCheck.shouldTellUser(unsure))
        XCTAssertFalse(CompletionCheck.shouldTellUser(.confirmed("seen")))

        let stuck = CompletionCheck.localVerdict(CompletionCheck.LocalEvidence(
            expectedSeen: true, screenStillChanging: true, typedTextStillInInput: true
        ))
        if case .failed = stuck {} else { XCTFail("text still in the box means it was not sent") }
        XCTAssertTrue(CompletionCheck.shouldTellUser(stuck))
        XCTAssertFalse(CompletionCheck.notSentReply.contains("\u{2014}"))
    }

    func testInputStillHoldsTheTypedText() {
        XCTAssertTrue(CompletionCheck.inputStillHolds(typed: "And the main benefits of doing so.", inputValue: "and the main benefits of doing so"))
        XCTAssertFalse(CompletionCheck.inputStillHolds(typed: "And the main benefits of doing so.", inputValue: "Ask Gemini"))
        XCTAssertFalse(CompletionCheck.inputStillHolds(typed: "ok", inputValue: "ok"), "too short to judge")
    }
}
